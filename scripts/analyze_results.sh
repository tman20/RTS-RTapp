#!/usr/bin/env bash
# analyze_results.sh — parse rt-app logs, dstat CSV, and cyclictest histograms
#                      and produce a Markdown comparison table.
#
# Usage:
#   analyze_results.sh <results-root-dir>
#
# Directory layout expected (as produced by run_scheduler_demo.sh):
#   <results-root>/
#     <scheduler>__<program>/
#       dstat.csv
#       cyclictest_histogram.txt
#       cyclictest.log
#       <log_basename>-<task>-<pid>.log     ← rt-app per-task logs
#
# Output:
#   <results-root>/report.md     — Markdown table
#   <results-root>/report.txt    — plain-text version (same data)
#   stdout                       — summary printed to terminal

set -euo pipefail

BOLD='\033[1m'; CYAN='\033[0;36m'; GREEN='\033[0;32m'
YELLOW='\033[1;33m'; RESET='\033[0m'

info()  { echo -e "${CYAN}[analyze]${RESET} $*"; }
ok()    { echo -e "${GREEN}[analyze]${RESET} $*"; }
warn()  { echo -e "${YELLOW}[analyze]${RESET} $*"; }
die()   { echo -e "\033[0;31m[analyze] ERROR:${RESET} $*" >&2; exit 1; }

