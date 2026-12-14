# pearOS-bsd/d (vendored)

The daemons of pearOS, from <https://github.com/pearOS-bsd/d>.

Vendored without its `.git` history so the daemons we use are pinned to the
revision they were taken from, and so CI can build them without a network fetch.

Only the Darwin daemons are used right now:

- `darwin/launchd` is pearOS's system bootstrap server: it owns
  `TASK_BOOTSTRAP_PORT`, answers libxpc look-ups and starts jobs from
  `/System/Library/LaunchDaemons` plists. Built here by
  `scripts/build-launchd.sh`, staged onto the image by
  `scripts/stage-darwin-userland.sh`.
- The other `darwin/` directories (notifyd, cfprefsd, distnoted, tccd,
  opendirectoryd, ...) are the daemons that come next, once launchd serves
  look-ups. All of them build with clang + `ld64.lld`; see `darwin/build.sh`.

`bsd/` (the FreeBSD/GNUstep daemons) is not used: pearOS-XNU-Edition runs the
Darwin ABI, not FreeBSD's.

License: BSD-2-Clause, see `LICENSE`. The sources are pearOS's own; the XPC
protocol they implement was read from the messages libxpc sends, with no Apple
header or binary in the tree.

Local Darwin launchd change: reopen the console descriptors when the console-shell
job exits, because XNU revokes the controlling terminal vnode on session exit.
The console-session launcher also reopens the device before attaching its tty.

See `docs/DARWIN-USERLAND.md`.
