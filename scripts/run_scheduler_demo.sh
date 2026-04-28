#!/usr/bin/env bash
# run_scheduler_demo.sh — demonstrate how cyclictest, PipeWire, and FFmpeg
#                         behave under different Linux RT scheduler backends.
#
# Schedulers tested:
#   sched_fifo    — SCHED_FIFO  per-process (via schedtool)
#   sched_rr      — SCHED_RR    per-process (via schedtool)
#   sched_deadline— SCHED_DEADLINE per-task (via rt-app JSON)
#   scx_simple    — sched_ext simple global FIFO (requires BPF kernel)
#   scx_central   — sched_ext centralised on CPU 0
#   scx_qmap      — sched_ext multi-level queue scheduler
#
# Target programs simulated via rt-app JSON:
#   cyclictest    — periodic latency probe (1 ms timer, SCHED_FIFO 80)
#   pipewire      — audio server (5.33 ms period, SCHED_FIFO 89)
#   ffmpeg        — video encoder pipeline (33.3 ms frame, mixed policy)
#
# For each (scheduler, program) pair the script:
#   1. Loads the scheduler backend (scx or notes per-process policy)
#   2. Starts metric collection (dstat, cyclictest, schedstat)
#   3. Runs the rt-app simulation
#   4. Optionally runs the real binary under schedtool (if installed)
#   5. Stops metric collection
#   6. Unloads scx (if applicable)
#
# Results are written to:
#   ./results/<timestamp>/<scheduler>__<program>/
#
# At the end, analyze_results.sh generates report.md and report.txt.
#
# Usage:
#   sudo ./scripts/run_scheduler_demo.sh [options]
#
# Options:
#   -d <seconds>    Duration per test (default: 30)
#   -o <dir>        Output root directory (default: ./results/<timestamp>)
#   -s <list>       Comma-separated scheduler list (default: all)
#   -p <list>       Comma-separated program list (default: all)
#   -b              Enable stress-ng background load
#   -r              Run real binaries via schedtool (requires cyclictest/ffmpeg)
#   -n              Dry run — print commands without executing
#   -v              Verbose output
#   -h              Show this help
#
# Environment:
#   REPO_ROOT       Override auto-detected repo root
#   SCX_PID_FILE    PID file for scx daemon (passed to load_scheduler.sh)

set -euo pipefail

# ── defaults ──────────────────────────────────────────────────────────────────
DURATION=30
OUTPUT_ROOT=""
SCHEDULERS_ARG=""
PROGRAMS_ARG=""
BACKGROUND_STRESS=0
RUN_REAL_BINARIES=0
DRY_RUN=0
VERBOSE=0

# ── colour helpers ────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; MAGENTA='\033[0;35m'; BOLD='\033[1m'; RESET='\033[0m'

info()    { echo -e "${CYAN}[demo]${RESET} $*"; }
ok()      { echo -e "${GREEN}[demo]${RESET} $*"; }
warn()    { echo -e "${YELLOW}[demo]${RESET} $*"; }
section() { echo -e "\n${BOLD}${MAGENTA}══ $* ══${RESET}"; }
die()     { echo -e "${RED}[demo] ERROR:${RESET} $*" >&2; exit 1; }
debug()   { (( VERBOSE )) && echo -e "${BOLD}[debug]${RESET} $*" || true; }

run() {
    debug "CMD: $*"
    if (( DRY_RUN )); then
        echo "  [dry-run] $*"
    else
        "$@"
    fi
}

# ── resolve paths ─────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${REPO_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"

CONFIGS_DIR="${REPO_ROOT}/configs"
SCRIPTS_DIR="${REPO_ROOT}/scripts"

LOAD_SCHED="${SCRIPTS_DIR}/load_scheduler.sh"
COLLECT_METRICS="${SCRIPTS_DIR}/collect_metrics.sh"
ANALYZE="${SCRIPTS_DIR}/analyze_results.sh"

# Prefer locally built tools; fall back to PATH
find_bin() {
    local name="$1"
    local local_path="$2"
    if [[ -x "$local_path" ]]; then
        echo "$local_path"
    elif command -v "$name" &>/dev/null; then
        command -v "$name"
    else
        echo ""
    fi
}