# ── parse rt-app log for a run directory ─────────────────────────────────────
# rt-app log line format (space-separated):
#   idx  period  slack_us  cdelay_us  duration_us
# Negative slack = deadline miss.
parse_rtapp_logs() {
    local dir="$1"
    local min_slack=999999 max_slack=-999999
    local total_samples=0 total_slack=0 total_miss=0

    for f in "$dir"/*.log; do
        [[ -f "$f" ]] || continue
        # Skip dstat/cyclictest logs (they don't have the rt-app column format)
        [[ "$(basename "$f")" == dstat* ]]      && continue
        [[ "$(basename "$f")" == cyclictest* ]] && continue
        [[ "$(basename "$f")" == stress_ng* ]]  && continue
        [[ "$(basename "$f")" == vmstat* ]]     && continue

        while IFS= read -r line; do
            # Skip comment/header lines
            [[ "$line" =~ ^[[:space:]]*# ]] && continue
            [[ "$line" =~ ^[[:space:]]*[A-Za-z] ]] && continue
            [[ -z "$line" ]] && continue

            read -r _ _ slack _ _ <<< "$line" 2>/dev/null || continue
            [[ "$slack" =~ ^-?[0-9]+$ ]] || continue

            total_samples=$(( total_samples + 1 ))
            total_slack=$(( total_slack + slack ))
            (( slack < min_slack )) && min_slack=$slack
            (( slack > max_slack )) && max_slack=$slack
            (( slack < 0 )) && total_miss=$(( total_miss + 1 ))
        done < "$f"
    done

    if (( total_samples == 0 )); then
        echo "n/a|n/a|n/a|n/a|n/a"
        return
    fi

    local avg_slack
    avg_slack=$(awk "BEGIN { printf \"%.1f\", $total_slack / $total_samples }")
    echo "${total_samples}|${min_slack}|${max_slack}|${avg_slack}|${total_miss}"
}

# ── parse cyclictest log ──────────────────────────────────────────────────────
parse_cyclictest() {
    local dir="$1"
    local log="${dir}/cyclictest.log"
    local hist="${dir}/cyclictest_histogram.txt"

    if [[ ! -f "$log" ]]; then
        echo "n/a|n/a|n/a"
        return
    fi

    # cyclictest summary lines look like:
    #   T: 0 (12345) P:80 I:1000 C:   30000 Min:      3 Act:    4 Avg:    4 Max:      12
    local min_lat=999999 max_lat=0 sum_lat=0 n=0

    while IFS= read -r line; do
        if [[ "$line" =~ Min:[[:space:]]*([0-9]+).*Avg:[[:space:]]*([0-9]+).*Max:[[:space:]]*([0-9]+) ]]; then
            local tmin="${BASH_REMATCH[1]}"
            local tavg="${BASH_REMATCH[2]}"
            local tmax="${BASH_REMATCH[3]}"
            (( tmin < min_lat )) && min_lat=$tmin
            (( tmax > max_lat )) && max_lat=$tmax
            sum_lat=$(( sum_lat + tavg ))
            n=$(( n + 1 ))
        fi
    done < "$log"

    if (( n == 0 )); then
        echo "n/a|n/a|n/a"
        return
    fi

    local avg_lat
    avg_lat=$(awk "BEGIN { printf \"%.1f\", $sum_lat / $n }")
    echo "${min_lat}|${avg_lat}|${max_lat}"
}

# ── parse dstat CSV for average CPU usage ─────────────────────────────────────
parse_dstat_cpu() {
    local dir="$1"
    local csv="${dir}/dstat.csv"

    [[ -f "$csv" ]] || { echo "n/a"; return; }

    # dstat CSV header includes a "usr" and "sys" column in the cpu section.
    # The column order varies by dstat version; we detect it from the header.
    awk '
        BEGIN { usr_col=-1; sys_col=-1; rows=0; usr_sum=0; sys_sum=0 }
        /^"usr"/ || /^usr/ {
            # Header row — find column indices
            n=split($0,a,",")
            for (i=1;i<=n;i++) {
                gsub(/"/,"",a[i])
                if (a[i]=="usr") usr_col=i
                if (a[i]=="sys") sys_col=i
            }
            next
        }
        /^[0-9]/ {
            if (usr_col<0 || sys_col<0) next
            n=split($0,a,",")
            usr_sum += a[usr_col]+0
            sys_sum += a[sys_col]+0
            rows++
        }
        END {
            if (rows>0)
                printf "%.1f%%usr+%.1f%%sys", usr_sum/rows, sys_sum/rows
            else
                print "n/a"
        }
    ' "$csv"
}

# ── generate report ───────────────────────────────────────────────────────────
generate_report() {
    local root="$1"
    local md="${root}/report.md"
    local txt="${root}/report.txt"

    {
    echo "# RT Scheduler Benchmark Report"
    echo ""
    echo "Generated: $(date)"
    echo "Host:      $(uname -n)  |  Kernel: $(uname -r)"
    echo ""
    echo "## rt-app Slack Statistics"
    echo ""
    echo "| Scheduler | Program | Samples | Min slack (µs) | Avg slack (µs) | Max slack (µs) | Deadline misses |"
    echo "|-----------|---------|---------|---------------|---------------|---------------|----------------|"
    } > "$md"

    local txt_header
    printf "%-18s %-18s %8s %14s %14s %14s %12s\n" \
        "Scheduler" "Program" "Samples" "MinSlack(us)" "AvgSlack(us)" "MaxSlack(us)" "DLMisses" > "$txt"

    for run_dir in "$root"/*/; do
        [[ -d "$run_dir" ]] || continue
        local name
        name="$(basename "$run_dir")"
        # Expect format: <scheduler>__<program>
        local scheduler="${name%%__*}"
        local program="${name##*__}"

        local rt_fields
        rt_fields="$(parse_rtapp_logs "$run_dir")"
        IFS='|' read -r samples min_s max_s avg_s misses <<< "$rt_fields"

        echo "| \`${scheduler}\` | ${program} | ${samples} | ${min_s} | ${avg_s} | ${max_s} | ${misses} |" >> "$md"
        printf "%-18s %-18s %8s %14s %14s %14s %12s\n" \
            "$scheduler" "$program" "$samples" "$min_s" "$avg_s" "$max_s" "$misses" >> "$txt"
    done

    {
    echo ""
    echo "## cyclictest Wakeup Latency (µs)"
    echo ""
    echo "| Scheduler | Program | Min lat (µs) | Avg lat (µs) | Max lat (µs) |"
    echo "|-----------|---------|-------------|-------------|-------------|"
    } >> "$md"

    printf "\n%-18s %-18s %12s %12s %12s\n" \
        "Scheduler" "Program" "MinLat(us)" "AvgLat(us)" "MaxLat(us)" >> "$txt"

    for run_dir in "$root"/*/; do
        [[ -d "$run_dir" ]] || continue
        local name
        name="$(basename "$run_dir")"
        local scheduler="${name%%__*}"
        local program="${name##*__}"

        local cyc_fields
        cyc_fields="$(parse_cyclictest "$run_dir")"
        IFS='|' read -r cmin cavg cmax <<< "$cyc_fields"

        echo "| \`${scheduler}\` | ${program} | ${cmin} | ${cavg} | ${cmax} |" >> "$md"
        printf "%-18s %-18s %12s %12s %12s\n" \
            "$scheduler" "$program" "$cmin" "$cavg" "$cmax" >> "$txt"
    done

    {
    echo ""
    echo "## CPU Utilisation (dstat average)"
    echo ""
    echo "| Scheduler | Program | CPU (usr+sys avg) |"
    echo "|-----------|---------|-------------------|"
    } >> "$md"

    printf "\n%-18s %-18s %20s\n" "Scheduler" "Program" "CPU(usr+sys avg)" >> "$txt"

    for run_dir in "$root"/*/; do
        [[ -d "$run_dir" ]] || continue
        local name
        name="$(basename "$run_dir")"
        local scheduler="${name%%__*}"
        local program="${name##*__}"

        local cpu
        cpu="$(parse_dstat_cpu "$run_dir")"

        echo "| \`${scheduler}\` | ${program} | ${cpu} |" >> "$md"
        printf "%-18s %-18s %20s\n" "$scheduler" "$program" "$cpu" >> "$txt"
    done

    echo "" >> "$md"
    echo "---" >> "$md"
    echo "_Report generated by analyze_results.sh_" >> "$md"

    ok "Report written to: $md"
    ok "Plain text:        $txt"
    echo ""
    echo -e "${BOLD}=== Report Preview ===${RESET}"
    cat "$txt"
}

# ── entrypoint ────────────────────────────────────────────────────────────────
usage() {
    cat <<EOF
Usage: $(basename "$0") <results-root-dir>

Parses all run directories under <results-root-dir> and produces:
  report.md   Markdown table of rt-app slack, cyclictest latency, CPU usage
  report.txt  Plain-text version of the same data

Run directories must be named:  <scheduler>__<program>
(as created by run_scheduler_demo.sh)
EOF
}

main() {
    local root="${1:-}"
    [[ -n "$root" ]] || { usage; exit 1; }
    [[ -d "$root" ]] || die "Directory not found: $root"

    info "Analyzing results in: $root"
    generate_report "$root"
}

main "$@"
