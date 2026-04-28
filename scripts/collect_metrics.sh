#!/usr/bin/env bash
# collect_metrics.sh — start/stop metric collection for an RT scheduler test
#
# Collects:
#   • dstat CSV  — per-second CPU, memory, net, disk, interrupt counters
#   • rt-app logs— per-task wakeup latency, slack, deadline-miss counts
#   • cyclictest histogram (optional) — raw latency distribution
#   • /proc/schedstat snapshot — scheduler runqueue statistics
#
# Usage:
#   collect_metrics.sh start <run-dir> [duration-seconds]
#   collect_metrics.sh stop
#   collect_metrics.sh snapshot <run-dir> <label>   # one-shot schedstat
#
# All PIDs are written to <run-dir>/metrics.pids so that 'stop' can find them.
#
# Environment variables:
#   CYCLICTEST_EXTRA   extra flags forwarded to cyclictest (if present)
#   DSTAT_EXTRA        extra flags forwarded to dstat
#   NO_CYCLICTEST      set non-empty to skip cyclictest collection
#   VERBOSE            set non-empty for debug output

set -euo pipefail

VERBOSE="${VERBOSE:-}"
NO_CYCLICTEST="${NO_CYCLICTEST:-}"

# ── colour helpers ────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

info()  { echo -e "${CYAN}[metrics]${RESET} $*"; }
ok()    { echo -e "${GREEN}[metrics]${RESET} $*"; }
warn()  { echo -e "${YELLOW}[metrics]${RESET} $*"; }
die()   { echo -e "${RED}[metrics] ERROR:${RESET} $*" >&2; exit 1; }
debug() { [[ -n "$VERBOSE" ]] && echo -e "${BOLD}[debug]${RESET} $*" || true; }

# ── helpers ───────────────────────────────────────────────────────────────────
ncpus() { nproc 2>/dev/null || grep -c ^processor /proc/cpuinfo; }

require_dir() {
    local dir="$1"
    mkdir -p "$dir"
}

pids_file() { echo "${1}/metrics.pids"; }

add_pid() {
    local dir="$1" label="$2" pid="$3"
    echo "${label}:${pid}" >> "$(pids_file "$dir")"
    debug "Tracking $label PID $pid"
}

# ── schedstat snapshot ────────────────────────────────────────────────────────
cmd_snapshot() {
    local dir="$1" label="$2"
    require_dir "$dir"
    local out="${dir}/schedstat_${label}.txt"
    {
        echo "# schedstat snapshot: $label at $(date -Iseconds)"
        cat /proc/schedstat
    } > "$out"
    debug "schedstat → $out"

    # Also capture /proc/sched_debug if available (CFS runqueue info)
    if [[ -r /proc/sched_debug ]]; then
        head -200 /proc/sched_debug > "${dir}/sched_debug_${label}.txt" 2>/dev/null || true
    fi
}

# ── start ─────────────────────────────────────────────────────────────────────
cmd_start() {
    local dir="${1:?run-dir required}"
    local duration="${2:-30}"

    require_dir "$dir"
    rm -f "$(pids_file "$dir")"

    info "Starting metric collection in: $dir (${duration}s)"

    # ── dstat ────────────────────────────────────────────────────────────────
    if command -v dstat &>/dev/null; then
        local dstat_csv="${dir}/dstat.csv"
        # -c cpu, -d disk, -n net, -g paging, -y interrupts, -m memory
        # --nocolor for clean CSV, --output for structured data
        dstat -cdngym --nocolor --output "$dstat_csv" \
            ${DSTAT_EXTRA:-} 1 "$duration" \
            > "${dir}/dstat.log" 2>&1 &
        add_pid "$dir" "dstat" $!
        ok "dstat started (CSV: $dstat_csv)"
    else
        warn "dstat not found — skipping CPU/memory time-series"
        # Fallback: use vmstat
        if command -v vmstat &>/dev/null; then
            vmstat -t 1 "$duration" > "${dir}/vmstat.log" 2>&1 &
            add_pid "$dir" "vmstat" $!
            ok "vmstat fallback started"
        fi
    fi

    # ── schedstat before ─────────────────────────────────────────────────────
    cmd_snapshot "$dir" "before"

    # ── cyclictest ───────────────────────────────────────────────────────────
    if [[ -z "$NO_CYCLICTEST" ]] && command -v cyclictest &>/dev/null; then
        local hist_file="${dir}/cyclictest_histogram.txt"
        local cyc_log="${dir}/cyclictest.log"
        local threads
        threads=$(ncpus)
        # -p 80: SCHED_FIFO prio 80; -i 1000: 1 ms interval; -D: duration
        # -n: use clock_nanosleep (avoids gettimeofday drift on tickless kernels)
        # --histogram=1000: build latency histogram up to 1000 µs
        # --quiet: suppress per-iteration output
        cyclictest \
            -p 80 \
            -t "$threads" \
            -i 1000 \
            -n \
            -D "${duration}" \
            --histogram=1000 \
            --histfile="$hist_file" \
            --quiet \
            ${CYCLICTEST_EXTRA:-} \
            > "$cyc_log" 2>&1 &
        add_pid "$dir" "cyclictest" $!
        ok "cyclictest started (${threads} threads, histogram: $hist_file)"
    elif [[ -z "$NO_CYCLICTEST" ]]; then
        warn "cyclictest not found — skipping latency histogram"
    fi

    # ── stress-ng background (optional, low priority) ─────────────────────────
    # Only start if the caller exported STRESS_NG_BACKGROUND=1
    if [[ "${STRESS_NG_BACKGROUND:-}" == "1" ]] && command -v stress-ng &>/dev/null; then
        local sng_log="${dir}/stress_ng.log"
        stress-ng \
            --cpu "$(ncpus)" \
            --timeout "${duration}s" \
            --sched batch \
            --metrics-brief \
            > "$sng_log" 2>&1 &
        add_pid "$dir" "stress-ng" $!
        ok "stress-ng background load started (SCHED_BATCH, all CPUs)"
    fi

    ok "Collection started. PIDs: $(pids_file "$dir")"
}

