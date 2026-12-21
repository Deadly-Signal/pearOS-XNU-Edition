#!/usr/bin/env python3
"""Conservative x86_64 Mach-O binding audit; no host libraries are consulted."""

import argparse
import os
import struct
import sys
from dataclasses import dataclass
from pathlib import Path


class Indeterminate(Exception):
    pass


def uleb(data, pos, end):
    value = shift = 0
    while pos < end and shift < 64:
        byte = data[pos]
        pos += 1
        value |= (byte & 127) << shift
        if not byte & 128:
            return value, pos
        shift += 7
    raise Indeterminate("invalid ULEB128")


def cstring(data, pos, end):
    if pos >= end:
        raise Indeterminate("string outside metadata")
    stop = data.find(b"\0", pos, end)
    if stop < 0:
        raise Indeterminate("unterminated string")
    return data[pos:stop].decode("utf-8", "surrogateescape"), stop + 1


def span(data, off, size):
    if off < 0 or size < 0 or off + size > len(data):
        raise Indeterminate("metadata outside file")
    return data[off:off + size]


@dataclass
class Import:
    name: str
    ordinal: int
    weak: bool


class Image:
    def __init__(self, path):
        self.path = path
        self.data = data = path.read_bytes()
        if len(data) < 32:
            raise Indeterminate("truncated Mach-O header")
        magic, cpu, _, self.filetype, ncmds, sizeofcmds, self.flags, _ = struct.unpack_from("<8I", data)
        if magic != 0xfeedfacf or cpu != 0x01000007:
            raise Indeterminate("only thin little-endian x86_64 Mach-O is supported")
        end = 32 + sizeofcmds
        span(data, 32, sizeofcmds)
        self.deps = []
        self.rpaths = []
        self.trie = None
        self.binds = []
        self.chained = None
        pos = 32
        for _ in range(ncmds):
            if pos + 8 > end:
                raise Indeterminate("truncated load command")
            cmd, size = struct.unpack_from("<II", data, pos)
            if size < 8 or pos + size > end:
                raise Indeterminate("invalid load command size")
            if cmd in (0xc, 0x18 | 0x80000000, 0x1f | 0x80000000,
                       0x20, 0x23 | 0x80000000):
                if size < 24:
                    raise Indeterminate("truncated dylib command")
                nameoff = struct.unpack_from("<I", data, pos + 8)[0]
                if nameoff < 24:
                    raise Indeterminate("invalid dylib name offset")
                name, _ = cstring(data, pos + nameoff, pos + size)
                self.deps.append((name, cmd))
            elif cmd == 0x8000001c:
                if size < 12:
                    raise Indeterminate("truncated rpath")
                off = struct.unpack_from("<I", data, pos + 8)[0]
                name, _ = cstring(data, pos + off, pos + size)
                self.rpaths.append(name)
            elif cmd in (0x22, 0x80000022):
                if size < 48:
                    raise Indeterminate("truncated dyld info")
                fields = struct.unpack_from("<10I", data, pos + 8)
                self.binds = [(fields[i], fields[i + 1], kind)
                              for i, kind in ((2, "bind"), (4, "weak"), (6, "lazy"))]
                self.trie = (fields[8], fields[9])
            elif cmd == 0x80000033:
                if size < 16:
                    raise Indeterminate("truncated exports command")
                self.trie = struct.unpack_from("<II", data, pos + 8)
            elif cmd == 0x80000034:
                if size < 16:
                    raise Indeterminate("truncated chained fixups command")
                self.chained = struct.unpack_from("<II", data, pos + 8)
            pos += size
        if pos != end:
            raise Indeterminate("load command size mismatch")

    def imports(self):
        result = []
        if self.chained is None and not self.binds:
            raise Indeterminate("no supported dyld binding metadata")
        if self.chained:
            blob = span(self.data, *self.chained)
            if len(blob) < 28:
                raise Indeterminate("truncated chained fixups header")
            version, _, imp, syms, count, fmt, symfmt = struct.unpack_from("<7I", blob)
            if version or symfmt or fmt not in (1, 2, 3):
                raise Indeterminate("unsupported chained imports or symbol pool format")
            width = {1: 4, 2: 8, 3: 16}[fmt]
            span(blob, imp, count * width)
            if syms > len(blob):
                raise Indeterminate("invalid chained symbol pool")
            for i in range(count):
                off = imp + i * width
                if fmt == 3:
                    word = struct.unpack_from("<Q", blob, off)[0]
                    ordinal, weak, nameoff = word & 0xffff, bool(word & 0x10000), word >> 32
                    if word & 0xfffe0000:
                        raise Indeterminate("reserved chained import bits set")
                    ordinal = ordinal - 0x10000 if ordinal > 0xfff0 else ordinal
                else:
                    word = struct.unpack_from("<I", blob, off)[0]
                    ordinal, weak, nameoff = word & 255, bool(word & 256), word >> 9
                    ordinal = ordinal - 256 if ordinal > 0xf0 else ordinal
                name, _ = cstring(blob, syms + nameoff, len(blob))
                result.append(Import(name, ordinal, weak))
        for off, size, kind in self.binds:
            if not size:
                continue
            data = span(self.data, off, size)
            pos = ordinal = 0
            name = None
            weak = False
            done = False
            while pos < len(data):
                byte = data[pos]
                pos += 1
                op, imm = byte & 0xf0, byte & 15
                if op == 0:
                    done = True
                    if kind != "lazy":
                        if any(data[pos:]):
                            raise Indeterminate("unexpected data after bind DONE")
                        break
                    ordinal, name, weak = 0, None, False
                else:
                    done = False
                if op == 0:
                    continue
                if op == 0x10:
                    ordinal = imm
                elif op == 0x20:
                    ordinal, pos = uleb(data, pos, len(data))
                elif op == 0x30:
                    ordinal = imm - 16 if imm else 0
                elif op == 0x40:
                    name, pos = cstring(data, pos, len(data))
                    weak = bool(imm & 1)
                    if imm & ~1:
                        raise Indeterminate("unsupported bind symbol flags")
                elif op == 0x50:
                    if imm not in (1, 2, 3):
                        raise Indeterminate("unsupported bind type")
                elif op in (0x60, 0x70, 0x80):
                    _, pos = uleb(data, pos, len(data))
                elif op in (0x90, 0xa0, 0xb0, 0xc0):
                    if name is None:
                        raise Indeterminate("bind without symbol")
                    # Weak-bind streams are coalescing operations, not ordinary
                    # two-level imports; their runtime scope cannot be assumed.
                    count = 1
                    if op in (0xa0, 0xc0):
                        count, pos = uleb(data, pos, len(data))
                    if op == 0xc0:
                        _, pos = uleb(data, pos, len(data))
                    if op != 0xc0 or count:
                        result.append(Import(name, -3 if kind == "weak" else ordinal, weak))
                else:
                    raise Indeterminate("unsupported threaded or unknown bind opcode")
            # dyld bounds regular and weak streams by their declared sizes;
            # they need not end with DONE. Lazy entries use DONE as a record
            # boundary, so keep requiring it for the final lazy entry.
            if not done and kind == "lazy":
                raise Indeterminate("unterminated lazy bind stream")
        return result

    def export(self, name):
        if self.trie is None:
            raise Indeterminate("no dyld export trie metadata")
        data = span(self.data, *self.trie)
        if not data:
            return None
        offset, remaining, visited = 0, name, set()
        while True:
            if offset in visited or offset >= len(data):
                raise Indeterminate("invalid export trie")
            visited.add(offset)
            length, pos = uleb(data, offset, len(data))
            termend = pos + length
            if termend >= len(data):
                raise Indeterminate("invalid export trie terminal")
            if not remaining and length:
                flags, cursor = uleb(data, pos, termend)
                if flags & ~0x1f:
                    raise Indeterminate("unsupported export flags")
                if flags & 8:
                    ordinal, cursor = uleb(data, cursor, termend)
                    alias, cursor = cstring(data, cursor, termend)
                    if cursor != termend:
                        raise Indeterminate("invalid re-export terminal")
                    return ("reexport", ordinal, alias or name)
                if (flags & 3) == 3:
                    raise Indeterminate("unsupported export kind")
                _, cursor = uleb(data, cursor, termend)
                if flags & 0x10:
                    _, cursor = uleb(data, cursor, termend)
                if cursor != termend:
                    raise Indeterminate("invalid export terminal")
                return ("defined",)
            pos = termend
            children = data[pos]
            pos += 1
            next_node = None
            for _ in range(children):
                edge, pos = cstring(data, pos, len(data))
                child, pos = uleb(data, pos, len(data))
                # dyld follows the first matching edge, including an empty
                # edge. Linkers use empty edges to share terminal nodes with
                # longer symbols; skipping them loses real exports.
                if next_node is None and remaining.startswith(edge):
                    next_node = child, remaining[len(edge):]
            if next_node is None:
                return None
            offset, remaining = next_node


