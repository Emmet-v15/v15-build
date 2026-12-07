#!/usr/bin/env bash
# Each app's last push check (push.yml), one line each: the app, the commit,
# the result, how long ago, the run. Then each builder's poller (GitHub turns
# a scheduled workflow off after 60 days without a commit to its repository)
# and its open "push check" issues. The builders are this one and every app's
# own (README.md, "Builders": "builder" in an ops/build.json beside this
# repository), whose push.yml names its app. Needs gh signed in; reads only.
#   bash ~/projects/v15-build/scripts/status.sh
B="${V15_BUILDER:-Emmet-v15/v15-build}"
here=$(cd "$(dirname "$0")" && pwd)
now=$(date +%s)
ago() {
  local s=$((now - $(date -d "$1" +%s)))
  if [ "$s" -lt 3600 ]; then echo "$((s / 60))m ago"; elif [ "$s" -lt 172800 ]; then echo "$((s / 3600))h ago"; else echo "$((s / 86400))d ago"; fi
}

# <builder> <the apps its push.yml reads>
report() {
  local b="$1" apps="$2" web="https://github.com/$1/actions/runs" state last
  gh run list --repo "$b" --workflow build.yml --limit 500 --json databaseId,displayTitle,status,conclusion,createdAt \
    -q '.[] | select(.displayTitle | endswith(" push")) | [.databaseId, .displayTitle, .status, (.conclusion // "-"), .createdAt] | @tsv' \
    | tr -d '\r' | awk -F'\t' -v apps=" $apps " '{ split($2, t, " "); if (index(apps, " " t[1] " ") && !seen[t[1]]++) print }' \
    | sort -t$'\t' -k2,2f \
    | while IFS=$'\t' read -r id title status concl at; do
      set -- $title
      r=$concl
      [ "$status" = completed ] || r=$status
      printf '%-16s %s  %-11s %-8s %s/%s\n' "$1" "${2:0:7}" "$r" "$(ago "$at")" "$web" "$id"
    done
  state=$(gh api "repos/$b/actions/workflows/push.yml" -q .state 2> /dev/null | tr -d '\r')
  last=$(gh run list --repo "$b" --workflow push.yml --limit 1 --json conclusion,status,createdAt -q '.[0] | [(.conclusion // .status), .createdAt] | @tsv' 2> /dev/null | tr -d '\r')
  echo "poller ${b#*/}: ${state:-unknown}, last ran ${last:+$(ago "${last#*$'\t'}") (${last%%$'\t'*})}"
  [ "$state" = active ] || echo "  turn it back on: gh workflow enable push.yml --repo $b"
  gh issue list --repo "$b" --state open --search 'in:title "push check:"' --json number,title -q '.[] | "#\(.number) \(.title)"' | tr -d '\r' | sed "s|^|open ${b#*/}: |"
}

# this builder: the apps push.yml reads
report "$B" "$(sed -nE 's/^ +REPO: ([A-Za-z0-9._-]+)$/\1/p' "$here/../.github/workflows/push.yml" | tr '\n' ' ')"
# the apps' own builders: the app their push.yml passes ("app: <repo>")
for b in $(cat "$here"/../../*/ops/build.json 2> /dev/null | tr -d '\r\n' \
  | grep -oE '"builder"[[:space:]]*:[[:space:]]*"[A-Za-z0-9._-]+/[A-Za-z0-9._-]+"' | sed -E 's/.*"([^"]+)"$/\1/' | sort -u); do
  [ "$b" != "$B" ] || continue
  apps=$(gh api "repos/$b/contents/.github/workflows/push.yml" -H "Accept: application/vnd.github.raw" 2> /dev/null \
    | tr -d '\r' | sed -nE 's/^ +app: ([A-Za-z0-9._-]+)$/\1/p' | tr '\n' ' ')
  report "$b" "$apps"
done
