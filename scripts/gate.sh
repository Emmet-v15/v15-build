#!/usr/bin/env bash
# A release never ships code whose checks haven't passed, and never waits
# for checks this builder has passed already (build.yml):
#
#   gate.sh plan   the plan job, with MATRIX (source.sh plan), REPO, REF,
#                  BUILD, BUILDER and BUILDER_SHA (this repository and the
#                  commit of it the run uses) and GH_TOKEN (actions: read):
#                  the build job's
#                  matrix. A check run's jobs check ("part": "check"). A
#                  release's platform builds ("part": "build", job
#                  "<platform>") with its checks beside it, at the same time
#                  on a runner of their own ("part": "check", job "<platform>
#                  check"), unless an earlier run of this builder commit
#                  passed that platform's checks at REF (a check, push check
#                  or release run; never for a section with a checkout at a
#                  branch, which may have moved since). A build's "checked":
#                  that run, "none" (the section has nothing to check) or
#                  empty (its own check job).
#   gate.sh wait   a release's build job before anything leaves the runner,
#                  with PLATFORM, CHECKED and GH_TOKEN (actions: read): when
#                  CHECKED is empty, waits for this run's "<platform> check"
#                  job and fails unless it passed.
# Runs in the run's repository: here, or an app's own builder (README.md,
# "Builders"), whose jobs are named "<its job> / <ours>": names are compared
# without that prefix.
set -euo pipefail
B="$GITHUB_REPOSITORY"
retry() {
  local n
  for n in 1 2 3; do
    "$@" && return 0
    [ "$n" = 3 ] || sleep $((n * 10))
  done
  return 1
}

case "${1:-}" in
  plan)
    if [ -z "${BUILD:-}" ]; then
      matrix=$(jq -c '[.[] | {platform, runner, timeout, part: "check", checked: ""}]' <<< "$MATRIX")
    else
      # the platforms whose checks passed at REF (a full commit), from the
      # runs of this builder commit titled "<repo> <ref>[ release] <nonce>",
      # newest first: a job "<platform>" or "<platform> check" whose "check"
      # step succeeded
      # (a run here is at the builder's commit; a run in an app's own
      # builder repository names the commit of this one that it called)
      found='{}'
      sha="${BUILDER_SHA:-$GITHUB_SHA}"
      if [ ${#REF} = 40 ] && [ -z "${REF//[0-9a-f]/}" ] && [ ${#sha} = 40 ] && [ -z "${sha//[0-9a-f]/}" ]; then
        q=""
        [ "$B" != "${BUILDER:-$B}" ] || q="head_sha=$sha&"
        runs=$(retry gh api "repos/$B/actions/workflows/build.yml/runs?${q}per_page=100" \
          --jq ".workflow_runs[] | select(.id != $GITHUB_RUN_ID and (.display_title | startswith(\"$REPO $REF \"))
            and (.head_sha == \"$sha\" or any(.referenced_workflows[]?; .sha == \"$sha\"))) | .id" \
          | head -10) || runs=""
        for id in $runs; do
          names=$(retry gh api "repos/$B/actions/runs/$id/jobs?per_page=100" \
            --jq '.jobs[] | select(any(.steps[]?; .name == "check" and .conclusion == "success")) | .name | sub("^.* / "; "")') || continue
          while IFS= read -r name; do
            [ -n "$name" ] || continue
            found=$(jq -c --arg p "${name% check}" --arg id "$id" 'if has($p) then . else .[$p] = $id end' <<< "$found")
          done <<< "$names"
        done
      fi
      matrix=$(jq -c --argjson found "$found" '[.[] | {platform, runner, timeout} as $e
        | if .checks == false then $e + {part: "build", checked: "none"}
          elif .reuse and ($found | has($e.platform)) then $e + {part: "build", checked: $found[$e.platform]}
          else ($e + {part: "check", checked: ""}), ($e + {part: "build", checked: ""}) end]' <<< "$MATRIX")
      jq -r '.[] | select(.part == "build") | .platform + ": " + (if .checked == "none" then "nothing to check"
        elif .checked == "" then "checks beside the build" else "checks passed in run " + .checked + ", not run again" end)' <<< "$matrix"
    fi
    echo "matrix=$matrix" >> "$GITHUB_OUTPUT"
    ;;

  wait)
    case "${CHECKED:-}" in
      none) echo "$PLATFORM: nothing to check"; exit 0 ;;
      '') ;;
      *[!0-9]*) echo "::error::CHECKED: a run id"; exit 1 ;;
      *) echo "$PLATFORM: checks passed at this commit in run $CHECKED"; exit 0 ;;
    esac
    name="$PLATFORM check"
    misses=0
    while :; do
      s=$(retry gh api "repos/$B/actions/runs/$GITHUB_RUN_ID/jobs?per_page=100" \
        --jq ".jobs[] | select((.name | sub(\"^.* / \"; \"\")) == \"$name\") | .status + \" \" + (.conclusion // \"\")" | tr -d '\r' | tail -1) || s=""
      case "$s" in
        "completed success") echo "$PLATFORM: checks passed (job \"$name\")"; exit 0 ;;
        completed*) echo "::error::$PLATFORM: the checks did not pass (job \"$name\", ${s#completed }): nothing leaves the runner"; exit 1 ;;
        "") misses=$((misses + 1))
          [ "$misses" -lt 20 ] || { echo "::error::$PLATFORM: no job \"$name\" in this run"; exit 1; } ;;
        *) misses=0 ;;
      esac
      sleep 15
    done
    ;;

  *) echo "usage: gate.sh plan|wait"; exit 1 ;;
esac
