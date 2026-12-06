#!/bin/zsh
# Live: Hide window buttons comes back. On tests/hostapp's window the probe sends what AgentEngine
# sends — apply (3001) with buttons 7, then either a restore (3002, buttons 0: the window
# un-maximized) or an apply with buttons 0 (the option turned off while the window stays maximized)
# — and tests/btnpixels counts the buttons in a capture after each step. Both must end with the
# buttons back. (Before the fix both left them hidden: measured 2026-12-06, 1296 → 0 → 0.)
# tests/hostapp only — NEVER a live app.
set -u
source "${0:A:h}/no-noborder.sh"
cd "${0:A:h}/.."
out=build/buttons
mkdir -p $out
probe=build/noborder-probe
[[ -x $probe && -x tests/hostapp && -x tests/btnpixels ]] || { echo "FAIL build the tools first (make testtools probe)"; exit 1 }
uptime
fail=0
note() { print -r -- "$1"; [[ "$1" == FAIL* ]] && fail=1; return 0 }
count() { screencapture -x -o -l $wid $out/$1.png; tests/btnpixels $out/$1.png | sed -E 's/buttons=//' }

for case in restore option-off; do
    tests/hostapp small > $out/host.out 2>&1 & hp=$!
    sleep 1.5
    wid=$(awk '$1=="max" {print $2}' $out/host.out)
    [[ -n $wid ]] || { note "FAIL $case: hostapp printed no window"; kill $hp; continue }
    base=$(count $case-base)
    (( base > 0 )) || note "FAIL $case: no buttons to start with ($base)"
    env NOBORDER_BUTTONS_OFF=$([[ $case == option-off ]] && echo 1 || echo 0) \
        $probe agent-buttons $hp $wid 2 > $out/$case.out 2>&1 & pp=$!
    for _ in {1..30}; do grep -q 'apply status' $out/$case.out && break; sleep 0.1; done
    sleep 0.7
    hidden=$(count $case-hidden)
    for _ in {1..40}; do grep -qE '(restore|apply-0) status' $out/$case.out && break; sleep 0.1; done
    sleep 0.7
    back=$(count $case-back)
    wait $pp; rc=$?
    [[ $rc == 0 ]] && note "PASS $case ops: $(tr '\n' ' ' < $out/$case.out)" || note "FAIL $case ops rc=$rc: $(tr '\n' ' ' < $out/$case.out)"
    (( hidden == 0 )) && note "PASS $case hidden ($base → $hidden)" || note "FAIL $case not hidden ($base → $hidden)"
    (( back == base )) && note "PASS $case buttons back ($back)" || note "FAIL $case buttons not back ($back of $base)"
    kill -0 $hp 2>/dev/null || note "FAIL $case: hostapp died"
    kill $hp 2>/dev/null; wait $hp 2>/dev/null
done
exit $fail