class Audit:
    def __init__(self, root):
        self.root = root.resolve()
        self.cache = {}

    def image(self, path):
        if path not in self.cache:
            try:
                self.cache[path] = Image(path)
            except OSError as exc:
                raise Indeterminate(str(exc)) from exc
        return self.cache[path]

    def path(self, name, loader):
        if name.startswith("@loader_path/"):
            name = str(loader.parent / name[len("@loader_path/"):])
        elif name.startswith("@"):
            raise Indeterminate("context-dependent path " + name)
        elif not name.startswith("/"):
            raise Indeterminate("relative dependency path " + name)
        # Resolve symlinks as guest paths, including absolute links. Do not allow
        # pathlib.resolve() to escape into the host filesystem.
        parts = list(Path(name).parts[1:])
        resolved = []
        links = 0
        while parts:
            part = parts.pop(0)
            if part in ("", "."):
                continue
            if part == "..":
                if resolved:
                    resolved.pop()
                continue
            candidate = self.root.joinpath(*resolved, part)
            if candidate.is_symlink():
                links += 1
                if links > 40:
                    raise Indeterminate("symlink loop")
                target = os.readlink(candidate)
                if target.startswith("/"):
                    resolved = []
                parts = list(Path(target).parts[1:] if target.startswith("/") else Path(target).parts) + parts
            else:
                resolved.append(part)
        return self.root.joinpath(*resolved)

    def provider(self, image, ordinal):
        if ordinal <= 0:
            raise Indeterminate("special ordinal %d requires process context" % ordinal)
        if ordinal > len(image.deps):
            raise Indeterminate("invalid library ordinal %d" % ordinal)
        name, command = image.deps[ordinal - 1]
        # loader is represented as a guest path, not a host path.
        guest = Path("/") / image.path.relative_to(self.root)
        return self.path(name, guest), command

    def lookup(self, path, name, seen):
        key = (path, name)
        if key in seen:
            raise Indeterminate("re-export cycle")
        seen = seen | {key}
        image = self.image(path)
        exported = image.export(name)
        if exported:
            if exported[0] == "defined":
                return True
            target, _ = self.provider(image, exported[1])
            return self.lookup(target, exported[2], seen)
        unknown = []
        for ordinal, (_, command) in enumerate(image.deps, 1):
            if command != 0x8000001f:
                continue
            try:
                target, _ = self.provider(image, ordinal)
                if self.lookup(target, name, seen):
                    return True
            except Indeterminate as exc:
                unknown.append(str(exc))
        if unknown:
            raise Indeterminate("; ".join(unknown))
        return False

    def run(self, path):
        image = self.image(path)
        outcomes = []
        for item in image.imports():
            try:
                if not image.flags & 0x80:
                    raise Indeterminate("flat namespace requires process context")
                # For a two-level image dyld resolves ordinal SELF through
                # the requestor's own exports and its re-exports.
                if item.ordinal == 0:
                    provider, command = path, None
                else:
                    provider, command = self.provider(image, item.ordinal)
                if not provider.exists():
                    if item.weak:
                        outcomes.append(("optional", item, "weak import provider absent"))
                    elif command == 0x80000018:
                        outcomes.append(("unresolved", item, "weak library absent but import is strong"))
                    else:
                        outcomes.append(("unresolved", item, "provider absent"))
                elif self.lookup(provider, item.name, set()):
                    outcomes.append(("resolved", item, str(provider.relative_to(self.root))))
                elif item.weak:
                    outcomes.append(("optional", item, "weak import absent"))
                else:
                    outcomes.append(("unresolved", item, str(provider.relative_to(self.root))))
            except Indeterminate as exc:
                outcomes.append(("indeterminate", item, str(exc)))
        return outcomes


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--stage", required=True, type=Path)
    parser.add_argument("image", help="absolute guest path to a staged Mach-O image")
    args = parser.parse_args()
    try:
        audit = Audit(args.stage)
        if not audit.root.is_dir() or not args.image.startswith("/"):
            raise Indeterminate("stage must be a directory and image an absolute guest path")
        path = audit.path(args.image, Path("/"))
        results = audit.run(path)
    except (Indeterminate, OSError, ValueError, struct.error) as exc:
        print("INDETERMINATE: %s" % exc, file=sys.stderr)
        return 2
    counts = {key: 0 for key in ("resolved", "optional", "unresolved", "indeterminate")}
    for status, item, detail in results:
        counts[status] += 1
        if status != "resolved":
            print("%s: %s ordinal=%d: %s" % (status.upper(), item.name, item.ordinal, detail))
    print(" ".join("%s=%d" % pair for pair in counts.items()))
    return 1 if counts["unresolved"] else 2 if counts["indeterminate"] else 0


if __name__ == "__main__":
    sys.exit(main())
