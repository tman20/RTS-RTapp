#!/usr/bin/env bash
# load_scheduler.sh — load and unload Linux scheduler backends
#
# Supports:
#   cfs           — default CFS (no action; just ensures any scx is stopped)
#   sched_fifo    — SCHED_FIFO via schedtool on a target PID/command
#   sched_rr      — SCHED_RR via schedtool on a target PID/command
#   sched_deadline— SCHED_DEADLINE via rt-app JSON (kernel-managed)
#   scx_simple    — sched_ext simple global FIFO
#   scx_central   — sched_ext centralised scheduling on CPU 0
#   scx_qmap      — sched_ext multi-level queue scheduler
#
# Usage:
#   load_scheduler.sh load  <scheduler>
#   load_scheduler.sh unload
#   load_scheduler.sh status
#
# Environment variables:
#   SCX_PID_FILE   path to store the scx daemon PID (default: /tmp/scx_sched.pid)
#   SCHEDTOOL      path to schedtool binary (default: auto-detected)
#   VERBOSE        set non-empty for debug output

set -euo pipefail

SCX_PID_FILE="${SCX_PID_FILE:-/tmp/scx_sched.pid}"
VERBOSE="${VERBOSE:-}"

# ── colour helpers ────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

info()  { echo -e "${CYAN}[load_scheduler]${RESET} $*"; }
ok()    { echo -e "${GREEN}[load_scheduler]${RESET} $*"; }
warn()  { echo -e "${YELLOW}[load_scheduler]${RESET} $*"; }
die()   { echo -e "${RED}[load_scheduler] ERROR:${RESET} $*" >&2; exit 1; }
debug() { [[ -n "$VERBOSE" ]] && echo -e "${BOLD}[debug]${RESET} $*" || true; }

# ── tool detection ────────────────────────────────────────────────────────────
find_tool() {
    local name="$1"
    # prefer locally built copies in this repo
    local repo_root
    repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

    case "$name" in
        schedtool)
            local candidates=(
                "$repo_root/schedtool/schedtool-dl-master/schedtool"
                "$(command -v schedtool 2>/dev/null || true)"
            )
            ;;
        rt-app)
            local candidates=(
                "$repo_root/RT/rt-app-master/src/rt-app"
                "$(command -v rt-app 2>/dev/null || true)"
            )
            ;;
        *)
            local candidates=("$(command -v "$name" 2>/dev/null || true)")
            ;;
    esac

    for c in "${candidates[@]}"; do
        if [[ -x "$c" ]]; then
            echo "$c"
            return 0
        fi
    done
    return 1
}

require_root() {
    [[ $EUID -eq 0 ]] || die "This operation requires root privileges."
}

# ── scx helpers ───────────────────────────────────────────────────────────────
scx_is_loaded() {
    # /sys/kernel/sched_ext/state is 'enabled' when an scx scheduler is active
    local state_file="/sys/kernel/sched_ext/state"
    [[ -f "$state_file" ]] && [[ "$(cat "$state_file" 2>/dev/null)" == "enabled" ]]
}

scx_current() {
    local ops_file="/sys/kernel/sched_ext/root/ops"
    if [[ -f "$ops_file" ]]; then
        cat "$ops_file"
    else
        echo "none"
    fi
}

# Try scxctl (newer systems with scx_loader service), fall back to direct binary.
scx_load_via_ctl() {
    local sched="$1"   # e.g. "simple", "central", "qmap"
    if command -v scxctl &>/dev/null; then
        debug "Using scxctl to load $sched"
        scxctl switch "$sched" && return 0
    fi
    return 1
}

scx_load_binary() {
    local binary="$1"   # full path or name, e.g. scx_simple
    if ! command -v "$binary" &>/dev/null && [[ ! -x "$binary" ]]; then
        warn "Binary not found: $binary"
        return 1
    fi
    debug "Launching $binary in background"
    "$binary" &
    local pid=$!
    echo "$pid" > "$SCX_PID_FILE"
    # Give the scheduler a moment to initialise
    sleep 0.5
    if ! kill -0 "$pid" 2>/dev/null; then
        warn "$binary exited immediately — check dmesg for BPF errors"
        rm -f "$SCX_PID_FILE"
        return 1
    fi
    ok "Loaded $(basename "$binary") (PID $pid)"
    return 0
}

# ── load ─────────────────────────────────────────────────────────────────────
cmd_load() {
    local sched="${1:-cfs}"
    require_root

    # Unload any existing scx scheduler first
    cmd_unload_silent

    case "$sched" in
        cfs)
            ok "Using default CFS scheduler (no scx loaded)"
            ;;

        sched_fifo|sched_rr|sched_deadline)
            ok "Policy '$sched' is applied per-process via schedtool or rt-app."
            ok "No kernel-wide scheduler switch required."
            ;;

        scx_simple|scx_central|scx_qmap)
            info "Loading sched_ext scheduler: $sched"
            # Check kernel support
            if [[ ! -d /sys/kernel/sched_ext ]]; then
                die "Kernel does not expose /sys/kernel/sched_ext — sched_ext not compiled in or module not loaded."
            fi

            local short="${sched#scx_}"   # "simple" | "central" | "qmap"

            # Try scxctl first (preferred, handles lifecycle)
            if scx_load_via_ctl "$short"; then
                ok "Switched to $sched via scxctl"
                return 0
            fi

            # Fall back to running the binary directly
            scx_load_binary "$sched" || die "Could not load $sched"
            ;;

        *)
            die "Unknown scheduler: $sched. Valid: cfs, sched_fifo, sched_rr, sched_deadline, scx_simple, scx_central, scx_qmap"
            ;;
    esac
}

