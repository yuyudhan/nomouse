#!/usr/bin/env bash
# Repeatable macOS benchmark of the nomouse daemon on the logged-in desktop, with the same
# figures and option names as scripts/bench/linux.sh.
#
# macOS has no private display, so like scripts/e2e-macos.sh this runs on the real desktop: it
# compiles the e2e fixture (scripts/e2e/mac_app.swift, buttons One..Ten), the e2e probe
# (scripts/e2e/mac_probe.swift) and scripts/bench/mac_bench.swift, runs the release daemon
# with the default config in a private XDG_CONFIG_HOME and XDG_RUNTIME_DIR (the user's config
# and daemon are never touched), then measures:
#
# - idle CPU and RSS: the daemon for --idle seconds after it is ready, nothing pressed;
# - hint show latency over --runs activations of the daemon's hints hotkey (ctrl+space):
#     daemon: the daemon's own "labels shown <n> ms after the trigger" (hotkey event to the
#             first scan's labels handed to the overlay);
#     end to end: from the synthetic key going down (fixture already in front) to the label
#             panel being on screen (CGWindowList, polled every millisecond in-process; the
#             mean cost of one poll is reported as poll_cost_ms). The panel is ordered front
#             in the same step that commits its labels, so on screen means drawn;
# - click accuracy: --rounds passes over the fixture's ten buttons One..Ten, each one
#   activated with the hotkey, its label typed, and the button's Accessibility counter checked;
# - active CPU and peak memory of the daemon over the latency and click passes. macOS keeps no
#   peak RSS, so peak_rss_kib is the largest RSS sampled while labels were up, and
#   peak_footprint_kib is the kernel's exact lifetime peak of the physical footprint.
#
# With --homerow and /Applications/Homerow.app installed, it then measures Homerow the same way
# where it can, read-only: its own shortcut (Homerow's `non-search-shortcut` setting), end to end
# latency to its overlay window (any of its windows above the menu bar level), idle and active
# CPU and memory. Homerow logs no timings and draws its labels into one window that Accessibility
# cannot read, so it has no daemon latency and no click accuracy. Homerow is started for the run
# and quit afterwards; it never changes Homerow's settings, though Homerow counts its own
# activations in its preferences. The run refuses to start while Homerow is already running,
# since both may hold the same hotkey.
#
# Usage: scripts/bench/macos.sh [--runs N] [--rounds N] [--idle S] [--out FILE] [--keep]
#                               [--bin PATH] [--homerow]
#   Defaults: --runs 40 --rounds 3 --idle 30.
#   --out writes the summary (key=value lines) to FILE as well as stdout.
#   --bin measures this nomouse binary instead of a fresh `cargo build --release`.
# Needs: macOS with a logged-in, unlocked desktop, swiftc (Xcode or the Command Line Tools) and
# the Accessibility grant for the process running this script (the terminal, or sshd for a
# remote run). It moves keyboard focus and types into the fixture.
# The session hooks (nm_up, hr_down, ...) are called by name through show_pass, which the
# linter cannot follow.
# shellcheck disable=SC2329
set -euo pipefail

runs=40
rounds=3
idle=30
out=""
keep=0
bin=""
homerow=0
while (($#)); do
    case "$1" in
    --runs) runs="$2"; shift 2 ;;
    --rounds) rounds="$2"; shift 2 ;;
    --idle) idle="$2"; shift 2 ;;
    --out) out="$2"; shift 2 ;;
    --keep) keep=1; shift ;;
    --bin) bin="$2"; shift 2 ;;
    --homerow) homerow=1; shift ;;
    *) echo "unknown argument $1" >&2; exit 2 ;;
    esac
done

if [[ "$(uname -s)" != Darwin ]]; then
    echo "scripts/bench/macos.sh runs only on macOS (scripts/bench/linux.sh is the Linux one)" >&2
    exit 2
fi

root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp="$(mktemp -d /tmp/nomouse-bench.XXXXXX)"
pids=()
homerow_started=0
kill_pids() {
    local pid
    for pid in ${pids[@]+"${pids[@]}"}; do kill "$pid" 2>/dev/null || true; done
    wait 2>/dev/null || true
}
cleanup() {
    kill_pids
    if ((homerow_started)); then osascript -e 'tell application "Homerow" to quit' >/dev/null 2>&1 || true; fi
    if ((keep)); then echo "kept $tmp"; else rm -rf "$tmp"; fi
}
trap cleanup EXIT

swiftc -O -o "$tmp/mac_probe" "$root/scripts/e2e/mac_probe.swift"
probe="$tmp/mac_probe"
if ! "$probe" trusted; then
    echo "FAIL: this process is not trusted for Accessibility. Grant it to the terminal (or sshd)" >&2
    echo "      in System Settings > Privacy & Security > Accessibility, then run again." >&2
    exit 1