RTAPP_BIN="$(find_bin rt-app "${REPO_ROOT}/RT/rt-app-master/src/rt-app")"
SCHEDTOOL_BIN="$(find_bin schedtool "${REPO_ROOT}/schedtool/schedtool-dl-master/schedtool")"

# ── option parsing ────────────────────────────────────────────────────────────
usage() {
    sed -n '/^# Usage:/,/^[^#]/{ /^#/{ s/^# \?//; p } }' "$0"
    cat <<EOF

Options:
  -d <seconds>  Duration per test (default: 30)
  -o <dir>      Output root (default: ./results/<timestamp>)
  -s <list>     Schedulers: sched_fifo,sched_rr,sched_deadline,scx_simple,scx_central,scx_qmap
  -p <list>     Programs: cyclictest,pipewire,ffmpeg
  -b            Enable stress-ng SCHED_BATCH background load
  -r            Also run real binaries via schedtool (requires tools installed)
  -n            Dry run
  -v            Verbose
  -h            Help
EOF
}

while getopts "d:o:s:p:brnvh" opt; do
    case "$opt" in
        d) DURATION="$OPTARG" ;;
        o) OUTPUT_ROOT="$OPTARG" ;;
        s) SCHEDULERS_ARG="$OPTARG" ;;
        p) PROGRAMS_ARG="$OPTARG" ;;
        b) BACKGROUND_STRESS=1 ;;
        r) RUN_REAL_BINARIES=1 ;;
        n) DRY_RUN=1 ;;
        v) VERBOSE=1 ;;
        h) usage; exit 0 ;;
        *) usage; exit 1 ;;
    esac
done

# ── scheduler and program lists ───────────────────────────────────────────────
ALL_SCHEDULERS=(sched_fifo sched_rr sched_deadline scx_simple scx_central scx_qmap)
ALL_PROGRAMS=(cyclictest pipewire ffmpeg)

IFS=',' read -ra SCHEDULERS <<< "${SCHEDULERS_ARG:-$(IFS=,; echo "${ALL_SCHEDULERS[*]}")}"
IFS=',' read -ra PROGRAMS   <<< "${PROGRAMS_ARG:-$(IFS=,; echo "${ALL_PROGRAMS[*]}")}"

# ── output directory ──────────────────────────────────────────────────────────
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
OUTPUT_ROOT="${OUTPUT_ROOT:-${REPO_ROOT}/results/${TIMESTAMP}}"
(( DRY_RUN )) || mkdir -p "$OUTPUT_ROOT"

# ── sanity checks ─────────────────────────────────────────────────────────────
check_requirements() {
    section "Checking requirements"

    [[ $EUID -eq 0 ]] || die "Must run as root (scheduler changes require CAP_SYS_NICE + CAP_SYS_ADMIN)"

    if [[ -z "$RTAPP_BIN" ]]; then
        warn "rt-app not found at ${REPO_ROOT}/RT/rt-app-master/src/rt-app and not in PATH."
        warn "Build it first:"
        warn "  cd ${REPO_ROOT}/RT/rt-app-master && autoreconf -i && ./configure && make"
        die "rt-app required"
    fi
    ok "rt-app: $RTAPP_BIN"

    if [[ -n "$SCHEDTOOL_BIN" ]]; then
        ok "schedtool: $SCHEDTOOL_BIN"
    else
        warn "schedtool not found — per-process policy demos will be skipped"
        warn "Build it: cd ${REPO_ROOT}/schedtool/schedtool-dl-master && make"
    fi

    command -v dstat      &>/dev/null && ok "dstat: $(command -v dstat)"      || warn "dstat not found — install dstat/pcp-system-tools"
    command -v cyclictest &>/dev/null && ok "cyclictest: $(command -v cyclictest)" || warn "cyclictest not found — latency histogram skipped"
    command -v stress-ng  &>/dev/null && ok "stress-ng: $(command -v stress-ng)"  || warn "stress-ng not found"

    if [[ -d /sys/kernel/sched_ext ]]; then
        ok "sched_ext: /sys/kernel/sched_ext present"
    else
        warn "sched_ext not available — scx_* scheduler tests will be skipped"
    fi
}

