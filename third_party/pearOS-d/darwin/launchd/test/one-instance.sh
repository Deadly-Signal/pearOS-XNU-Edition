#!/bin/sh
# Regression test: one instance per job label (docs: README.md, "One instance per job").
# Runs as root on a pearOS system whose desktop is up (the Mach launchd serves the Dock job com.apple.Dock.agent).
#   sh one-instance.sh [LOOKUPTEST] [ROUNDS]     LOOKUPTEST: the Mach-O client of this directory (make lookuptest), default ./lookuptest
# Each round kills the Dock with SIGKILL (its job has KeepAlive, so launchd starts a new one) and, while the new instance has not checked in yet, asks launchd for the Dock's Mach services
# from many processes at once.  A launchd that takes the dead port of the old instance for "the job is not running" starts a second Dock; the test fails when two Docks run
# 25 seconds after the kill.  Exit status: 0 = every round ended with exactly one Dock.
LT=${1:-./lookuptest}; ROUNDS=${2:-3}; fail=0
[ -x "$LT" ] || { echo "no lookuptest ($LT): make lookuptest in darwin/launchd"; exit 2; }
docks() { pgrep -x Dock | wc -l | tr -d ' '; }
i=0
while [ $i -lt "$ROUNDS" ]; do
	i=$((i + 1))
	n=0; while [ "$(docks)" != 1 ] && [ $n -lt 60 ]; do sleep 1; n=$((n + 1)); done
	[ "$(docks)" = 1 ] || { echo "round $i: no single Dock to start with ($(docks))"; fail=1; continue; }
	sleep 8		# the Dock has checked in all its names
	old=$(pgrep -x Dock)
	pkill -9 -x Dock
	end=$(( $(date +%s) + 12 ))
	while [ "$(date +%s)" -lt "$end" ]; do		# 8 clients, each asking again and again
		for name in com.apple.dock.fullscreen com.apple.dock.server com.apple.dock.spaces com.apple.dock.launchpad; do
			"$LT" $name >/dev/null 2>&1 &
			"$LT" $name >/dev/null 2>&1 &
		done
		wait
	done
	sleep 25
	c=$(docks)
	if [ "$c" = 1 ]; then echo "round $i: PASS one Dock ($(pgrep -x Dock), was $old)"; else echo "round $i: FAIL $c Docks ($(pgrep -x Dock | tr '\n' ' '), was $old)"; fail=1; fi
done
exit $fail
