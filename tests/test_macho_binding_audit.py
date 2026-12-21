"""Synthetic Mach-O fixtures exercise the standalone binding auditor."""

import importlib.util
import struct
import tempfile
import unittest
from pathlib import Path


SPEC = importlib.util.spec_from_file_location(
    "macho_binding_audit", Path(__file__).resolve().parents[1] / "scripts/audit-macho-bindings.py")
MODULE = importlib.util.module_from_spec(SPEC)
import sys
sys.modules[SPEC.name] = MODULE
SPEC.loader.exec_module(MODULE)


def integer(value):
    result = bytearray()
    while value >= 128:
        result.append((value & 127) | 128)
        value >>= 7
    result.append(value)
    return bytes(result)


def trie(symbol, terminal=b"\0\0"):
    # Root points to a terminal node; fixtures use short, single-byte offsets.
    edge = symbol.encode() + b"\0"
    root = b"\0\1" + edge
    root += integer(len(root) + 1)
    return root + integer(len(terminal)) + terminal + b"\0"


def shared_prefix_trie():
    # Real linker layout: a nonterminal for _objc_alloc has an "ate" child
    # followed by an empty edge to a shared terminal for _objc_alloc itself.
    # The terminal offset requires a multi-byte ULEB, as in larger tries.
    prefix = b"\0\1_objc_alloc\0"
    root = prefix + integer(len(prefix) + 1)
    branch_prefix = b"\0\2ate\0"
    branch = branch_prefix + integer(len(root) + len(branch_prefix) + 4) + b"\0\x80\x01"
    longer = b"\x02\x00\x01\x00"
    return root + branch + longer + bytes(128 - len(root + branch + longer)) + b"\x02\x00\x02\x00"


def image(deps=(), exports=None, legacy=None, chained=None, legacy_weak=None,
          legacy_lazy=None):
    commands = []
    for cmd, name in deps:
        text = name.encode() + b"\0"
        size = (24 + len(text) + 7) & ~7
        commands.append(struct.pack("<6I", cmd, size, 24, 0, 0, 0) + text +
                        bytes(size - 24 - len(text)))
    has_dyld_info = any(stream is not None for stream in (legacy, legacy_weak, legacy_lazy))
    if has_dyld_info:
        commands.append(None)
    if chained is not None:
        commands.append(None)
    if exports is not None:
        commands.append(None)
    command_size = sum(len(c) for c in commands if c is not None)
    command_size += (48 if has_dyld_info else 0)
    command_size += (16 if chained is not None else 0)
    command_size += (16 if exports is not None else 0)
    off = 32 + command_size
    payload = b""
    built = [c for c in commands if c is not None]
    if has_dyld_info:
        locations = []
        for stream in (legacy, legacy_weak, legacy_lazy):
            stream = stream or b""
            locations.extend((off, len(stream)))
            payload += stream
            off += len(stream)
        built.append(struct.pack("<12I", 0x80000022, 48, 0, 0, *locations, 0, 0))
    if chained is not None:
        built.append(struct.pack("<4I", 0x80000034, 16, off, len(chained)))
        payload += chained
        off += len(chained)
    if exports is not None:
        built.append(struct.pack("<4I", 0x80000033, 16, off, len(exports)))
        payload += exports
    return struct.pack("<8I", 0xfeedfacf, 0x01000007, 3, 2, len(built),
                       command_size, 0x80, 0) + b"".join(built) + payload


def chained_import(name, ordinal=1, weak=False, fmt=1):
    symbol = name.encode() + b"\0"
    width = {1: 4, 2: 8, 3: 16}[fmt]
    header = struct.pack("<7I", 0, 0, 28, 28 + width, 1, fmt, 0)
    if fmt == 3:
        entry = struct.pack("<Qq", (ordinal & 0xffff) | (int(weak) << 16), 0)
    else:
        entry = struct.pack("<I", (ordinal & 255) | (int(weak) << 8))
        if fmt == 2:
            entry += bytes(4)
    return header + entry + symbol


class BindingAuditTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.audit = MODULE.Audit(self.root)

    def put(self, path, contents):
        target = self.root / path.lstrip("/")
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(contents)
        return target

    def run_import(self, source):
        return self.audit.run(self.put("/app", source))[0][0]

    def test_chained_formats_and_provider(self):
        self.put("/lib/a", image(exports=trie("_foo")))
        for fmt in (1, 2, 3):
            with self.subTest(fmt=fmt):
                self.audit.cache.clear()
                binary = image([(0xc, "/lib/a")], chained=chained_import("_foo", fmt=fmt))
                self.assertEqual(self.run_import(binary), "resolved")

    def test_wrong_provider_and_weak(self):
        self.put("/lib/a", image(exports=trie("_other")))
        self.put("/lib/b", image(exports=trie("_foo")))
        deps = [(0xc, "/lib/a"), (0xc, "/lib/b")]
        self.assertEqual(self.run_import(image(deps, chained=chained_import("_foo"))), "unresolved")
        self.audit.cache.clear()
        self.assertEqual(self.run_import(image(deps, chained=chained_import("_foo", weak=True))), "optional")

    def test_legacy_bind(self):
        self.put("/lib/a", image(exports=trie("_foo")))
        bind = b"\x11\x40_foo\0\x51\x70\x00\x90\x00"
        self.assertEqual(self.run_import(image([(0xc, "/lib/a")], legacy=bind)), "resolved")

    def test_legacy_regular_stream_ends_at_declared_size(self):
        self.put("/lib/a", image(exports=trie("_foo")))
        # Real regular streams can end immediately after their last DO_BIND.
        bind = b"\x11\x51\x71\x80\x01\x40_foo\0\x90"
        self.assertEqual(self.run_import(image([(0xc, "/lib/a")], legacy=bind)), "resolved")

    def test_weak_stream_ends_at_declared_size(self):
        bind = b"\x51\x71\x80\x01\x40_foo\0\x90"
        parsed = MODULE.Image(self.put("/app", image(legacy_weak=bind)))
        self.assertEqual(parsed.imports(), [MODULE.Import("_foo", -3, False)])

    def test_reexport_alias_and_cycle(self):
        self.put("/lib/b", image(exports=trie("_real")))
        alias = trie("_foo", b"\x08\x01_real\0")
        self.put("/lib/a", image([(0xc, "/lib/b")], exports=alias))
        binary = image([(0xc, "/lib/a")], chained=chained_import("_foo"))
        self.assertEqual(self.run_import(binary), "resolved")
        self.audit.cache.clear()
        self.put("/lib/a", image([(0x8000001f, "/lib/a")], exports=b""))
        self.assertEqual(self.run_import(binary), "indeterminate")

    def test_reexport_command(self):
        self.put("/lib/b", image(exports=trie("_foo")))
        self.put("/lib/a", image([(0x8000001f, "/lib/b")], exports=b""))
        binary = image([(0xc, "/lib/a")], chained=chained_import("_foo"))
        self.assertEqual(self.run_import(binary), "resolved")

    def test_empty_edge_shared_terminal(self):
        provider = self.put("/lib/a", image(exports=shared_prefix_trie()))
        parsed = MODULE.Image(provider)
        self.assertEqual(parsed.export("_objc_alloc"), ("defined",))
        self.assertEqual(parsed.export("_objc_allocate"), ("defined",))
        self.assertIsNone(parsed.export("_objc_other"))
        binary = image([(0xc, "/lib/a")], chained=chained_import("_objc_alloc"))
        self.assertEqual(self.run_import(binary), "resolved")

    def test_chained_boundary_ordinals(self):
        for fmt, ordinal in ((1, 0xf0), (2, 0xf0), (3, 0xfff0)):
            with self.subTest(fmt=fmt):
                parsed = MODULE.Image(self.put("/app", image(chained=chained_import("_x", ordinal, fmt=fmt))))
                self.assertEqual(parsed.imports()[0].ordinal, ordinal)

    def test_special_ordinal_and_bad_opcode(self):
        self.assertEqual(self.run_import(image(chained=chained_import("_foo", -3))), "indeterminate")
        with self.assertRaises(MODULE.Indeterminate):
            MODULE.Image(self.put("/bad", image(legacy=b"\xd0"))).imports()

    def test_self_ordinal_uses_image_exports(self):
        binary = image(exports=trie("_foo"), chained=chained_import("_foo", 0))
        self.assertEqual(self.run_import(binary), "resolved")
        self.audit.cache.clear()
        binary = image(exports=trie("_other"), chained=chained_import("_foo", 0))
        self.assertEqual(self.run_import(binary), "unresolved")
        self.audit.cache.clear()
        binary = image(exports=trie("_other"), chained=chained_import("_foo", 0, weak=True))
        self.assertEqual(self.run_import(binary), "optional")
        self.audit.cache.clear()
        binary = image(chained=chained_import("_foo", 0))
        self.assertEqual(self.run_import(binary), "indeterminate")

    def test_self_ordinal_searches_reexports(self):
        self.put("/lib/b", image(exports=trie("_foo")))
        binary = image([(0x8000001f, "/lib/b")], exports=b"",
                       chained=chained_import("_foo", 0))
        self.assertEqual(self.run_import(binary), "resolved")

    def test_flat_namespace_self_remains_indeterminate(self):
        binary = bytearray(image(exports=trie("_foo"), chained=chained_import("_foo", 0)))
        struct.pack_into("<I", binary, 24, 0)
        self.assertEqual(self.run_import(binary), "indeterminate")

    def test_absolute_symlink_is_guest_relative(self):
        self.put("/lib/real", image(exports=trie("_foo")))
        (self.root / "lib/link").symlink_to("/lib/real")
        binary = image([(0xc, "/lib/link")], chained=chained_import("_foo"))
        self.assertEqual(self.run_import(binary), "resolved")

    def test_missing_metadata_is_indeterminate(self):
        with self.assertRaises(MODULE.Indeterminate):
            MODULE.Image(self.put("/plain", image())).imports()

    def test_flat_namespace_is_indeterminate(self):
        self.put("/lib/a", image(exports=trie("_foo")))
        binary = bytearray(image([(0xc, "/lib/a")], chained=chained_import("_foo")))
        struct.pack_into("<I", binary, 24, 0)
        self.assertEqual(self.run_import(binary), "indeterminate")

    def test_truncated_stream_is_indeterminate(self):
        for bind in (b"\x11\x40_foo", b"\x11\x40_foo\0\x71\x80",
                     b"\x11\x40_foo\0\xa0\x80"):
            with self.subTest(bind=bind), self.assertRaises(MODULE.Indeterminate):
                MODULE.Image(self.put("/bad", image(legacy=bind))).imports()

    def test_unterminated_lazy_entry_is_indeterminate(self):
        bind = b"\x11\x71\x80\x01\x40_foo\0\x90"
        with self.assertRaises(MODULE.Indeterminate):
            MODULE.Image(self.put("/bad", image(legacy_lazy=bind))).imports()

    def test_missing_weak_dylib_with_strong_import(self):
        binary = image([(0x80000018, "/lib/missing")], chained=chained_import("_foo"))
        self.assertEqual(self.run_import(binary), "unresolved")
        self.audit.cache.clear()
        binary = image([(0x80000018, "/lib/missing")], chained=chained_import("_foo", weak=True))
        self.assertEqual(self.run_import(binary), "optional")


if __name__ == "__main__":
    unittest.main()