# ── map program name → rt-app JSON configs ────────────────────────────────────
# Returns two configs: [0]=standard policy version, [1]=RT-tuned version
program_configs() {
    local program="$1" scheduler="$2"
    case "$program" in
        cyclictest)
            if [[ "$scheduler" == "sched_deadline" ]]; then
                echo "${CONFIGS_DIR}/cyclictest_deadline.json"
            else
                echo "${CONFIGS_DIR}/cyclictest_fifo.json"
            fi
            ;;
        pipewire)
            if [[ "$scheduler" == "sched_deadline" ]]; then
                echo "${CONFIGS_DIR}/pipewire_deadline.json"
            else
                echo "${CONFIGS_DIR}/pipewire_sim.json"
            fi
            ;;
        ffmpeg)
            if [[ "$scheduler" == "sched_fifo" ]] || [[ "$scheduler" == "sched_rr" ]]; then
                echo "${CONFIGS_DIR}/ffmpeg_fifo.json"
            else
                echo "${CONFIGS_DIR}/ffmpeg_sim.json"
            fi
            ;;
        *)
            die "Unknown program: $program"
            ;;
    esac
}

# ── adjust rt-app JSON log dir and duration at runtime ───────────────────────
# rt-app's logdir and duration are baked into the JSON; patch them on the fly
# so that the -d flag from the command line actually takes effect.
prepare_json() {
    local json_src="$1" run_dir="$2" duration="$3"
    local json_tmp="${run_dir}/rtapp_config.json"

    sed \
        -e "s|\"logdir\":[[:space:]]*\"[^\"]*\"|\"logdir\": \"${run_dir}\"|g" \
        -e "s|\"duration\":[[:space:]]*[0-9][0-9]*|\"duration\": ${duration}|g" \
        "$json_src" > "$json_tmp"

    echo "$json_tmp"
}

# ── run real binary via schedtool (optional) ──────────────────────────────────
run_real_binary() {
    local program="$1" scheduler="$2" run_dir="$3"

    [[ -n "$SCHEDTOOL_BIN" ]] || { debug "schedtool absent, skipping real binary"; return; }

    local log="${run_dir}/real_binary.log"

    case "$program" in
        cyclictest)
            if ! command -v cyclictest &>/dev/null; then
                debug "cyclictest binary not found, skipping"
                return
            fi
            local fifo_flag="-F" prio=80
            case "$scheduler" in
                sched_rr)       fifo_flag="-R"; prio=80 ;;
                sched_deadline) fifo_flag="-F"; prio=80 ;;  # cyclictest manages its own policy
                scx_*)          fifo_flag="-N"; prio=0  ;;  # scx manages scheduling globally
            esac
            info "  [real] cyclictest via schedtool ($scheduler)"
            run "$SCHEDTOOL_BIN" "$fifo_flag" -p "$prio" -e \
                cyclictest -p 80 -t "$(nproc)" -i 1000 \
                -D "$DURATION" --quiet --histogram=1000 \
                --histfile="${run_dir}/cyclictest_real_hist.txt" \
                > "$log" 2>&1 &
            REAL_PID=$!
            ;;

        pipewire)
            if ! command -v pipewire &>/dev/null; then
                debug "pipewire binary not found, skipping real binary"
                return
            fi
            info "  [real] pipewire via schedtool ($scheduler)"
            # PipeWire manages its own RT threads; schedtool sets the outer process
            local fifo_flag="-N" prio=0
            [[ "$scheduler" == sched_fifo ]] && { fifo_flag="-F"; prio=20; }
            [[ "$scheduler" == sched_rr   ]] && { fifo_flag="-R"; prio=20; }
            run "$SCHEDTOOL_BIN" "$fifo_flag" -p "$prio" -e \
                pipewire > "$log" 2>&1 &
            REAL_PID=$!
            sleep 2  # allow pipewire to initialise
            ;;

        ffmpeg)
            # FFmpeg transcoding with a synthetic input (test source → /dev/null)
            if ! command -v ffmpeg &>/dev/null; then
                debug "ffmpeg binary not found, skipping real binary"
                return
            fi
            info "  [real] ffmpeg via schedtool ($scheduler)"
            local fifo_flag="-N" prio=0
            [[ "$scheduler" == sched_fifo ]] && { fifo_flag="-F"; prio=60; }
            [[ "$scheduler" == sched_rr   ]] && { fifo_flag="-R"; prio=30; }
            run "$SCHEDTOOL_BIN" "$fifo_flag" -p "$prio" -e \
                ffmpeg -loglevel error \
                -f lavfi -i "testsrc=size=1920x1080:rate=30:duration=${DURATION}" \
                -f lavfi -i "sine=frequency=440:duration=${DURATION}" \
                -c:v libx264 -preset fast -crf 23 \
                -c:a aac -b:a 128k \
                -f null /dev/null \
                > "$log" 2>&1 &
            REAL_PID=$!
            ;;
    esac
}

