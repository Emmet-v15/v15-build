#!/usr/bin/env bash
# An app's tests, run the same way everywhere: the "test" commands in its
# ops/build.json, in the repository's root, in order. On this PC it is the
# one test command for every app; the builder runs this same file in each
# run's Windows job (check.sh, run.sh), so passing here means passing there.
# Every cargo command must pass --locked (or --frozen): a test never moves
# Cargo.lock.
#   bash test.sh [app]                 the app's folder (any folder inside it), or
#                                      its name beside this repository; default:
#                                      the current folder
#   bash test.sh [app] <file|name>     one test: a test file (Rust: its crate's
#                                      tests in that file), a test map's test, or
#                                      a test's name (cargo, bun)
#   bash test.sh [app] --changed [--since <rev>] [--list]
#                                      what the diff touches (since the merge base
#                                      with origin/main, committed or not), from
#                                      ops/test-map.json; --list only says what
#                                      would run and why
# README.md, "Tests". The plan is test-plan.js's.
# Each command's output goes to a file and only its error lines are shown
# (the builder's log is public). Every command runs; it exits 1 if any
# failed. On this PC cargo gets the RAM rule (ram.sh) before each command.
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# the app: a folder, or a repository's name beside this one; anything else
# is what to run in the current folder's
app=.
if [ $# -gt 0 ] && [ "${1#--}" = "$1" ]; then
  if [ -d "$1" ]; then app=$1; shift
  elif [ -f "$here/../../$1/ops/build.json" ]; then app="$here/../../$1"; shift
  elif [ $# -gt 1 ]; then app=$1; shift; fi
fi
[ -d "$app" ] || app="$here/../../$app"
top=$(git -C "$app" rev-parse --show-toplevel 2> /dev/null) || { echo "test: no repository at $app"; exit 1; }
mode=all sel="" since="" list=0
while [ $# -gt 0 ]; do
  case "$1" in
    --changed) mode=changed ;;
    --since) since="${2:?--since <rev>}"; shift ;;
    --list) list=1 ;;
    -h | --help) sed -n '2,/^set /p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    -*) echo "test: unknown option $1"; exit 1 ;;
    *) [ -z "$sel" ] || { echo "test: one test at a time ($sel, $1)"; exit 1; }
       mode=one sel=$1
       # a file named from here, as the repository's root sees it
       if [ -e "$sel" ]; then sel=$(realpath --relative-to="$top" "$sel"); fi ;;
  esac
  shift
done
cd "$top"
cfg=ops/build.json
[ -f "$cfg" ] || { echo "test: $top has no $cfg"; exit 1; }
# the builder runs the Node .node-version names (and rustup, the Rust
# rust-toolchain.toml pins, here as there)
if [ -f .node-version ] && [ -z "${GITHUB_ACTIONS:-}" ]; then
  want=$(tr -d ' \r\n' < .node-version)
  have=$(node --version 2> /dev/null)
  [ "$have" = "v${want#v}" ] || echo "warning: node ${have:-missing} here, the builder runs ${want#v} (.node-version)"
fi
case "$mode" in
  all) plan=$(node "$here/test-plan.js" "$top" all) ;;
  one) plan=$(node "$here/test-plan.js" "$top" one "$sel") ;;
  changed) plan=$(node "$here/test-plan.js" "$top" changed "$since") ;;
esac || exit 1
plan=$(tr -d '\r' <<< "$plan")
cmds=$(sed -n 's/^run\t//p' <<< "$plan")
[ "$mode" = all ] || sed -n 's/^why\t/  /p' <<< "$plan"
if [ "$list" = 1 ]; then
  [ -n "$cmds" ] && sed 's/^/would run: /' <<< "$cmds" || echo "nothing to run"
  exit 0
fi
[ -n "$cmds" ] || { [ "$mode" = all ] && exit 1; echo "test: $(basename "$top"), nothing to run"; exit 0; }

ci=${GITHUB_ACTIONS:-}
logs="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/v15-test/$(basename "$top")"
rm -rf "$logs"
mkdir -p "$logs"
[ -n "$ci" ] || source "$here/ram.sh"
n=0 failed=0
while IFS= read -r cmd; do
  n=$((n + 1))
  log="$logs/$n.log"
  [ -n "$ci" ] || v15_jobs
  t=$(date +%s)
  if bash -c "$cmd" > "$log" 2>&1 < /dev/null; then
    echo "ok ($(($(date +%s) - t)) s): $cmd"
  else
    failed=$((failed + 1))
    if [ -n "$ci" ]; then echo "::error::$cmd"; else echo "FAILED ($(($(date +%s) - t)) s): $cmd"; fi
    # error lines only (colours off: bun colours them on the runner, and
    # names a failed test "(fail)"); if none exist, the log's last lines
    sed -E 's/\x1b\[[0-9;]*m//g' "$log" > "$log.plain"
    grep -iE "^ *error|error:|error\[|FAILED|\(fail\)|^ *[0-9]+ fail$|unhandled|timed out|panicked at|^E |not ok|Traceback|What went wrong|^\* " "$log.plain" \
      | head -40 | grep . || tail -15 "$log.plain"
    [ -n "$ci" ] || echo "   the whole output: $(cygpath -w "$log" 2> /dev/null || echo "$log")"
  fi
done <<< "$cmds"

if [ "$failed" = 0 ]; then
  echo "test: $(basename "$top"), all $n passed"
else
  echo "test: $(basename "$top"), $failed of $n failed"
  exit 1
fi
