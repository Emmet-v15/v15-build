#!/usr/bin/env bash
# While the keys are available, it pulls down all build dependencies, then
# removes the keys before any application code — build scripts, tests, or npm
# install scripts — runs. That covers every entry in the Cargo.lock under
# ops/build.json's "dir", plus the repository's other Cargo.lock files
# (sibling crates that each have their own lock) where a key is needed: the
# commits they pin of the "deps" repositories.
set -euo pipefail
cd src

# DIR: the Cargo workspace's folder (ops/build.json "dir", from source.sh)
if [ -f "${DIR:-.}/Cargo.lock" ]; then
  # Tried three times: a network fault isn't the app's
  ok=0
  for n in 1 2 3; do
    (cd "${DIR:-.}" && cargo fetch --locked) > ../fetch.log 2>&1 && { ok=1; break; }
    grep -qE "lock file|--locked" ../fetch.log && break
    [ "$n" = 3 ] || sleep $((n * 20))
  done
  [ "$ok" = 1 ] || { grep -E "error|failed|denied" ../fetch.log | head -20; exit 1; }
fi

# The remaining locks are not fetched in their entirety: one might belong to a
# crate that no job builds (a spike, a vendored crate), be stale, or be large,
# and whatever is public in them won't need a key later. A git dependency on a
# "deps" repository does. A scratch crate carrying that dependency pulls the
# commit into cargo's own store, where the lock's crate picks it up. One that
# cannot be fetched just produces a warning.
top=$(dirname "$PWD")
main="${DIR:-.}/Cargo.lock"
main=${main#./}
# "<commit> <address> <package> <lock>" for each dependency on the owner's
# repositories, starting with the main lock's (already fetched above)
pins() {
  { echo "$main"; git ls-files -- '*Cargo.lock' | tr -d '\r'; } | while read -r l; do
    [ -f "$l" ] || continue
    tr -d '\r' < "$l" | awk -v lock="$l" '
      /^name = / { n = $3; gsub(/"/, "", n) }
      /^source = "git\+https:\/\/github\.com\/Emmet-v15\// {
        s = $3; gsub(/"/, "", s); sub(/^git\+/, "", s)
        c = s; sub(/^.*#/, "", c); sub(/[?#].*$/, "", s)
        print c, s, n, lock
      }'
  done
}
pins | awk '!seen[$1 " " $2]++' | while read -r commit url package lock; do
  [ "$lock" != "$main" ] || continue
  repo=${url##*/}
  repo=${repo%.git}
  # no key for it (not listed in "deps"): nothing produced here can
  # depend on it
  git config --global --get "url.git@gh-$repo:Emmet-v15/$repo.insteadOf" > /dev/null || continue
  scratch="$top/fetch-$repo-$commit"
  mkdir -p "$scratch/src"
  : > "$scratch/src/lib.rs"
  cat > "$scratch/Cargo.toml" <<EOF
[package]
name = "fetch"
version = "0.0.0"
edition = "2021"
[workspace]
[dependencies]
$package = { git = "$url", rev = "$commit" }
EOF
  ok=0
  for n in 1 2 3; do
    # from the lock's directory: the cargo belonging to its toolchain is the one
    # that searches for it
    (cd "$(dirname "$lock")" && cargo generate-lockfile --manifest-path "$scratch/Cargo.toml") > ../fetch.log 2>&1 < /dev/null && { ok=1; break; }
    grep -q "not our ref" ../fetch.log && break # that commit doesn't exist
    [ "$n" = 3 ] || sleep $((n * 20))
  done
  rm -rf "$scratch"
  if [ "$ok" = 1 ]; then
    echo "$lock: $repo at ${commit:0:7}"
  else
    echo "::warning::$lock: $repo at ${commit:0:7} wasn't fetched; a job that builds it fails"
    grep -E "error|failed|denied" ../fetch.log | head -5 || true
  fi
done

rm -rf "$RUNNER_TEMP/keys" ~/.ssh/config
# (awk and sed written as macOS's accept them too)
git config --global --get-regexp '^url\.' | awk '{print $1}' | sed -E 's/\.[iI]nstead[oO]f$//' | sort -u | while read -r s; do
  git config --global --remove-section "$s"
done

if [ -f package-lock.json ]; then
  npm ci --no-audit --no-fund > ../npm.log 2>&1 || { grep -iE "err" ../npm.log | head -20; exit 1; }
fi
# none of the keys remain
[ ! -e "$RUNNER_TEMP/keys" ] && ! git config --global --get-regexp '^url\.' > /dev/null || { echo "the keys were not removed"; exit 1; }