# ── run one (scheduler, program) test ────────────────────────────────────────
run_test() {
    local scheduler="$1" program="$2"
    local run_dir="${OUTPUT_ROOT}/${scheduler}__${program}"

    section "$scheduler / $program"
    (( DRY_RUN )) || mkdir -p "$run_dir"

    # 1. Load scheduler backend
    info "Loading scheduler: $scheduler"
    if (( DRY_RUN )); then
        echo "  [dry-run] $LOAD_SCHED load $scheduler"
    else
        export SCX_PID_FILE="${run_dir}/scx.pid"
        "$LOAD_SCHED" load "$scheduler" 2>&1 | tee "${run_dir}/scheduler_load.log" || {
            warn "Failed to load $scheduler — skipping this test"
            return
        }
    fi

    # 2. Start metric collection
    info "Starting metric collection"
    if (( BACKGROUND_STRESS )); then
        export STRESS_NG_BACKGROUND=1
    fi
    (( DRY_RUN )) || VERBOSE="${VERBOSE}" "$COLLECT_METRICS" start "$run_dir" "$DURATION"

    # 3. Pick and patch the rt-app JSON
    local json_src
    json_src="$(program_configs "$program" "$scheduler")"

    if [[ ! -f "$json_src" ]]; then
        warn "Config not found: $json_src — skipping"
    else
        local json_tmp
        (( DRY_RUN )) && json_tmp="$json_src" || json_tmp="$(prepare_json "$json_src" "$run_dir" "$DURATION")"

        info "Running rt-app simulation: $(basename "$json_src")"
        debug "  JSON: $json_tmp"

        # Apply per-process policy via schedtool for SCHED_FIFO/RR tests
        local schedtool_prefix=()
        if [[ -n "$SCHEDTOOL_BIN" ]]; then
            case "$scheduler" in
                sched_fifo)
                    schedtool_prefix=("$SCHEDTOOL_BIN" -F -p 50 -e)
                    ;;
                sched_rr)
                    schedtool_prefix=("$SCHEDTOOL_BIN" -R -p 50 -e)
                    ;;
                # SCHED_DEADLINE tasks set their own policy via JSON; scx manages globally
            esac
        fi

        # timeout(1) enforces the wall-clock limit; rt-app's own "duration"
        # field (patched above) is the primary mechanism, but timeout is a
        # safety net in case the sed substitution missed or rt-app hangs.
        run timeout "$((DURATION + 5))" \
            "${schedtool_prefix[@]}" "$RTAPP_BIN" "$json_tmp" \
            > "${run_dir}/rtapp.log" 2>&1 &
        RTAPP_PID=$!

        # Optionally run the real binary alongside
        REAL_PID=0
        if (( RUN_REAL_BINARIES )); then
            run_real_binary "$program" "$scheduler" "$run_dir"
        fi

        # Wait for rt-app (it runs for DURATION seconds, then exits)
        info "Waiting ${DURATION}s for rt-app to complete..."
        if ! (( DRY_RUN )); then
            wait "$RTAPP_PID" 2>/dev/null || warn "rt-app exited with error (check ${run_dir}/rtapp.log)"
        fi

        # Stop real binary if still running
        if (( REAL_PID > 0 )) && kill -0 "$REAL_PID" 2>/dev/null; then
            kill "$REAL_PID" 2>/dev/null || true
            wait "$REAL_PID" 2>/dev/null || true
        fi
    fi

    # 4. Stop metric collection
    info "Stopping metric collection"
    (( DRY_RUN )) || VERBOSE="${VERBOSE}" "$COLLECT_METRICS" stop "$run_dir"

    # 5. Unload scx scheduler
    info "Unloading scheduler"
    if (( DRY_RUN )); then
        echo "  [dry-run] $LOAD_SCHED unload"
    else
        export SCX_PID_FILE="${run_dir}/scx.pid"
        "$LOAD_SCHED" unload 2>&1 | tee -a "${run_dir}/scheduler_load.log" || true
    fi

    ok "Test complete: ${scheduler}/${program} → $run_dir"
}

