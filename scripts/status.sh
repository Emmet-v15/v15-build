#!/usr/bin/env bash
# Each app's last push check (push.yml), one line each: the app, the commit,
# the result, how long ago, the run. Then the poller itself (GitHub turns a
# scheduled workflow off after 60 days without a commit here) and the open
# "push check" issues. Needs gh signed in; reads only.
#   bash ~/projects/v15-build/scripts/status.sh
B="${V15_BUILDER:-Emmet-v15/v15-build}"
web="https://github.com/$B/actions/runs"
now=$(date +%s)
# the apps push.yml reads
apps=$(sed -nE 's/^ +REPO: ([A-Za-z0-9._-]+)$/\1/p' "$(dirname "$0")/../.github/workflows/push.yml" | tr '\n' ' ')
ago() {
  local s=$((now - $(date -d "$1" +%s)))
  if [ "$s" -lt 3600 ]; then echo "$((s / 60))m ago"; elif [ "$s" -lt 172800 ]; then echo "$((s / 3600))h ago"; else echo "$((s / 86400))d ago"; fi
}
gh run list --repo "$B" --workflow build.yml --limit 500 --json databaseId,displayTitle,status,conclusion,createdAt \
  -q '.[] | select(.displayTitle | endswith(" push")) | [.databaseId, .displayTitle, .status, (.conclusion // "-"), .createdAt] | @tsv' \
  | tr -d '\r' | awk -F'\t' -v apps=" $apps " '{ split($2, t, " "); if (index(apps, " " t[1] " ") && !seen[t[1]]++) print }' \
  | sort -t$'\t' -k2,2f \
  | while IFS=$'\t' read -r id title status concl at; do
    set -- $title
    r=$concl
    [ "$status" = completed ] || r=$status
    printf '%-16s %s  %-11s %-8s %s/%s\n' "$1" "${2:0:7}" "$r" "$(ago "$at")" "$web" "$id"
  done
state=$(gh api "repos/$B/actions/workflows/push.yml" -q .state 2> /dev/null | tr -d '\r')
last=$(gh run list --repo "$B" --workflow push.yml --limit 1 --json conclusion,status,createdAt -q '.[0] | [(.conclusion // .status), .createdAt] | @tsv' 2> /dev/null | tr -d '\r')
echo "poller: ${state:-unknown}, last ran ${last:+$(ago "${last#*$'\t'}") (${last%%$'\t'*})}"
[ "$state" = active ] || echo "  turn it back on: gh workflow enable push.yml --repo $B"
gh issue list --repo "$B" --state open --search 'in:title "push check:"' --json number,title -q '.[] | "#\(.number) \(.title)"' | tr -d '\r' | sed 's/^/open: /'
