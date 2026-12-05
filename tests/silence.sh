#!/bin/zsh
# Hung-app backoff (2026-12-05), live. tests/hostapp only: this script launches its own host and the
# probe stops and continues it (SIGSTOP/SIGCONT), checking its path and start time first.
# Phase A — the first apply to the stopped host waits once (~5 s) and the engine says `unanswered`;
# the next apply is held (nothing queued); past the 10 s recheck the probe is queued without waiting;
# after SIGCONT the key read is answered and the engine says `answers again`.
# Phase B — Quit while hung: the restore is queued without waiting, shutdown keeps the agent
# (`agent kept`), and after SIGCONT the window's row shows the queued restore ran (lastStatus=2).
# Phase C — NoBorder starts again while the host is hung: adopting the kept agent waits once
# (the HELLO's handshake), the next attempt returns at once, and after SIGCONT the agent is adopted
# (`agent adopted`) and applies — never a second `agent installed` — then is removed cleanly.
# Depths: the first message after a SIGSTOP may be handed to the main thread already waiting in
# mach_msg and counts 0 (it runs when the host continues); every later message queues and counts +1.
set -u
source "${0:A:h}/no-noborder.sh"
cd "${0:A:h}/.."
out=$(mktemp -d /tmp/silence.XXXXXX)
fail=0
host=./tests/hostapp
probe=./build/noborder-probe
[[ -x $host && -x $probe ]] || { echo "build first (make probe testtools)"; exit 1; }
# The engine records its install in the agent registry: keep it out of the real controller's. A
# planted install (the NOBORDER_FORCE_PLANT test hook) writes no record, and phase C adopts by it.
export NOBORDER_REGISTRY_PATH=$out/registry.json
unset NOBORDER_FORCE_PLANT
start=$(date +%s)

HP="" PP=""
alive() { local st=$(ps -o stat= -p $1 2>/dev/null); [[ -n $st && $st != Z* ]]; }
cleanup() {   # never leave the host stopped; never signal a pid this script has already reaped
  [[ -n $PP ]] && kill $PP 2>/dev/null
  [[ -n $HP ]] && { kill -CONT $HP 2>/dev/null; kill $HP 2>/dev/null; }
}
trap cleanup EXIT
trap 'exit 130' INT TERM

$host plain > $out/host.out 2>&1 & HP=$!
WID=""
for i in {1..50}; do   # up to 5 s for the host's "max <wid>" line
  WID=$(grep -m1 -E '^max [0-9]+$' $out/host.out | awk '{print $2}')
  [[ -n $WID ]] && break
  sleep 0.1
done
alive $HP && [[ -n $WID ]] || { echo "FAIL host launch: $(head -3 $out/host.out)"; exit 1; }
sleep 1   # the new app reaches its idle run loop (the install needs it parked)

# The probe stops the host: bound it, so a hung probe cannot hold the host stopped.
$probe agent-silence $HP $WID > $out/silence.out 2>&1 & PP=$!
for i in {1..120}; do alive $PP || break; sleep 1; done
if alive $PP; then kill $PP; echo "FAIL probe still running after 120 s (killed)"; fail=1; fi
wait $PP; prc=$?; PP=""
grep -E "^agent-silence|^engine2?: (agent $HP (unanswered|answers|kept)|applying|agent (installed|adopted|install pending|removed|not removed) $HP)" $out/silence.out | sed 's/^/  /'
[[ $prc == 0 ]] && echo "PASS probe exited 0" || { echo "FAIL probe exit $prc: $(tail -3 $out/silence.out)"; fail=1; }

line_of() {   # the step's one record; nothing when it is missing or repeated
  local lines=$(grep "^agent-silence $HP $1 " $out/silence.out)
  [[ $(print -r -- "$lines" | grep -c .) == 1 ]] && print -r -- "$lines"
}
answer_of() { line_of $1 | awk '{print $4}'; }
ms_of() { line_of $1 | grep -oE 'ms=[0-9]+' | cut -d= -f2; }
depth_of() { line_of $1 | grep -oE 'depth=[0-9]+' | cut -d= -f2; }
num() { [[ ${1-} == <-> ]]; }   # a non-negative decimal
says() { [[ $(grep -c "^$1" $out/silence.out) == $2 ]]; }   # says <line prefix> <exact count>

d=$(depth_of baseline)
[[ $(answer_of baseline) == answered ]] && num $d && (( d == 0 )) && says "engine: applying $HP $WID\$" 1 \
  && echo "PASS baseline: the agent applied the window, its port empty" \
  || { echo "FAIL baseline: $(line_of baseline)"; fail=1; }
# An apply the stopped host received and left unanswered stays ours (Quit restores it): `answered`.
m=$(ms_of first) a=$(depth_of first)
[[ $(answer_of first) == answered ]] && num $m && num $a && (( m >= 4000 && m <= 8000 && a <= 1 )) \
  && echo "PASS phase A: the first apply to the stopped host waits once: ${m} ms" \
  || { echo "FAIL first: $(line_of first)"; fail=1; }
