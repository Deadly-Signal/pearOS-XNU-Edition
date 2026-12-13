# diskarbitrationd

Apple's `diskarbitrationd` (source: `IOKit/upstream/DiskArbitration`, APSL 2.0, unmodified) built for Mach-O on FreeBSD, to replace the stand-in that only takes the service `com.apple.DiskArbitration.diskarbitrationd`.

    sh build.sh OUTDIR [WORK]      # WORK: the work directory of dyld/tools/sdk/build-dyld.sh

State (2026-12-01): runs on the pearOS ISO as the launchd job `launchd/com.apple.diskarbitrationd.plist`.  A client of the Mac's `DiskArbitration.framework` (`dacheck`) gets the 9 media of darwinator's registry with descriptions, and the mount points `/` and `/System/Volumes/Data`.  Not in the image yet.

**In the image but off** (`wsbsd_pear_diskarbitrationd_enable="NO"`).  With it on, the Dock does not appear at some boots: at start `lsd` asks `DADiskCopyDescription` and the reply never comes (the daemon is idle and answers later clients), and the Dock waits for `lsd` (IconServices, `_LSCopyServerStore`).  With it off, 3 of 3 boots had the Dock.  Why that first request is not answered is not known: this is the next step.

Open: no volume name or kind in the descriptions; the media are darwinator's fixed table (the disk of a Mac), not the machine's GEOM providers; nothing appears or disappears; mount and unmount are not tried; not compared with a real Mac.

Needs: `darwinator` with `io_registry_entry_get_properties_bin_buf`; `configd` accepting `notifyviaport` (20021) and `notifyset` (20025), which `d/darwin/svc-stub` does.  The stand-in's name `com.apple.DiskArbitration.diskarbitrationd` must be taken out of `rc.d/wsbsd_macstack`.

`symcheck` lists the names the daemon looks up flat that no library exports (a call to one jumps to address 0).

* `compat/` — our own declarations for the interfaces that are closed or not in the header tree (FSKit's header, MediaKit, CoreStorage, parts of XPC, Security, libsystem private headers).
* `src/absent.c` — nothing for the parts that need closed frameworks (`DAUserFSMount.m`: FSKit/UserFS; `DATelemetry.m`: CoreAnalytics).
* The build switches `DA_FSKIT` off in its copy of `DiskArbitrationPrivate.h`.
