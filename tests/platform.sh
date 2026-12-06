#!/bin/zsh
# Live: the platform route (Apple apps) against Chess.app — a stateless Apple arm64e app. Each round
# installs the agent (one attach), applies to Chess's window over the planted channel, and removes
# the agent (a second attach). Touches a live app: run only after the user says go.
#   tests/platform.sh          one round
#   tests/platform.sh soak N   N rounds (default 100): the shared-patch-site risk measure
set -u
cd "${0:A:h}/.."
probe=build/noborder-probe
rounds=1
[[ ${1:-} == soak ]] && rounds=${2:-100}
uptime
open -a Chess; sleep 3
pid=$(pgrep -x Chess) || { print "FAIL no Chess"; exit 1 }
wid=$(tests/wbounds -p $pid | awk '{print $1}')
[[ -n $wid ]] || { print "FAIL no Chess window"; exit 1 }
reports() { ls ~/Library/Logs/DiagnosticReports | grep -c '^Chess-' }
before=$(reports)
pass=0
retried=0
for i in $(seq $rounds); do
    # A stop that lands while the main thread is busy (not parked at mach_msg2_trap's `ret`, or not
    # on main) is refused before anything is touched — a moment, retried as the engine retries it.
    ok=0
    for try in 1 2 3 4; do
        if NOBORDER_INCLUDE_APPLE_APPS=1 $probe agent-planted-apply $pid $wid > build/platform.out 2>&1; then
            ok=1; break
        fi
        grep -qE 'platform-stop-not-(ret|main)' build/platform.out || break
        retried=$((retried + 1)); sleep 0.2
    done
    if (( ok )); then
        pass=$((pass + 1))
    else
        print "FAIL round $i: $(tail -2 build/platform.out)"; break
    fi
    kill -0 $pid 2>/dev/null || { print "FAIL round $i: Chess died"; break }
done
print "transient refusals retried: $retried"
sleep 2
after=$(reports)
print "rounds $pass/$rounds, new Chess crash reports $((after - before))"
osascript -e 'quit app "Chess"'
[[ $pass == $rounds && $after == $before ]] && print PASS platform || { print FAIL platform; exit 1 }