# ── stop ──────────────────────────────────────────────────────────────────────
cmd_stop() {
    local dir="${1:-}"

    # Determine the pids file — either passed explicitly or infer from current dir
    local pf
    if [[ -n "$dir" ]]; then
        pf="$(pids_file "$dir")"
    else
        # walk parent directories looking for metrics.pids
        pf="$(find . -maxdepth 3 -name metrics.pids | head -1)"
    fi

    if [[ -z "$pf" ]] || [[ ! -f "$pf" ]]; then
        warn "No metrics.pids file found; nothing to stop"
        return 0
    fi

    local run_dir
    run_dir="$(dirname "$pf")"

    info "Stopping metric collection in: $run_dir"

    while IFS=: read -r label pid; do
        if kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
            ok "Stopped $label (PID $pid)"
        else
            debug "$label (PID $pid) already exited"
        fi
    done < "$pf"

    rm -f "$pf"

    # Give collectors a moment to flush their output before snapshotting.
    # We cannot use wait(1) here because those PIDs are children of a
    # different shell invocation (the 'start' call), not of this one.
    sleep 1

    # schedstat after
    cmd_snapshot "$run_dir" "after"

    ok "All metric collectors stopped."
}

# ── summarise latency from rt-app log ─────────────────────────────────────────
cmd_rtapp_summary() {
    local logdir="${1:?logdir required}"
    local basename="${2:-}"

    # rt-app produces files like <basename>-<taskname>-<pid>.log
    local found=0

    for f in "$logdir"/${basename}*.log; do
        [[ -f "$f" ]] || continue
        found=1
        echo ""
        echo "  File: $(basename "$f")"
        # rt-app log columns: Idx Period Slack[us] Cdelay[us] Duration[us]
        # We extract Slack (col 3) to find min/max/avg latency
        awk '
            /^[[:space:]]*[0-9]/ {
                slack=$3; n++
                if (n==1 || slack<min) min=slack
                if (slack>max) max=slack
                sum+=slack
                if (slack<0) miss++
            }
            END {
                if (n>0) {
                    printf "    samples=%d  slack_min=%d us  slack_max=%d us  slack_avg=%.1f us  deadline_miss=%d\n",
                           n, min, max, sum/n, miss+0
                }
            }
        ' "$f"
    done

    [[ $found -eq 1 ]] || warn "No rt-app log files found matching: $pattern"
}

# ── entrypoint ────────────────────────────────────────────────────────────────
usage() {
    cat <<EOF
Usage: $(basename "$0") <command> [args]

Commands:
  start <run-dir> [duration]    Begin collecting metrics (dstat, cyclictest, schedstat)
  stop  [run-dir]               Stop all collectors and take final schedstat snapshot
  snapshot <run-dir> <label>    One-shot /proc/schedstat + sched_debug capture
  rtapp-summary <logdir> [base] Parse rt-app log files and print slack statistics

Environment:
  NO_CYCLICTEST        Skip cyclictest if set
  STRESS_NG_BACKGROUND Set to '1' to launch stress-ng background load
  CYCLICTEST_EXTRA     Extra flags for cyclictest
  DSTAT_EXTRA          Extra flags for dstat
  VERBOSE              Debug output
EOF
}

main() {
    local cmd="${1:-help}"
    shift || true
    case "$cmd" in
        start)          cmd_start "$@" ;;
        stop)           cmd_stop "$@" ;;
        snapshot)       cmd_snapshot "$@" ;;
        rtapp-summary)  cmd_rtapp_summary "$@" ;;
        help|--help|-h) usage ;;
        *) die "Unknown command: $cmd" ;;
    esac
}

main "$@"
