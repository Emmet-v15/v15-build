#!/usr/bin/env bash
# build.yml's prune job, with REPO, MATRIX (the run's jobs) and GH_TOKEN
# (actions: write); runs no app code. All apps share this repository's
# 10 GB of Actions cache, and an entry nothing restores any more only
# pushes other apps' out. For each platform the run built or checked it
# keeps the newest of each kind and deletes the rest:
#   v0-rust-<repo>-<platform>-release-…   the build's Cargo cache
#   v0-rust-<repo>-<platform>-check-…     the checks' (Windows)
#   keep-<repo>-<platform>-…              ops/build.json "cache" folder
# and every v0-rust-<repo>-<platform>-build-… (the single cache before
# builds and checks had their own). A failure here only warns.
set -uo pipefail
B="$GITHUB_REPOSITORY"
for p in $(jq -r '[.[].platform] | unique | .[]' <<< "$MATRIX"); do
  for prefix in "v0-rust-$REPO-$p-release-" "v0-rust-$REPO-$p-check-" "keep-$REPO-$p-" "v0-rust-$REPO-$p-build-"; do
    keep=1
    [ "$prefix" != "v0-rust-$REPO-$p-build-" ] || keep=0
    list=$(gh cache list --repo "$B" --key "$prefix" --sort created_at --order desc --limit 100 \
      --json id,key,sizeInBytes -q '.[] | [.id, .key, (.sizeInBytes / 1048576 | floor)] | @tsv') \
      || { echo "::warning::$prefix: the caches weren't listed"; continue; }
    n=0
    while IFS=$'\t' read -r id key mb; do
      [ -n "$id" ] || continue
      case "$key" in "$prefix"*) ;; *) continue ;; esac
      n=$((n + 1))
      if [ "$n" -le "$keep" ]; then
        echo "kept $key ($mb MB)"
        continue
      fi
      if gh cache delete "$id" --repo "$B" > /dev/null; then echo "pruned $key ($mb MB)"; else echo "::warning::$key: not deleted"; fi
    done <<< "$list"
  done
done
exit 0
