# mDNSResponder

Bonjour and DNS service discovery for the programs of the Mac.  The daemon is Apple's own open source (apple-oss-distributions/mDNSResponder, Apache-2.0 / BSD-3-Clause)
as FreeBSD packages it (`pkg install mDNSResponder`: `/usr/local/sbin/mdnsd`); nothing is built here.  libSystem's `dns_sd` calls of a Mach-O program connect to the
Unix socket `/var/run/mDNSResponder`, FreeBSD's daemon listens on `/var/run/mdnsd`: the image links the one to the other (iso: `rc.d/wsbsd_mdns`).

`check/`: a Mach-O program (no Apple header) that registers a service and browses for it through libSystem.  Run on pearOS 2026-12-01: without the daemon
`DNSServiceRegister` gives -65563 (service not running); with it the service is registered and found.  Not tested: unicast DNS lookups, other machines on the network.
