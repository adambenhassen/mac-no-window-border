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
# (`agent adopted`) and applies — never a second `agent installed`.
set -u
source "${0:A:h}/no-noborder.sh"
cd "${0:A:h}/.."
out=$(mktemp -d /tmp/silence.XXXXXX)
fail=0
host=./tests/hostapp
probe=./build/noborder-probe
[[ -x $host && -x $probe ]] || { echo "build first (make probe testtools)"; exit 1; }
# The engine records its install in the agent registry: keep it out of the real controller's.
export NOBORDER_REGISTRY_PATH=$out/registry.json
start=$(date +%s)

$host plain > $out/host.out 2>&1 & HP=$!
trap 'kill -CONT $HP 2>/dev/null; kill $HP 2>/dev/null' EXIT   # never leave the host stopped
sleep 3
kill -0 $HP 2>/dev/null || { echo "FAIL host launch"; exit 1; }
WID=$(head -2 $out/host.out | awk '{print $2}' | head -1)

$probe agent-silence $HP $WID > $out/silence.out 2>&1
grep -E "^agent-silence|^engine: (agent $HP (unanswered|answers|kept)|applying|agent (installed|adopted|install pending) $HP)" $out/silence.out | sed 's/^/  /'
line_of() { grep "^agent-silence $HP $1 " $out/silence.out | head -1; }
answer_of() { line_of $1 | awk '{print $4}'; }
ms_of() { line_of $1 | grep -o 'ms=[0-9]*' | cut -d= -f2; }
depth_of() { line_of $1 | grep -o 'depth=-*[0-9]*' | cut -d= -f2; }

[[ $(answer_of baseline) == answered ]] && grep -q "^engine: applying $HP $WID" $out/silence.out \
  && echo "PASS baseline: the agent applied the window" \
  || { echo "FAIL baseline: $(tail -3 $out/silence.out)"; fail=1; }
d0=$(depth_of baseline)
f=$(ms_of first)
[[ $(answer_of first) == again && $f -ge 4000 && $f -le 8000 && $(depth_of first) == $((d0 + 1)) ]] \
  && echo "PASS the first apply to the stopped host waits once: ${f} ms, queued" \
  || { echo "FAIL first: $(line_of first)"; fail=1; }
h=$(ms_of held)
[[ $(answer_of held) == again && $h -lt 50 && $(depth_of held) == $(depth_of first) ]] \
  && echo "PASS the next apply is held: ${h} ms, nothing sent" || { echo "FAIL held: $(line_of held)"; fail=1; }
pr=$(ms_of probe)
[[ $(answer_of probe) == again && $pr -lt 50 && $(depth_of probe) == $(( $(depth_of held) + 1 )) ]] \
  && echo "PASS the recheck probe is queued without waiting: ${pr} ms" || { echo "FAIL probe: $(line_of probe)"; fail=1; }
[[ $(answer_of late) == answered && $(depth_of late) == 0 ]] \
  && echo "PASS the continued host drains its queue and answers the key read" || { echo "FAIL late: $(line_of late)"; fail=1; }
[[ $(grep -c "^engine: agent $HP unanswered: holding requests (no-ack)" $out/silence.out) == 2 ]] \
  && echo "PASS engine says unanswered (both phases)" || { echo "FAIL unanswered lines"; fail=1; }
grep -q "^engine: agent $HP answers again after" $out/silence.out \
  && echo "PASS engine says answers again" || { echo "FAIL no answers-again line"; fail=1; }
f2=$(ms_of first2)
[[ $(answer_of first2) == again && $f2 -ge 4000 && $f2 -le 8000 ]] \
  && echo "PASS phase B: the stopped host is waited on once: ${f2} ms" || { echo "FAIL first2: $(line_of first2)"; fail=1; }
r=$(ms_of restore)
[[ $(answer_of restore) == again && $r -lt 50 && $(depth_of restore) == $(( $(depth_of first2) + 1 )) ]] \
  && echo "PASS the restore is queued without waiting: ${r} ms" || { echo "FAIL restore: $(line_of restore)"; fail=1; }
sd=$(ms_of shutdown)
[[ $sd -lt 50 && $(depth_of shutdown) == $(depth_of restore) ]] \
  && grep -q "^engine: agent kept $HP: unanswered; its queued restores run when it answers" $out/silence.out \
  && echo "PASS quit while hung keeps the agent: ${sd} ms" || { echo "FAIL shutdown: $(line_of shutdown)"; fail=1; }
grep "^agent-silence $HP row:" $out/silence.out | grep -q "lastStatus=2" \
  && echo "PASS the queued restore ran when the host continued (lastStatus=2)" \
  || { echo "FAIL row: $(grep "^agent-silence $HP row:" $out/silence.out)"; fail=1; }
a1=$(ms_of adopt1)
[[ $(answer_of adopt1) == again && $a1 -ge 4000 && $a1 -le 8000 ]] \
  && grep -q "^engine: agent $HP unanswered: holding requests (handshake-rcv=" $out/silence.out \
  && echo "PASS phase C: adopting the hung host's agent waits once: ${a1} ms" || { echo "FAIL adopt1: $(line_of adopt1)"; fail=1; }
a2=$(ms_of adopt2)
[[ $(answer_of adopt2) == again && $a2 -lt 50 ]] \
  && echo "PASS the next adopt attempt returns at once: ${a2} ms" || { echo "FAIL adopt2: $(line_of adopt2)"; fail=1; }
[[ $(answer_of adopted) == answered ]] && grep -q "^engine: agent adopted $HP " $out/silence.out \
  && [[ $(grep -c "^engine: agent installed $HP " $out/silence.out) == 1 ]] \
  && echo "PASS the continued host's agent is adopted, not installed again" \
  || { echo "FAIL adopted: $(line_of adopted); installs=$(grep -c "^engine: agent installed $HP " $out/silence.out)"; fail=1; }
[[ $(grep -c "^engine: agent $HP answers again after" $out/silence.out) == 2 ]] \
  && echo "PASS engine says answers again (phases A and C)" || { echo "FAIL answers-again count"; fail=1; }

kill -TERM $HP; sleep 1
kill -0 $HP 2>/dev/null && { echo "FAIL host survived SIGTERM"; fail=1; } || echo "PASS host exits on SIGTERM"
fresh=$(find ~/Library/Logs/DiagnosticReports -name 'hostapp*.ips' -newermt "@$start" 2>/dev/null | head -1)
[[ -z $fresh ]] && echo "PASS no new hostapp crash report" || { echo "FAIL crash report: $fresh"; fail=1; }
rm -rf $out
exit $fail
