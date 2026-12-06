#!/bin/zsh
# Live: the Window outline op (msgh_id 3004) on tests/hostapp's windowed window, checked in pixels.
# For each style the probe installs the agent, restyles the window, holds while we capture it with its
# shadow (screencapture -l), gives the outline back and removes the agent. tests/rimprofile reads the
# left edge: `outer` = the black outer rim's alpha, `inner` = the white inner rim's red, `content` =
# the window's own red just inside, `shadow` = the shadow's alpha 10 px out.
# Expected (measured on the spike window, 2026-12-06): baseline outer ≥ 200 and inner > content;
# none outer < 120; gray 120 ≤ outer < 200; black outer ≥ 200; inner == content for all three; the
# shadow unchanged throughout; after style 0, outer/inner back to the baseline.
# tests/hostapp only — NEVER a live app.
set -u
source "${0:A:h}/no-noborder.sh"
cd "${0:A:h}/.."
out=build/outline
mkdir -p $out
probe=build/noborder-probe
[[ -x $probe && -x tests/hostapp && -x tests/rimprofile ]] || { echo "FAIL build the tools first (make testtools probe)"; exit 1 }
uptime
fail=0
note() { print -r -- "$1"; [[ "$1" == FAIL* ]] && fail=1; return 0 }

tests/hostapp small > $out/host.out 2>&1 & hp=$!
trap 'kill $hp 2>/dev/null' EXIT
sleep 1.5
wid=$(awk '$1=="max" {print $2}' $out/host.out)
[[ -n $wid ]] || { note "FAIL hostapp printed no window"; exit 1 }

# profile <name>: capture the window with its shadow, print and keep rimprofile's numbers
typeset -A outer inner content shadow
profile() {
    screencapture -x -l $wid -t png $out/$1.png
    local line=$(tests/rimprofile $out/$1.png ${baseEdge:-})
    print -r -- "$1: $line"
    outer[$1]=$(print -r -- $line | sed -E 's/.*outer=([0-9]+).*/\1/')
    inner[$1]=$(print -r -- $line | sed -E 's/.*inner=([0-9]+).*/\1/')
    content[$1]=$(print -r -- $line | sed -E 's/.*content=([0-9]+).*/\1/')
    shadow[$1]=$(print -r -- $line | sed -E 's/.*shadow=([0-9]+).*/\1/')
}
near() { (( $1 - $2 <= $3 && $2 - $1 <= $3 )) }

profile base
baseEdge=$(tests/rimprofile $out/base.png | sed -E 's/edge=([0-9]+).*/\1/')
(( outer[base] >= 200 )) && note "PASS baseline outer rim ${outer[base]}" || note "FAIL baseline outer rim ${outer[base]} < 200"
(( inner[base] > content[base] )) && note "PASS baseline inner rim ${inner[base]} > ${content[base]}" \
    || note "FAIL baseline has no inner rim (${inner[base]} vs ${content[base]})"

for style name in 1 none 2 gray 3 black; do
    $probe agent-outline $hp $wid $style 2 > $out/$name.out 2>&1 & pp=$!
    for _ in {1..30}; do grep -q "style=$style status=" $out/$name.out && break; sleep 0.1; done
    sleep 0.5
    profile $name
    wait $pp; rc=$?
    [[ $rc == 0 ]] && note "PASS $name op: $(tr '\n' ' ' < $out/$name.out)" || note "FAIL $name op rc=$rc: $(tr '\n' ' ' < $out/$name.out)"
    (( inner[$name] == content[$name] )) && note "PASS $name inner rim off" || note "FAIL $name inner rim ${inner[$name]} vs content ${content[$name]}"
    near ${shadow[$name]} ${shadow[base]} 8 && note "PASS $name shadow kept (${shadow[$name]} vs ${shadow[base]})" \
        || note "FAIL $name shadow ${shadow[$name]} vs ${shadow[base]}"
    case $name in
        none)  (( outer[$name] < 120 )) && note "PASS none outer rim ${outer[$name]} < 120" || note "FAIL none outer rim ${outer[$name]}" ;;
        gray)  (( outer[$name] >= 120 && outer[$name] < 200 )) && note "PASS gray outer rim ${outer[$name]}" || note "FAIL gray outer rim ${outer[$name]}" ;;
        black) (( outer[$name] >= 200 )) && note "PASS black outer rim ${outer[$name]}" || note "FAIL black outer rim ${outer[$name]}" ;;
    esac
    sleep 0.5
    profile after-$name
    near ${outer[after-$name]} ${outer[base]} 4 && near ${inner[after-$name]} ${inner[base]} 4 \
        && note "PASS $name given back" || note "FAIL $name not given back: ${outer[after-$name]}/${inner[after-$name]} vs ${outer[base]}/${inner[base]}"
done

kill -0 $hp 2>/dev/null && note "PASS hostapp alive" || note "FAIL hostapp died"
exit $fail
