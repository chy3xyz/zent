#!/usr/bin/env bash
#
# Compare `zig build benchmark` ns/op against a recorded baseline.
#
# Usage:
#   bash scripts/bench-compare.sh --save [baseline]   # record current run as baseline
#   bash scripts/bench-compare.sh [baseline]          # compare against baseline (default)
#
# Environment:
#   BENCH_REGRESSION_THRESHOLD_PCT  regression % that fails the check (default 100).
#   The default is deliberately loose: ns/op on a shared/consumer machine has
#   ~±15% run-to-run variance (cold start can spike higher), so 50% is only
#   safe on a dedicated, quiet machine. The CI job treats this as a canary for
#   catastrophic (2x+) regressions.
set -euo pipefail

BASELINE="${1:-scripts/benchmark-baseline.txt}"
THRESHOLD_PCT="${BENCH_REGRESSION_THRESHOLD_PCT:-100}"

if [ "${1:-}" = "--save" ]; then
    BASELINE="${2:-scripts/benchmark-baseline.txt}"
fi

# Run benchmarks and emit "name ns_per_op" pairs from the table.
# Note: the benchmark binary prints its table with std.debug.print (stderr),
# so we capture stderr while discarding zig build's stdout.
#
# Only keep rows that look like the result table (`name  iterations  ns/op`).
# Diagnostic lines from individual benches (`#6 wait 30x12: …`, `warning: …`)
# used to land in the baseline as `$1,$3` garbage; a non-numeric / zero base
# then made awk die with `division by zero` on the compare step (v0.98.0 CI).
run_bench() {
    # Warmup run: the first process after build pays cold-start cost
    # (allocator/mmap/CPU frequency ramp) that skews ns/op upward.
    zig build benchmark -Doptimize=ReleaseFast >/dev/null 2>&1 || true
    local out
    out="$(zig build benchmark -Doptimize=ReleaseFast 2>&1 1>/dev/null)" || {
        echo "benchmark: zig build benchmark failed" >&2
        return 1
    }
    printf '%s\n' "$out" | awk '
        # Table rows are right-aligned: name, iterations, ns/op — all three
        # fields present, name contains a slash (builder/…, pool/…, …), and
        # ns/op is a positive integer.
        $1 ~ /^[A-Za-z0-9_.\/-]+\/[A-Za-z0-9_.\/-]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[1-9][0-9]*$/ {
            print $1, $3
        }
    '
}

if [ "${1:-}" = "--save" ]; then
    tmp="$(mktemp)"
    trap 'rm -f "$tmp"' EXIT
    run_bench > "$tmp"
    if [ ! -s "$tmp" ]; then
        echo "benchmark: no benchmark rows parsed; refusing to overwrite $BASELINE" >&2
        exit 1
    fi
    mv "$tmp" "$BASELINE"
    echo "baseline saved to $BASELINE"
    exit 0
fi

if [ ! -f "$BASELINE" ]; then
    echo "baseline $BASELINE not found; record one with: bash scripts/bench-compare.sh --save" >&2
    exit 2
fi

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
run_bench > "$tmp"

fail=0
compared=0
while read -r name ns; do
    [ -n "$name" ] || continue
    # Guard: current ns must be a positive integer (parser already filters, but
    # keep the compare step hard against a hand-edited baseline).
    case "$ns" in
        ''|*[!0-9]*|0) continue ;;
    esac
    base="$(awk -v n="$name" '$1==n { print $2; exit }' "$BASELINE")"
    if [ -z "$base" ]; then
        echo "NEW benchmark (no baseline): $name ${ns}ns/op"
        continue
    fi
    case "$base" in
        ''|*[!0-9]*|0) continue ;;
    esac
    compared=$((compared + 1))
    regress="$(awk -v b="$base" -v c="$ns" 'BEGIN { if (b+0 == 0) { print 0; exit } printf "%.0f", (c-b)/b*100 }')"
    if [ "$regress" -gt "$THRESHOLD_PCT" ]; then
        echo "REGRESSION: $name ${base}ns -> ${ns}ns (+${regress}%)"
        fail=1
    fi
done < "$tmp"

if [ "$compared" -eq 0 ]; then
    echo "benchmark: 0 benchmarks compared against $BASELINE" >&2
    exit 1
fi

if [ "$fail" -ne 0 ]; then
    echo "benchmark regression over ${THRESHOLD_PCT}% threshold" >&2
    exit 1
fi
echo "benchmarks within ${THRESHOLD_PCT}% of baseline"
