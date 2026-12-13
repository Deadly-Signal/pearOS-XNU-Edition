# the checks of unit.sh: python3 check.py DIR (DIR has Svc.bin Bad.bin None.bin Svc.log Bad.log None.log usage.txt of the target)
import hashlib, hmac, plistlib, struct, sys, os
t = sys.argv[1]; fail = 0
def ck(ok, what):
    global fail
    print(("ok   " if ok else "FAIL ") + what)
    if not ok: fail += 1
d = plistlib.loads(open(os.path.join(t, "Svc.bin"), "rb").read())
ck(len(d) == 4, "Svc.app: four service dictionaries")
path = "/tmp/pbsunit/Svc.app"
for i, s in enumerate(d):
    key = hashlib.sha1(path.encode("utf-16")).digest()
    ck(s["NSUUID"] == hmac.new(key, struct.pack("<I", i), hashlib.sha1).digest(), "service %d: NSUUID = HMAC-SHA1(SHA1(UTF-16 path), index)" % i)
    ck(s["NSBundlePath"] == path and s["NSBundleIdentifier"] == "xyz.pearos.pbsunit.svc", "service %d: NSBundlePath and NSBundleIdentifier" % i)
    ck(isinstance(s["NSMenuItem"], dict) and isinstance(s["NSKeyEquivalent"], dict), "service %d: NSMenuItem and NSKeyEquivalent are dictionaries" % i)
ck(d[0]["NSMenuItem"] == {"default": "Unit/First"} and d[0]["NSKeyEquivalent"] == {"default": "F"}, "service 0: menu item and key equivalent under default")
ck(d[0]["NSMessage"] == "first" and d[0]["NSPortName"] == "Unit" and d[0]["NSSendTypes"] == ["NSStringPboardType"] and d[0]["NSReturnTypes"] == ["NSStringPboardType"], "service 0: NSMessage, NSPortName, NSSendTypes, NSReturnTypes")
ck(d[1]["NSMenuItem"] == {"default": "Unit/Second"} and d[1]["NSMessage"] == "second", "service 1: lower-case keys are read (nsmenuitem as one string -> default)")
ck(d[1]["NSSendFileTypes"] == ["public.plain-text"] and d[1]["NSRequiredContext"] == {"NSTextContent": "FilePath"} and d[1]["NSTimeout"] == "600000" and d[1]["NSUserData"] == "u", "service 1: file types, context, timeout, user data")
ck(d[1]["NSRestricted"] is False, "service 1: NSRestricted false stays false")
ck(d[2]["NSSpellChecker"] == "Unit" and d[2]["NSMessage"] == "Unit" and d[2]["NSLanguages"] == ["en", "fr"] and "NSSendTypes" not in d[2], "service 2: a spell checker keeps NSSpellChecker, NSMessage is its name, NSLanguages")
ck(d[3]["NSSendTypes"] == ["NSStringPboardType"] and "NSLanguages" not in d[3], "service 3: NSSendTypes wins over NSLanguages")
ck(d[3]["NSIconName"] == "Icon" and d[3]["NSShouldActivateForServiceRequest"] is True and d[3]["NSForbiddenContext"] == {"NSApplicationIdentifier": "com.apple.finder"}, "service 3: icon, activation, forbidden context")
ck("Malformed Services entries" in open(os.path.join(t, "Bad.log")).read(), "Bad.app: the log says Malformed Services entries")
n = os.path.join(t, "None.bin")
ck(os.path.getsize(n) == 0 or plistlib.loads(open(n, "rb").read()) == [], "None.app: no service")
ck("Usage: pbs [-debug] [-dump] [-dump_cache] [-read_bundle file] [-update] [-flush] language1 language2..." in open(os.path.join(t, "usage.txt")).read() and "exit 1" in open(os.path.join(t, "usage.txt")).read(), "no argument: the usage line and exit status 1")
print("FAILED" if fail else "PASSED"); sys.exit(1 if fail else 0)
