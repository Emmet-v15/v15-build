#!/usr/bin/env bash
# An app's benchmarks (WORKFLOW.md §7, README.md "Benchmarks"): numbers, never pass marks.
# Runs ops/build.json's "bench" commands and its test map's "benches" (one with "env" only
# when that variable is 1), each printing BENCH {json} lines; appends them to the main
# checkout's state/bench/history.jsonl (BENCH_DIR overrides) and compares each with the
# median of its last 5 ok runs here: 3x worse is flagged. It never blocks: exit 0, flagged
# or not, and a bench command that fails is reported (its numbers kept, not as a baseline).
#   bash bench.sh [app] [name]        all of them, or the one named (a map bench's name, or
#                                     a word in a "bench" command)
#   bash bench.sh [app] show          the last run against its baselines
#   bash bench.sh [app] record <name> <value> [unit] [lower|higher]   one number, from a script
# app: its folder, or its name beside this repository; default: the current folder.
# Commands run in the repository's root with their output in files; cargo gets the RAM rule.
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
app=.
if [ $# -gt 0 ]; then
  if [ -d "$1" ]; then app=$1; shift
  elif [ -f "$here/../../$1/ops/build.json" ]; then app="$here/../../$1"; shift; fi
fi
top=$(git -C "$app" rev-parse --show-toplevel 2> /dev/null) || { echo "bench: no repository at $app"; exit 2; }
cd "$top"
case "${1:-}" in
  -h | --help) sed -n '2,/^set /p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
  show) exec node "$here/bench.js" show "$top" ;;
  record) shift; exec node "$here/bench.js" record "$top" "$@" ;;
esac
[ -f ops/build.json ] || { echo "bench: $top has no ops/build.json"; exit 2; }
plan=$(node "$here/bench.js" plan "$top" "${1:-}" | tr -d '\r') || exit 2

ci=${GITHUB_ACTIONS:-}
logs="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/v15-bench/$(basename "$top")"
rm -rf "$logs"
mkdir -p "$logs"
[ -n "$ci" ] || source "$here/ram.sh"
: > "$logs/runs"
n=0
while IFS=$'\t' read -r kind label cmd; do
  [ -n "$kind" ] || continue
  if [ "$kind" = skip ]; then echo "skipped: $label ($cmd)"; continue; fi
  n=$((n + 1))
  log="$logs/$n.log"
  [ -n "$ci" ] || v15_jobs
  t=$(date +%s)
  if bash -c "$cmd" > "$log" 2>&1 < /dev/null; then
    ok=1
    echo "ran ($(($(date +%s) - t)) s): $label"
  else
    ok=0
    echo "FAILED ($(($(date +%s) - t)) s, not blocking): $label: $cmd"
    sed -E 's/\x1b\[[0-9;]*m//g' "$log" | grep -iE "error|panicked|Traceback" | head -10 | grep . || tail -5 "$log"
    echo "   the whole output: $(cygpath -w "$log" 2> /dev/null || echo "$log")"
  fi
  # (node reads the path: C:/... on this PC)
  printf '%s\t%s\t%s\n' "$label" "$ok" "$(cygpath -m "$log" 2> /dev/null || echo "$log")" >> "$logs/runs"
done <<< "$plan"
[ "$n" = 0 ] || node "$here/bench.js" collect "$top" "$logs/runs"
exit 0