fi
swiftc -O -o "$tmp/mac_app" "$root/scripts/e2e/mac_app.swift"
swiftc -O -o "$tmp/mac_bench" "$root/scripts/bench/mac_bench.swift"
bench="$tmp/mac_bench"

if [[ -z "$bin" ]]; then
    cargo build --quiet --release --manifest-path "$root/Cargo.toml" -p nomouse
    bin="${CARGO_TARGET_DIR:-$root/target}/release/nomouse"
fi
# A private copy, so a concurrent `cargo build` cannot replace the binary mid-run. A bundle's
# binary is run in place: copying it out would drop the bundle's identity and its grant.
if [[ "$bin" != *.app/Contents/MacOS/* ]]; then
    cp "$bin" "$tmp/nomouse"
    bin="$tmp/nomouse"
fi
version="$("$bin" --version)"
commit="$(git -C "$root" rev-parse --short HEAD)"

export XDG_CONFIG_HOME="$tmp/config" XDG_RUNTIME_DIR="$tmp/run"
mkdir -p "$XDG_CONFIG_HOME" "$XDG_RUNTIME_DIR"
chmod 700 "$XDG_RUNTIME_DIR"
hints_key="$("$bin" config show | sed -n 's/^hints = "\(.*\)"$/\1/p')"
[[ -n "$hints_key" ]] || { echo "\`$bin config show\` gave no hints hotkey" >&2; exit 1; }

summary="$tmp/summary.txt"
: >"$summary"
emit() { echo "$*" | tee -a "$summary"; }
loadavg() { sysctl -n vm.loadavg | tr -d '{}' | awk '{print $1, $2, $3}'; }

emit "nomouse=$version commit=$commit host=$(uname -srm) cpus=$(sysctl -n hw.ncpu)"
emit "cpu=$(sysctl -n machdep.cpu.brand_string) model=$(sysctl -n hw.model) macos=$(sw_vers -productVersion) ($(sw_vers -buildVersion)) memory_gib=$(($(sysctl -n hw.memsize) / 1073741824))"
emit "load_at_start=$(loadavg)"

now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; }
# wait_for <seconds> <command...>: polls every 10 ms.
wait_for() {
    local tries=$(($1 * 100))
    shift
    until "$@" 2>/dev/null; do
        ((tries-- > 0)) || return 1
        sleep 0.01
    done
}

# usage_of <pid> <key>: one figure of `mac_bench usage` (cpu_ms, rss_kib, footprint_kib,
# peak_footprint_kib).
usage_of() { "$bench" usage "$1" | sed -n "s/^$2=//p"; }
# cpu_percent <cpu ms> <wall ms>: percent of one core.
cpu_percent() { awk -v c="$1" -v w="$2" 'BEGIN { printf "%.2f\n", c / w * 100 }'; }
# stats <name> <values...>: n, min, p50, p95, max, mean (nearest-rank percentiles).
stats() {
    local name="$1"
    shift
    if (($# == 0)); then
        echo "$name: n=0"
        return
    fi
    printf '%s\n' "$@" | sort -g | awk -v name="$name" '
        function rank(p,   i) { i = p / 100 * NR; i = (i == int(i)) ? i : int(i) + 1; return x[i < 1 ? 1 : i] }
        { x[NR] = $1; sum += $1 }
        END { printf "%s: n=%d min=%s p50=%s p95=%s max=%s mean=%.1f ms\n", name, NR, x[1], rank(50), rank(95), x[NR], sum / NR }'
}

# shown <log>: how many activations logged "labels shown", which comes after the first scan's
# hint lines, so the labels read after it are the activation's own.
shown() { grep -c 'labels shown' "$1" || true; }
shown_at_least() { (($(shown "$1") >= $2)); }
# label_for <log> <accessible name>: the label of the last scan's hint for that name.
label_for() { { grep -E "hint [a-z]+ = [A-Za-z]+ \"$2\"$" "$1" || true; } | tail -n1 | sed -E 's/.*hint ([a-z]+) = .*/\1/'; }
# outcomes <log>: how many activations the daemon has ended ("cancelled", "performed ...").
outcomes() { grep -cE 'cancelled$|performed [0-9]+ action' "$1" || true; }
outcomes_at_least() { (($(outcomes "$1") >= $2)); }
windows_are() { [[ "$("$bench" windows "$1" "$2")" == "$3" ]]; }

"$tmp/mac_app" >"$tmp/app.log" 2>&1 &
app=$!
pids+=("$app")
wait_for 15 "$probe" value "$app" count.One >/dev/null || { echo "the fixture window did not appear" >&2; exit 1; }
value() { "$probe" value "$app" "$1"; }
value_is() { [[ "$(value "$1")" == "$2" ]]; }
# front: the fixture to the front; ends the run when the fixture is gone.
front() {
    kill -0 "$app" 2>/dev/null || { echo "the fixture app exited (another program quit or closed it)" >&2; exit 1; }
    "$probe" front "$app" || echo "  the fixture is not frontmost (frontmost pid $("$probe" frontmost))" >&2
}

# idle_pass <session> <pid>: CPU and memory over --idle seconds with nothing pressed.
idle_pass() {
    local cpu0 t0
    sleep 2
    cpu0="$(usage_of "$2" cpu_ms)"
    t0="$(now_ms)"
    sleep "$idle"
    emit "$1.idle_cpu_percent=$(cpu_percent "$(awk -v a="$(usage_of "$2" cpu_ms)" -v b="$cpu0" 'BEGIN { print a - b }')" $(($(now_ms) - t0)))"
    emit "$1.idle_rss_kib=$(usage_of "$2" rss_kib) $1.idle_footprint_kib=$(usage_of "$2" footprint_kib)"
}

# show_pass <session> <pid> <min layer> <chord> <up fn> <down fn>: --runs activations, each from
# the fixture in front, timed end to end by mac_bench; <up fn> <before> waits until the
# activation's labels are complete, <down fn> <ended> dismisses them and waits for the end.
# Sets `peak_rss` to the largest RSS sampled while labels were up.
show_pass() {
    local session="$1" pid="$2" level="$3" chord="$4" up="$5" down="$6"
    local i before ended line rss external=() costs=() misses=0
    peak_rss=0
    for ((i = 1; i <= runs; i++)); do
        front
        before="$(activations)"
        ended="$(ends)"
        if line="$("$bench" show "$pid" "$level" 5 "$chord")"; then
            external+=("${line%% *}")
            costs+=("${line##* }")
            "$up" "$before" || true
            rss="$(usage_of "$pid" rss_kib)"
            if ((rss > peak_rss)); then peak_rss="$rss"; fi
        else
            misses=$((misses + 1))
        fi
        "$down" "$ended"
    done
    emit "$session.$(stats latency_end_to_end ${external[@]+"${external[@]}"})"
    emit "$session.poll_cost_ms=$(printf '%s\n' ${costs[@]+"${costs[@]}"} | awk '{ s += $1 } END { printf "%.3f\n", NR ? s / NR : 0 }') $session.shown=${#external[@]}/$runs"
    if ((misses)); then emit "$session.no_overlay_within_5s=$misses"; fi
}

# nomouse: activations are the daemon's "labels shown" lines, ends its logged outcomes.
bench_nomouse() {
    local log="$tmp/daemon.log" level cpu0 t0 first_shown internal hits=0 tries=0 misses=() r name before ended label count
    NOMOUSE_LOG=debug "$bin" daemon 2>"$log" &
    daemon=$!
    pids+=("$daemon")
    wait_for 10 grep -q 'daemon ready' "$log" || { echo "the daemon did not start: $(tail -n3 "$log")" >&2; return 1; }
    level="$("$bench" overlay-level)"
    idle_pass macos "$daemon"

    cpu0="$(usage_of "$daemon" cpu_ms)"
    t0="$(now_ms)"
    first_shown="$(shown "$log")"
    activations() { shown "$log"; }
    ends() { outcomes "$log"; }
    nm_up() { wait_for 5 shown_at_least "$log" $(($1 + 1)); }
    nm_down() {
        "$probe" key escape
        wait_for 5 outcomes_at_least "$log" $(($1 + 1)) || true
        wait_for 3 windows_are "$daemon" "$level" 0 || true
    }
    show_pass macos "$daemon" "$level" "$hints_key" nm_up nm_down
    internal="$(grep -oE 'labels shown [0-9]+ ms' "$log" | tail -n +$((first_shown + 1)) | grep -oE '[0-9]+' | tr '\n' ' ')"
    # shellcheck disable=SC2086 # one argument per sample
    emit "macos.$(stats latency_daemon $internal)"
    emit "macos.hints_per_scan=$(grep -oE 'labels shown [0-9]+ ms after the trigger \([0-9]+ hints' "$log" | tail -n1 | grep -oE '[0-9]+ hints' | grep -oE '[0-9]+')"

    for ((r = 1; r <= rounds; r++)); do
        for name in One Two Three Four Five Six Seven Eight Nine Ten; do
            tries=$((tries + 1))
            front
            count="$(value "count.$name")"
            before="$(shown "$log")"
            ended="$(outcomes "$log")"
            "$probe" key "$hints_key"
            label=""
            if wait_for 5 shown_at_least "$log" $((before + 1)); then label="$(label_for "$log" "$name")"; fi
            if [[ -z "$label" ]]; then
                misses+=("r$r:$name(no-label)")
                nm_down "$ended"
                continue
            fi
            "$probe" type "$label"
            if ! wait_for 5 outcomes_at_least "$log" $((ended + 1)); then
                # The label typed did not end the activation: dismiss it before the next one.
                misses+=("r$r:$name(label-$label-not-taken)")
                nm_down "$ended"
                continue
            fi
            if wait_for 3 value_is "count.$name" $((count + 1)); then hits=$((hits + 1)); else misses+=("r$r:$name"); fi
            wait_for 3 windows_are "$daemon" "$level" 0 || true
        done
    done
    emit "macos.active_cpu_percent=$(cpu_percent "$(awk -v a="$(usage_of "$daemon" cpu_ms)" -v b="$cpu0" 'BEGIN { print a - b }')" $(($(now_ms) - t0)))"
    emit "macos.peak_rss_kib=$peak_rss macos.peak_footprint_kib=$(usage_of "$daemon" peak_footprint_kib)"
    emit "macos.clicks=$hits/$tries"
    if ((${#misses[@]})); then emit "macos.misses=${misses[*]}"; fi
    kill "$daemon" 2>/dev/null || true
    wait "$daemon" 2>/dev/null || true
}

# homerow_chord: Homerow's `non-search-shortcut` (such as ⌃Space) as a mac_bench chord.
homerow_chord() {
    local shortcut chord="" key
    shortcut="$(defaults read com.superultra.Homerow non-search-shortcut 2>/dev/null)" || return 1
    [[ "$shortcut" == *"⌃"* ]] && chord+="ctrl+"
    [[ "$shortcut" == *"⌥"* ]] && chord+="alt+"
    [[ "$shortcut" == *"⇧"* ]] && chord+="shift+"
    [[ "$shortcut" == *"⌘"* ]] && chord+="cmd+"
    key="$(printf '%s' "$shortcut" | sed 's/[⌃⌥⇧⌘]//g' | tr '[:upper:]' '[:lower:]')"
    [[ -n "$key" ]] || return 1
    echo "$chord$key"
}

# Homerow: its overlay is any of its windows above the menu bar level (26 and up).
bench_homerow() {
    local pid chord level=26 cpu0 t0 version
    version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' /Applications/Homerow.app/Contents/Info.plist)"
    chord="$(homerow_chord)" || { emit "homerow=$version not measured (no non-search-shortcut set)"; return 0; }
    open -g -a /Applications/Homerow.app
    homerow_started=1
    wait_for 15 pgrep -x Homerow >/dev/null || { emit "homerow=$version did not start"; return 1; }
    pid="$(pgrep -x Homerow)"
    # Its start-up work (reading the accessibility tree, the update check) is not idle.
    sleep 5
    emit "homerow=$version shortcut=$chord"
    idle_pass homerow "$pid"
    cpu0="$(usage_of "$pid" cpu_ms)"
    t0="$(now_ms)"
    # Homerow logs nothing to count: its overlay window alone says when it is up and gone.
    activations() { echo 0; }
    ends() { echo 0; }
    hr_up() { sleep 0.2; }
    hr_down() {
        "$probe" key escape
        wait_for 3 windows_are "$pid" "$level" 0 || true
    }
    show_pass homerow "$pid" "$level" "$chord" hr_up hr_down
    emit "homerow.latency_daemon: not logged by Homerow"
    emit "homerow.active_cpu_percent=$(cpu_percent "$(awk -v a="$(usage_of "$pid" cpu_ms)" -v b="$cpu0" 'BEGIN { print a - b }')" $(($(now_ms) - t0)))"
    emit "homerow.peak_rss_kib=$peak_rss homerow.peak_footprint_kib=$(usage_of "$pid" peak_footprint_kib)"
    emit "homerow.clicks: not measured (its labels are drawn into one window Accessibility cannot read)"
}

status=0
if pgrep -x Homerow >/dev/null; then
    echo "Homerow is running and may hold the same hotkey; quit it and run again" >&2
    exit 1
fi
bench_nomouse || status=1
if ((homerow)); then
    if [[ -d /Applications/Homerow.app ]]; then
        bench_homerow || status=1
    else
        emit "homerow: not measured (not installed)"
    fi
fi
emit "load_at_end=$(loadavg)"
if [[ -n "$out" ]]; then cp "$summary" "$out"; fi
exit "$status"