m=$(ms_of held) d=$(depth_of held)
[[ $(answer_of held) == again ]] && num $m && num $d && num $a && (( m < 50 && d == a )) \
  && echo "PASS the next apply is held: ${m} ms, nothing sent" || { echo "FAIL held: $(line_of held)"; fail=1; }
m=$(ms_of probe) d=$(depth_of probe)
[[ $(answer_of probe) == again ]] && num $m && num $d && num $a && (( m < 50 && d == a + 1 )) \
  && echo "PASS the recheck probe is queued without waiting: ${m} ms" || { echo "FAIL probe: $(line_of probe)"; fail=1; }
d=$(depth_of late)
[[ $(answer_of late) == answered ]] && num $d && (( d == 0 )) \
  && echo "PASS the continued host answers the key read, its queue drained" || { echo "FAIL late: $(line_of late)"; fail=1; }
says "engine: agent $HP unanswered: holding requests (no-ack)" 2 && says "engine: agent $HP answers again after" 1 \
  && echo "PASS engine says unanswered (A and B) and answers again (A)" || { echo "FAIL phase A/B silence lines"; fail=1; }
m=$(ms_of first2) a=$(depth_of first2)
[[ $(answer_of first2) == answered ]] && num $m && num $a && (( m >= 4000 && m <= 8000 && a <= 1 )) \
  && echo "PASS phase B: the stopped host is waited on once: ${m} ms" || { echo "FAIL first2: $(line_of first2)"; fail=1; }
m=$(ms_of restore) d=$(depth_of restore)
[[ $(answer_of restore) == again ]] && num $m && num $d && num $a && (( m < 50 && d == a + 1 )) \
  && echo "PASS the restore is queued without waiting: ${m} ms" || { echo "FAIL restore: $(line_of restore)"; fail=1; }
r=$d
m=$(ms_of shutdown) d=$(depth_of shutdown)
num $m && num $d && num $r && (( m < 50 && d == r )) \
  && says "engine: agent kept $HP: unanswered; its queued restores run when it answers" 1 \
  && echo "PASS quit while hung keeps the agent: ${m} ms" || { echo "FAIL shutdown: $(line_of shutdown)"; fail=1; }
says "agent-silence $HP row: .*lastStatus=2" 1 \
  && echo "PASS the queued restore ran when the host continued (lastStatus=2)" \
  || { echo "FAIL row: $(grep "^agent-silence $HP row:" $out/silence.out)"; fail=1; }
m=$(ms_of adopt1) a=$(depth_of adopt1)
[[ $(answer_of adopt1) == again ]] && num $m && num $a && (( m >= 4000 && m <= 8000 && a <= 1 )) \
  && says "engine2: agent $HP unanswered: holding requests (handshake-rcv=" 1 \
  && says "engine2: agent install pending $HP: adopt-pending" 1 \
  && echo "PASS phase C: adopting the hung host's agent waits once: ${m} ms" || { echo "FAIL adopt1: $(line_of adopt1)"; fail=1; }
m=$(ms_of adopt2) d=$(depth_of adopt2)
[[ $(answer_of adopt2) == again ]] && num $m && num $d && num $a && (( m < 50 && d == a )) \
  && echo "PASS the next adopt attempt returns at once: ${m} ms, nothing sent" || { echo "FAIL adopt2: $(line_of adopt2)"; fail=1; }
[[ $(answer_of adopted) == answered ]] \
  && says "engine2: agent adopted $HP " 1 && says "engine2: applying $HP $WID\$" 1 \
  && says "engine: agent installed $HP " 1 && says "engine2: agent installed $HP " 0 \
  && says "engine2: agent $HP answers again after" 1 \
  && echo "PASS the continued host's agent is adopted and applies, not installed again" \
  || { echo "FAIL adopted: $(line_of adopted)"; fail=1; }
if says "engine2: agent removed $HP in" 1; then
  echo "PASS the adopted agent is removed at the end"
elif says "engine2: agent not removed $HP: remove-not-parked" 1 \
     && grep -q "^agent-silence $HP removal retry [0-9]: removed" $out/silence.out; then
  # Only a busy instant at quit is retried (the probe retries nothing else): a quit that kept the
  # agent for any other reason still fails here.
  echo "PASS the adopted agent is removed at the end, on retry after a busy instant at quit"
else
  echo "FAIL removal: $(grep -E "^(engine2: agent .*$HP|agent-silence $HP removal)" $out/silence.out | tail -3)"; fail=1
fi

if alive $HP; then
  kill -TERM $HP
  for i in {1..50}; do alive $HP || break; sleep 0.1; done
  if alive $HP; then kill -KILL $HP; echo "FAIL host ignored SIGTERM"; fail=1; else echo "PASS host alive to the end, exits on SIGTERM"; fi
else
  echo "FAIL host died during the run"; fail=1
fi
wait $HP 2>/dev/null; HP=""
fresh=$(find ~/Library/Logs/DiagnosticReports -name 'hostapp*.ips' -newermt "@$start" 2>/dev/null | head -1)
[[ -z $fresh ]] && echo "PASS no new hostapp crash report" || { echo "FAIL crash report: $fresh"; fail=1; }
rm -rf $out
exit $fail
