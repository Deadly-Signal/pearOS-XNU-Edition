#!/bin/sh
# Unit test of pbs's reading of NSServices (the transformation of an Info.plist into the Services property list, -read_bundle) on a machine that runs Mach-O programs:
#   sh unit.sh PBS_BINARY SSH_COMMAND       e.g.  sh unit.sh out/pbs "ssh -p 2229 alex@localhost"    (the Mac VM)     "ssh -p 2224 root@localhost"  (the GPU VM)
# The fixtures (bundles with NSServices of every kind, a malformed one, a bundle without services) are made here, copied over, read by `pbs -read_bundle`,
# and the answers (PBS_DUMP_FILE: the binary property list) are checked here with python (check.py): the keys that Apple's pbs makes (research: darwin/pbs/README.md), the
# lower-cased keys, NSMenuItem / NSKeyEquivalent as dictionaries, NSSendTypes or NSLanguages, the NSUUID (HMAC-SHA1 of the index with the SHA1 of the UTF-16 path).
set -e
PBS="${1:?pbs binary}"; SSH="${2:?ssh command}"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
python3 - "$T" <<'PY'
import os, plistlib, sys
t = sys.argv[1]
def bundle(name, info, exe=True):
    d = os.path.join(t, "fx", name, "Contents"); os.makedirs(d)
    plistlib.dump(info, open(os.path.join(d, "Info.plist"), "wb"))
base = lambda ident: {"CFBundleIdentifier": ident, "CFBundleName": ident.split(".")[-1], "CFBundleVersion": "1", "CFBundlePackageType": "APPL"}
svc = base("xyz.pearos.pbsunit.svc"); svc["NSServices"] = [
    {"NSMenuItem": {"default": "Unit/First"}, "NSMessage": "first", "NSPortName": "Unit", "NSSendTypes": ["NSStringPboardType"], "NSReturnTypes": ["NSStringPboardType"], "NSKeyEquivalent": {"default": "F"}},
    {"nsmenuitem": "Unit/Second", "nsmessage": "second", "nsportname": "Unit", "NSSendFileTypes": ["public.plain-text"], "NSSendTypes": ["public.plain-text"], "NSRequiredContext": {"NSTextContent": "FilePath"}, "NSTimeout": "600000", "NSRestricted": False, "NSUserData": "u"},
    {"NSMessage": "Apple", "NSSpellChecker": "Unit", "NSLanguages": ["en", "fr"], "NSPortName": "UnitSpell", "NSMenuItem": {}, "NSKeyEquivalent": {}},
    {"NSMessage": "third", "NSPortName": "Unit", "NSMenuItem": {"default": "Unit/Third"}, "NSSendTypes": ["NSStringPboardType"], "NSLanguages": ["xx"], "NSIconName": "Icon", "NSShouldActivateForServiceRequest": True, "NSForbiddenContext": {"NSApplicationIdentifier": "com.apple.finder"}},
]
bundle("Svc.app", svc)
bad = base("xyz.pearos.pbsunit.bad"); bad["NSServices"] = [{"NSMessage": ["not", "a", "string"], "NSMenuItem": {"default": "Bad"}}]
bundle("Bad.app", bad)
none = base("xyz.pearos.pbsunit.none"); bundle("None.app", none)
PY
$SSH 'rm -rf /tmp/pbsunit && mkdir -p /tmp/pbsunit' && ( cd "$T/fx" && tar cf - . ) | $SSH 'tar xf - -C /tmp/pbsunit'
scp_back() { $SSH "cat $1" > "$2"; }
$SSH "cat > /tmp/pbsunit/pbs && chmod 755 /tmp/pbsunit/pbs" < "$PBS"
for b in Svc Bad None; do $SSH "cd /tmp/pbsunit && PBS_DUMP_FILE=/tmp/pbsunit/$b.bin ./pbs -read_bundle /tmp/pbsunit/$b.app > /tmp/pbsunit/$b.log 2>&1; rm -f /tmp/pbsunit/$b.bin.keep"; scp_back /tmp/pbsunit/$b.bin "$T/$b.bin" 2>/dev/null || : > "$T/$b.bin"; scp_back /tmp/pbsunit/$b.log "$T/$b.log"; done
$SSH 'cd /tmp/pbsunit && ./pbs 2>&1; echo "exit $?"' > "$T/usage.txt" || true
python3 "$(dirname "$0")/check.py" "$T"