# ── background stress-ng fixture (run alongside rt-app) ───────────────────────
run_stress_fixture() {
    local run_dir="$1"
    if (( ! BACKGROUND_STRESS )); then return; fi
    if ! command -v stress-ng &>/dev/null; then
        warn "stress-ng not found, skipping background stress"
        return
    fi
    info "Launching stress-ng background (SCHED_BATCH, $(nproc) CPUs)"
    run stress-ng --cpu "$(nproc)" --timeout "${DURATION}s" \
        --sched batch --metrics-brief \
        > "${run_dir}/stress_ng_extra.log" 2>&1 &
    STRESS_PID=$!
}

# ── print environment ─────────────────────────────────────────────────────────
print_env() {
    section "RT Scheduler Demo — Environment"
    echo "  Repo root    : $REPO_ROOT"
    echo "  rt-app       : ${RTAPP_BIN:-NOT FOUND}"
    echo "  schedtool    : ${SCHEDTOOL_BIN:-NOT FOUND}"
    echo "  Output root  : $OUTPUT_ROOT"
    echo "  Duration     : ${DURATION}s per test"
    echo "  Schedulers   : ${SCHEDULERS[*]}"
    echo "  Programs     : ${PROGRAMS[*]}"
    echo "  Stress load  : $(( BACKGROUND_STRESS )) (1=enabled)"
    echo "  Real binaries: $(( RUN_REAL_BINARIES )) (1=enabled)"
    echo "  Dry run      : $(( DRY_RUN )) (1=enabled)"
    echo "  Kernel       : $(uname -r)"
    echo "  CPUs         : $(nproc)"
    echo ""
}

# ── entrypoint ────────────────────────────────────────────────────────────────
main() {
    check_requirements
    print_env

    local total=$(( ${#SCHEDULERS[@]} * ${#PROGRAMS[@]} ))
    local current=0

    RTAPP_PID=0
    REAL_PID=0

    for scheduler in "${SCHEDULERS[@]}"; do
        # Skip scx_* if kernel lacks sched_ext support
        if [[ "$scheduler" == scx_* ]] && [[ ! -d /sys/kernel/sched_ext ]]; then
            warn "Skipping $scheduler — sched_ext not available in kernel $(uname -r)"
            continue
        fi

        for program in "${PROGRAMS[@]}"; do
            current=$(( current + 1 ))
            section "Test $current / $total"
            run_test "$scheduler" "$program"
        done
    done

    section "All tests complete"
    ok "Results: $OUTPUT_ROOT"

    # Generate report
    if [[ -d "$OUTPUT_ROOT" ]] && ! (( DRY_RUN )); then
        info "Generating report..."
        "$ANALYZE" "$OUTPUT_ROOT"
    fi

    echo ""
    ok "Done. To view the report:"
    echo "  cat ${OUTPUT_ROOT}/report.txt"
    echo "  # or open ${OUTPUT_ROOT}/report.md in a Markdown viewer"
}

# Ensure scx is cleaned up on exit
cleanup() {
    if [[ -n "${SCX_PID_FILE:-}" ]] && [[ -f "$SCX_PID_FILE" ]]; then
        "$LOAD_SCHED" unload 2>/dev/null || true
    fi
    # Kill any leftover background processes
    for pid_var in RTAPP_PID REAL_PID; do
        local pid="${!pid_var:-0}"
        (( pid > 0 )) && kill "$pid" 2>/dev/null || true
    done
}
trap cleanup EXIT INT TERM

main "$@"
