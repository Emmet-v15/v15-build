#!/usr/bin/env bash
# push.yml's last step: every new commit on an app's main gets the builder's
# checks, and the owner hears when one fails. The heads come from source.sh
# head ($RUNNER_TEMP/heads, "<repo> <sha> <branch>"); GH_TOKEN is the run's
# own token (actions: write, issues: write), no app's secret.
#
#   1. A head without a push check gets one: build.yml at that commit, run
#      "<repo> <sha> push", with no build id (checks and tests only: nothing
#      is built for release, signed, kept or published) and cache "none" (no
#      build cache restored or saved: it passes only as a clean runner
#      builds it). An app's push checks queue (build.yml's concurrency group
#      <repo>-push); a newer push replaces one still waiting.
#   2. A head's finished push check is reported in an issue here, "push
#      check: <repo>": a failure opens it (or adds the run to the open one)
#      and mentions the owner; the head passing closes it. A failure outside
#      the app's own steps (a lost runner, a network fault in setup) runs
#      once more first, as dispatch.sh does.
# In an app's own builder repository (README.md, "Builders") its push.yml calls
# ours, so this runs there: its runs, its issues.
# The logs are public, and so is the issue: the app's name, the commit, the
# failed jobs and steps and the failed steps' error lines, all of which the
# run's own log shows.
set -uo pipefail
B="$GITHUB_REPOSITORY"
web="$GITHUB_SERVER_URL/$B/actions/runs"
heads="$RUNNER_TEMP/heads"
[ -s "$heads" ] || { echo "no app's head was read"; exit 1; }

runs=$(gh run list --repo "$B" --workflow build.yml --limit 500 --json databaseId,displayTitle,status,conclusion,attempt \
  -q '.[] | select(.displayTitle | endswith(" push")) | [.databaseId, .displayTitle, .status, (.conclusion // "-"), .attempt] | @tsv' \
  | tr -d '\r') || { echo "the builder's runs weren't listed"; exit 1; }

# the steps that fail because of the app (dispatch.sh's _v15_app_step)
app_step() { case "$1" in kit | check | release | encrypt | symbols) return 0 ;; esac; return 1; }
summary() { echo "$1" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"; }
issue_of() {
  gh issue list --repo "$B" --state open --limit 100 --json number,title \
    -q ".[] | select(.title == \"push check: $1\") | .number" | head -1 | tr -d '\r'
}

summary "| app | commit | push check |"
summary "|---|---|---|"
failed=0
# (the heads on fd 3: gh never reads them)
while read -r repo sha branch <&3; do
  [ -n "$sha" ] || continue
  short=${sha:0:7}
  line=$(awk -F'\t' -v t="$repo $sha push" '$2 == t { print; exit }' <<< "$runs")
  if [ -z "$line" ]; then
    if gh workflow run build.yml --repo "$B" --ref "$GITHUB_REF_NAME" \
      -f repo="$repo" -f ref="$sha" -f cache=none -f nonce=push > /dev/null; then
      echo "$repo $short: check started"
      summary "| $repo | $short | started |"
    else
      echo "::error::$repo $short: the check didn't start"
      failed=1
    fi
    continue
  fi
  IFS=$'\t' read -r id _ status concl attempt <<< "$line"
  if [ "$status" != completed ]; then
    echo "$repo $short: $status, $web/$id"
    summary "| $repo | $short | [$status]($web/$id) |"
    continue
  fi
  case "$concl" in
    success)
      n=$(issue_of "$repo")
      [ -z "$n" ] || gh issue close "$n" --repo "$B" --comment "\`$repo\` $branch at \`$short\` passes: $web/$id" > /dev/null
      echo "$repo $short: passes${n:+, #$n closed}"
      summary "| $repo | $short | [passes]($web/$id) |"
      ;;
    cancelled | skipped | neutral)
      echo "$repo $short: $concl, $web/$id"
      summary "| $repo | $short | [$concl]($web/$id) |"
      ;;
    *)
      jobs=$(gh run view "$id" --repo "$B" --json jobs \
        -q '.jobs[] | [(.name | sub("^.* / "; "")), (.conclusion // "-"), ([.steps[]? | select(.conclusion == "failure") | .name][0] // "-")] | @tsv' | tr -d '\r')
      infra=1
      while IFS=$'\t' read -r _ c step; do
        if [ "$c" = failure ] && app_step "$step"; then infra=0; fi
      done <<< "$jobs"
      if [ "$infra" = 1 ] && [ "${attempt:-1}" -lt 2 ] && gh run rerun "$id" --repo "$B" --failed > /dev/null; then
        echo "$repo $short: failed outside the app's steps, its failed jobs once more"
        summary "| $repo | $short | [rerun]($web/$id) |"
        continue
      fi
      summary "| $repo | $short | [**fails**]($web/$id) |"
      n=$(issue_of "$repo")
      if [ -n "$n" ] && gh issue view "$n" --repo "$B" --json body,comments -q '.body, .comments[].body' | grep -qE "runs/$id([^0-9]|$)"; then
        echo "$repo $short: fails, in #$n"
        continue
      fi
      lines=$(gh run view "$id" --repo "$B" --log-failed 2> /dev/null | sed -E 's/^[^\t]*\t[^\t]*\t[^ ]+ //' \
        | awk '/##\[group\]/ { skip = 1 } /##\[endgroup\]/ { skip = 0; next } !skip' | grep . | sed 's/```/'"'''"'/g' | tail -40)
      body="@$GITHUB_REPOSITORY_OWNER \`$repo\` $branch at \`$short\` fails the builder's checks: $web/$id

$(while IFS=$'\t' read -r name c step; do
        [ -n "$name" ] && [ "$c" != success ] && echo "- $name: $c${step:+ at $step}" | sed 's/ at -$//'
      done <<< "$jobs")
${lines:+
\`\`\`text
$lines
\`\`\`}"
      if [ -n "$n" ]; then
        gh issue comment "$n" --repo "$B" --body "$body" > /dev/null && echo "$repo $short: fails, added to #$n" || failed=1
      else
        gh issue create --repo "$B" --title "push check: $repo" --body "$body" > /dev/null && echo "$repo $short: fails, issue opened" || failed=1
      fi
      ;;
  esac
done 3< "$heads"
exit $failed
