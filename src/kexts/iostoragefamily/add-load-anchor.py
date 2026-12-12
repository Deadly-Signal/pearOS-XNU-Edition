#!/usr/bin/env python3
"""Add the pearOS load anchor to the generated IOStorageFamily Info.plist.

Apple's IOStorageFamily is built into a prelinked kernel collection, so it
needs no personality that asks for its own load: the collection is loaded as a
whole. A booter kext is only loaded when some personality in the IOCatalogue
names it, and every personality upstream ships matches `IOMedia` -- a class the
kext itself has to define. Without an anchor nothing ever requests the kext, so
`IOService::setRootMedia()` would look `IOBlockStorageDriver` up by name, find
nothing and assert.

`PearIOStorageBootstrap` (src/kexts/iostoragefamily/glue.cpp) is a concrete
IOService that matches `IOResources`/`IOBSD`, the same trick hfs and ext4 use,
so the catalogue loads the family before root selection runs. Its only job is
to exist; its start() logs.

This works on the *generated* plist, never on the vendored upstream one.
plistlib is used rather than text editing so a change in the upstream layout is
a hard error instead of silently producing a broken plist.
"""

import plistlib
import sys

ANCHOR_NAME = "PearIOStorageBootstrap"
ANCHOR = {
    "CFBundleIdentifier": "com.apple.iokit.IOStorageFamily",
    "IOClass": ANCHOR_NAME,
    "IOMatchCategory": ANCHOR_NAME,
    "IOProviderClass": "IOResources",
    "IOResourceMatch": "IOBSD",
}


def main(argv):
    if len(argv) != 3:
        sys.exit(f"usage: {argv[0]} INPUT.plist OUTPUT.plist")

    with open(argv[1], "rb") as handle:
        info = plistlib.load(handle)

    personalities = info.get("IOKitPersonalities")
    if not isinstance(personalities, dict):
        sys.exit(f"{argv[1]}: no IOKitPersonalities dictionary")
    if ANCHOR_NAME in personalities:
        sys.exit(f"{argv[1]}: {ANCHOR_NAME} already present")

    # First key of the personalities dictionary, so the anchor is the first
    # thing the IOCatalogue sees for this kext.
    merged = {ANCHOR_NAME: ANCHOR}
    merged.update(personalities)
    info["IOKitPersonalities"] = merged

    with open(argv[2], "wb") as handle:
        # sort_keys=False keeps the anchor first; the order of the personality
        # dictionary is the order the catalogue sees the drivers in.
        plistlib.dump(info, handle, sort_keys=False)

    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