# ── unload ────────────────────────────────────────────────────────────────────
cmd_unload_silent() {
    # Stop scx without printing if nothing was loaded
    if [[ -f "$SCX_PID_FILE" ]]; then
        local pid
        pid=$(cat "$SCX_PID_FILE")
        if kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
        fi
        rm -f "$SCX_PID_FILE"
    fi

    if command -v scxctl &>/dev/null && scx_is_loaded; then
        scxctl switch kernel 2>/dev/null || true
    fi
}

cmd_unload() {
    require_root
    if scx_is_loaded; then
        info "Unloading sched_ext scheduler: $(scx_current)"
        cmd_unload_silent
        ok "Reverted to CFS"
    else
        info "No sched_ext scheduler active; nothing to unload"
    fi
}

# ── status ────────────────────────────────────────────────────────────────────
cmd_status() {
    echo -e "${BOLD}=== Scheduler Status ===${RESET}"

    if [[ -f /sys/kernel/sched_ext/state ]]; then
        local state
        state=$(cat /sys/kernel/sched_ext/state)
        echo "sched_ext state : $state"
        if [[ "$state" == "enabled" ]]; then
            echo "active ops      : $(scx_current)"
        fi
    else
        echo "sched_ext       : not available in this kernel"
    fi

    if [[ -f "$SCX_PID_FILE" ]]; then
        local pid
        pid=$(cat "$SCX_PID_FILE")
        if kill -0 "$pid" 2>/dev/null; then
            echo "scx PID file    : $SCX_PID_FILE (PID $pid — running)"
        else
            echo "scx PID file    : $SCX_PID_FILE (PID $pid — stale)"
        fi
    fi

    # Show scheduling info for currently running rt-app / cyclictest processes
    for name in rt-app cyclictest pipewire ffmpeg; do
        local pids
        pids=$(pgrep -x "$name" 2>/dev/null || true)
        if [[ -n "$pids" ]]; then
            echo ""
            echo "  $name PIDs: $pids"
            for pid in $pids; do
                schedtool "$pid" 2>/dev/null || chrt -p "$pid" 2>/dev/null || true
            done
        fi
    done
}

# ── set per-process policy (helper for run_scheduler_demo.sh) ─────────────────
#
# Usage: load_scheduler.sh set-policy <policy> <priority> <pid|command...>
#
# policy: fifo | rr | batch | other
# priority: 1-99 for fifo/rr, ignored for batch/other
cmd_set_policy() {
    local policy="${1:-other}"
    local prio="${2:-0}"
    shift 2
    local targets=("$@")

    local schedtool_bin
    schedtool_bin="$(find_tool schedtool)" || die "schedtool not found"

    local flag
    case "$policy" in
        fifo)     flag="-F" ;;
        rr)       flag="-R" ;;
        batch)    flag="-B" ;;
        other)    flag="-N" ;;
        *)        die "Unknown policy: $policy" ;;
    esac

    if [[ "${#targets[@]}" -eq 0 ]]; then
        die "set-policy requires at least one PID or command"
    fi

    # If targets look like PIDs, set them; otherwise exec
    if [[ "${targets[0]}" =~ ^[0-9]+$ ]]; then
        info "Setting $policy (prio $prio) on PID(s): ${targets[*]}"
        "$schedtool_bin" "$flag" -p "$prio" "${targets[@]}"
    else
        info "Executing under $policy (prio $prio): ${targets[*]}"
        "$schedtool_bin" "$flag" -p "$prio" -e "${targets[@]}"
    fi
}

# ── entrypoint ────────────────────────────────────────────────────────────────
usage() {
    cat <<EOF
Usage: $(basename "$0") <command> [args]

Commands:
  load <scheduler>              Load scheduler backend (requires root)
  unload                        Stop any active scx scheduler (requires root)
  status                        Show current scheduler state
  set-policy <pol> <prio> <..>  Set per-process policy via schedtool

Schedulers for 'load':
  cfs                           Default Linux CFS (no change)
  sched_fifo                    Apply SCHED_FIFO per-process (use set-policy)
  sched_rr                      Apply SCHED_RR per-process (use set-policy)
  sched_deadline                Apply SCHED_DEADLINE via rt-app JSON
  scx_simple                    sched_ext: simple global FIFO
  scx_central                   sched_ext: centralised on CPU 0
  scx_qmap                      sched_ext: multi-level queue

Environment:
  SCX_PID_FILE  PID file for scx daemon  (default: /tmp/scx_sched.pid)
  VERBOSE       Non-empty for debug output
EOF
}

main() {
    local cmd="${1:-help}"
    shift || true
    case "$cmd" in
        load)         cmd_load "$@" ;;
        unload)       cmd_unload ;;
        status)       cmd_status ;;
        set-policy)   cmd_set_policy "$@" ;;
        help|--help|-h) usage ;;
        *) die "Unknown command: $cmd. Run '$(basename "$0") help'." ;;
    esac
}

main "$@"
