#!/usr/bin/env bash
# Each app release follows the same procedure (README.md, "A release"): run
# preflight, build on the builder (or locally with LOCAL=1), sign locally,
# release on GitHub, and install via empire's release-pull. This process is
# controlled by the "release" section in the app's ops/build.json.
#
#   bash ../v15-build/scripts/publish.sh <app repo>
#
# Built files stay on the builder: the exe is signed into the manifest from the
# sha256 and size the run printed (v15-sum lines), the GitHub release holds only
# the small files made here (manifests, SHA256SUMS, the signed APK), and the
# server's release-pull fetches the rest from the run itself (--from), decrypting
# them with the app's artifact key sent on stdin. Only an APK comes down, to be
# signed with the keystore here.
#   DRY=1      build and sign only (state/release/<build>/), nothing released
#   CHECK=1    the preflight alone, as a release has it (not DRY's allowances):
#              nothing built or released. For a script with steps of its own
#              before the release (star's deploy.sh)
#   LOCAL=1    build here instead of on the builder (a GitHub outage or a
#              billing block): the same commands, under the RAM rule; the
#              platforms this PC can't build wait for a later run. Its files
#              go up in the GitHub release, as before
#   BUILD=<id> resume that build: whatever already happened (built, signed,
#              released on GitHub, installed) is skipped. Its commit may be behind
#              main by then, as long as no newer build is out
#   PLATFORMS="windows android"  build only these this time (a release
#              needing another platform's files waits)
#   NOTES=...  the release notes the app shows
#   SYMBOLS=1  after the release, the server archives its symbols ("release" →
#              the platform → "symbols") in ~/v15-reports/symbols/<app>/<build>/
#              for crash reports (README.md, "Symbols"); on by default
#              turns reports on
# Exit status 0 means everything was released (or, in DRY mode, was ready).
# Status 3 indicates the app's own release proceeded (or was ready in DRY
# mode), but a subsequent release is pending; use BUILD=<id> to resume it. Any
# other status indicates failure.
#   REMOTE=... the server with release-pull (default empire)
#
# Requires gh signed in, node, openssl, v15-release (v15-kit), and ssh to REMOTE. It also needs the
# app's state/ directory (gitignored; a worktree uses its main checkout's state/), which contains
# update-signing.pem (the update key; "release" → "key" names another path) and build-artifacts.key
# (the builder's encryption key, scripts/artifact-key.sh). The entire script is read before
# execution ({ ... } to the end), so pulling v15-build during a release cannot alter the running
# instance.
{
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=dispatch.sh
source "$here/dispatch.sh"
cd "${1:?usage: publish.sh <app repo>}"
cd "$(git rev-parse --show-toplevel)"
top=$PWD
# the app's builder: "builder" in its ops/build.json (README.md, "Builders")
V15_BUILDER=$(v15_builder)
DRY="${DRY:-0}"
CHECK="${CHECK:-0}"
[ "$CHECK" != 1 ] || DRY=0
LOCAL="${LOCAL:-0}"
REMOTE="${REMOTE:-empire}"
NOTES="${NOTES:-}"
# Symbols archived on the server for crash reports (on since the owner turned
# reports on, 2026-12-06; SYMBOLS=0 skips them for one release).
SYMBOLS="${SYMBOLS:-1}"
CFG=ops/build.json
PLATFORMS_ALL="windows linux linux-arm64 macos ios android"

say() { echo "publish: $*"; }
die() { echo "publish: $*" >&2; exit 1; }
# a JavaScript expression over ops/build.json (c): a string, or one line per
# array item
j() {
  node -e '
    const c = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    const r = new Function("c", "return (" + process.argv[2] + ")")(c);
    if (r === undefined || r === null) process.exit(0);
    console.log(Array.isArray(r) ? r.join("\n") : typeof r === "object" ? JSON.stringify(r) : String(r));
  ' "$1" "$2" | tr -d '\r'
}
cfg() { j "$CFG" "$1"; }
# the main checkout (state/, keystores: gitignored, so not in a worktree)
main_root=$(git worktree list --porcelain | sed -n '1s/^worktree //p')
local_file() { if [ -e "$top/$1" ]; then echo "$top/$1"; else echo "$main_root/$1"; fi; }

[ -f "$CFG" ] || die "no $CFG"
command -v node > /dev/null || die "no node"
[ -n "$(cfg 'c.release && c.release.app')" ] || die "$CFG has no \"release\" section (README.md, \"A release\")"
APP=$(cfg 'c.release.app')
PUBKEY=$(cfg 'c.release.pubkey')
SITE=$(cfg 'c.release.site || "https://v15.studio/" + c.release.app')
MANIFEST=$(cfg 'c.release.manifest || "manifest.json"')
BASE=$(cfg 'c.release.base || ""')
[ -n "$BASE" ] || BASE="$SITE/manifest.json"
PACKAGE=$(cfg 'c.release.package || c.package || ""')
DIR=$(cfg 'c.dir || "."')
REPO=$(git remote get-url origin | sed -E 's#\.git$##; s#.*[/:]##')
ONLY=$(echo "${PLATFORMS:-}" | tr ',' ' ')
PLATFORMS=""
for p in $PLATFORMS_ALL; do
  [ -n "$(cfg "c.release['$p'] && 'y'")" ] || continue
  [ -z "$ONLY" ] || case " $ONLY " in *" $p "*) ;; *) continue ;; esac
  PLATFORMS="$PLATFORMS $p"
done
PULLS=$(cfg "c.release.pull || []")
if [ -z "$PULLS" ]; then
  # the first of ops/<app>.json, <dir>/ops/<app>.json, ops/release-pull/<app>.json
  for f in "ops/$APP.json" "$DIR/ops/$APP.json" "ops/release-pull/$APP.json"; do [ -f "$f" ] && { PULLS=$f; break; }; done
  [ -n "$PULLS" ] || PULLS="ops/$APP.json"
fi
files_of() { cfg "(c.release['$1'] && c.release['$1'].files || [])"; }
EXE=$(files_of windows | head -1)
EXE_URL=$(cfg 'c.release.windows && c.release.windows.url || ""')
[ -n "$EXE" ] && [ -z "$EXE_URL" ] && EXE_URL="$SITE/$EXE"
APK=$(cfg 'c.release.android && c.release.android.sign ? c.release.android.files[0] : ""')
# The Linux binaries installed by the kit's updater, each hosted at its
# respective URL: linux (listed as linux-x86_64 in the manifest) and
# linux-arm64 (listed as linux-aarch64).
LINUXES="linux linux-arm64"
bin_of() { files_of "$1" | head -1; }
bin_url() {
  local u
  u=$(cfg "c.release['$1'] && c.release['$1'].url || ''")
  echo "${u:-$SITE/$(bin_of "$1")}"
}
# sha256 and size of a file the builder made, from its v15-sum lines (none yet, as
# in a LOCAL=1 build, is no match: not a failure that set -e ends on)
sum_of() { { cat "$WORK"/sums-* 2>/dev/null || true; } | awk -v n="$1" '$3 == n { print $1, $2; exit }'; }
run_of() { cat "$WORK/run-$1" 2>/dev/null || true; }

# ── symbols (SYMBOLS=1): the server archives each platform's symbols in
# ~/v15-reports/symbols/<app>/<build>/. From a builder run it fetches the
# <platform>-symbols artifact itself (the gh token and the artifact key on
# stdin, then the run's v15-sym lines, each file checked against them); from
# LOCAL=1 they go up over ssh. A file already there with other content is
# kept. A failure only warns: the release is live by then.
SYM_REMOTE='set -eu
mode=$1 app=$2 build=$3 id=$4 builder=$5
umask 077
tmp=$(mktemp -d)
trap "rm -rf \"$tmp\"" EXIT
mkdir "$tmp/x"
if [ "$mode" = run ]; then
  IFS= read -r token
  IFS= read -r key
  cat > "$tmp/sums"
  printf "Authorization: Bearer %s\n" "$token" > "$tmp/h"
  curl -fsSL --max-time 900 -H @"$tmp/h" -H "Accept: application/vnd.github+json" -o "$tmp/a.zip" \
    "https://api.github.com/repos/$builder/actions/artifacts/$id/zip"
  rm -f "$tmp/h"
  python3 -c "import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])" "$tmp/a.zip" "$tmp/x"
  for f in "$tmp"/x/*.enc; do
    [ -e "$f" ] || continue
    K=$key openssl enc -d -aes-256-cbc -md sha256 -pbkdf2 -iter 100000 -in "$f" -out "${f%.enc}" -pass env:K
    rm "$f"
  done
  while read -r sum size name; do
    [ -n "$name" ] || continue
    [ "$(sha256sum "$tmp/x/$name" | cut -d" " -f1)" = "$sum" ] || { echo "$name: not the file the run built"; exit 1; }
  done < "$tmp/sums"
else
  tar xf - -C "$tmp/x"
fi
dest=$HOME/v15-reports/symbols/$app/$build
for d in "$HOME/v15-reports" "$HOME/v15-reports/symbols" "$HOME/v15-reports/symbols/$app" "$dest"; do
  [ -d "$d" ] || mkdir -m 700 "$d"
done
n=0
for f in "$tmp"/x/*; do
  [ -f "$f" ] || continue
  name=${f##*/}
  case "$name" in *[!A-Za-z0-9._-]*) echo "skipped $name: not a plain name"; continue ;; esac
  if [ -e "$dest/$name" ]; then
    cmp -s "$f" "$dest/$name" || { echo "$dest/$name is there with other content: kept"; continue; }
  else
    cp "$f" "$dest/$name"
  fi
  n=$((n + 1))
done
echo "symbols: $n file(s) in $dest"'
case "$SYM_REMOTE" in *\'*) die "SYM_REMOTE holds a single quote (it goes to ssh inside them)" ;; esac
archive_symbols() {
  [ "$SYMBOLS" = 1 ] && [ "$DRY" != 1 ] || return 0
  local p r id job sums dir
  for p in $PLATFORMS; do
    [ -n "$(cfg "(c.release['$p'] && c.release['$p'].symbols || []).join(' ')")" ] || continue
    [ -f "$WORK/symbols-done-$p" ] && continue
    r=$(run_of "$p")
    [ -n "$r" ] || continue
    if [ "$r" = local ]; then
      dir="$WORK/local-$p/symbols"
      [ -d "$dir" ] || dir="$top/state/release/$BUILD/local-$p/symbols"
      [ -n "$(ls -A "$dir" 2>/dev/null)" ] || { say "warning: $p: no symbols were built here"; continue; }
      tar cf - -C "$dir" . | ssh "$REMOTE" "bash -c '$SYM_REMOTE' v15-symbols tar $APP $BUILD - -" \
        && touch "$WORK/symbols-done-$p" || say "warning: $p: the symbols didn't reach $REMOTE (BUILD=$BUILD SYMBOLS=1 retries)"
      continue
    fi
    id=$(_v15_gh api "repos/$V15_BUILDER/actions/runs/$r/artifacts" \
      -q ".artifacts[] | select(.name == \"$p-symbols\" and (.expired | not)) | .id" 2>/dev/null | tr -d '\r' | head -1 || true)
    case "$id" in '' | *[!0-9]*) say "warning: $p: run $r has no $p-symbols artifact (expired after a day, or the build made none)"; continue ;; esac
    job=$(_v15_gh run view "$r" --repo "$V15_BUILDER" --json jobs -q ".jobs[] | select((.name | sub(\"^.* / \"; \"\")) == \"$p\") | .databaseId" 2>/dev/null | tr -d '\r' | tail -1 || true)
    sums=$(_v15_gh run view "$r" --repo "$V15_BUILDER" --job "$job" --log 2>/dev/null | grep -oE 'v15-sym [0-9a-f]{64} [0-9]+ [A-Za-z0-9._-]+$' | sed 's/^v15-sym //' || true)
    [ -n "$sums" ] || { say "warning: $p: no v15-sym lines in run $r's log"; continue; }
    say "$p: symbols → $REMOTE:~/v15-reports/symbols/$APP/$BUILD/ (fetched there from run $r)"
    { gh auth token; tr -d '\r\n' < "$ART"; echo; echo "$sums"; } \
      | ssh "$REMOTE" "bash -c '$SYM_REMOTE' v15-symbols run $APP $BUILD $id $V15_BUILDER" \
      && touch "$WORK/symbols-done-$p" || say "warning: $p: the symbols didn't reach $REMOTE (BUILD=$BUILD SYMBOLS=1 retries)"
  done
}

# ── preflight: verifies all items before the build begins ─────────────────
problems=()
warn=()
problem() { problems+=("$1"); }
command -v gh > /dev/null && gh auth status > /dev/null 2>&1 || problem "gh is not signed in: gh auth login"
command -v v15-release > /dev/null || problem "no v15-release: cargo install --git https://github.com/Emmet-v15/v15-kit v15-release"
# Signing from the builder's hashes needs a v15-release with add --sha256; an
# older one signs the downloaded exe, as before.
SIGN_HASH=0
if command -v v15-release > /dev/null && v15-release add --help 2>/dev/null | grep -q -- --br-size; then SIGN_HASH=1
elif command -v v15-release > /dev/null; then
  warn+=("v15-release can't sign from the builder's hashes, so the exe comes down: cargo install --path ../v15-kit/crates/v15-release --force")
fi
command -v openssl > /dev/null || problem "no openssl (Git Bash has one)"
[ -n "$PLATFORMS" ] || problem "\"release\" names no platform (windows, linux, linux-arm64, macos, ios, android)"
case "$PUBKEY" in *[!0-9a-f]* | "") problem "release.pubkey: the 64 hex digits the app compiles in" ;; esac
[ ${#PUBKEY} = 64 ] || problem "release.pubkey: 64 hex digits"
[ -n "$PACKAGE" ] || problem "release.package (or \"package\"): the Cargo package whose version is the release's"

# (what the kit and Tauri compile in when set: a test's update source and key, its app id. A
# `LOCAL=1` build would ship them, and any installation from it would never receive updates again)
for v in V15_TEST_MANIFEST_URL V15_TEST_PUBKEY V15_BUILD_ID TAURI_CONFIG; do
  [ -z "${!v:-}" ] || problem "$v is set, and would ship in the build: unset it"
done

STATE="$top/state"
[ -f "$STATE/build-artifacts.key" ] || STATE="$main_root/state"
git fetch -q origin main || problem "git fetch origin main failed"
SHA=$(git rev-parse HEAD)
BRANCH=$(git rev-parse --abbrev-ref HEAD)
PUSH=0
if [ "$SHA" != "$(git rev-parse origin/main)" ]; then
  if [ "$BRANCH" = main ] && git merge-base --is-ancestor origin/main HEAD; then PUSH=1
  elif [ "$DRY" = 1 ] && [ -n "$(git branch -r --contains HEAD 2>/dev/null)" ]; then
    # (a dry run may try a pushed branch; a release is main's)
    warn+=("HEAD (${SHA::7}, $BRANCH) is not main: a dry run only")
  elif [ -n "${BUILD:-}" ] && [ "$(cat "$STATE/release/$BUILD/sha" 2>/dev/null)" = "$SHA" ] && git merge-base --is-ancestor HEAD origin/main; then
    # A build of this commit, started when it was the latest on main: main advancing further doesn't
    # stop it, a newer release does (this one would replace it)
    prefix=$(j "$(echo "$PULLS" | head -1)" 'c.tag.replace(/^\^/, "").replace(/-\[0-9\]\+\$$/, "")')
    newest=$(git ls-remote --tags origin "$prefix-[0-9]*" | sed -nE "s#.*refs/tags/$prefix-([0-9]+)\$#\1#p" | sort -n | tail -1) \
      || problem "the releases on GitHub can't be listed"
    [ "${newest:-0}" -le "$BUILD" ] || problem "$prefix-$newest is out, newer than this build ($BUILD): a new build, from main"
  else problem "HEAD (${SHA::7}, $BRANCH) is not main as GitHub has it: release from main (git switch main; git pull)"; fi
fi
[ -z "$(git status --porcelain --untracked-files=no)" ] || problem "uncommitted changes would not be in it: commit or stash them"

KEYFILE=$(cfg 'c.release.key || "state/update-signing.pem"')
KEY=$(local_file "$KEYFILE")
ART="$STATE/build-artifacts.key"
[ -f "$KEY" ] || problem "no $KEYFILE (the app's update key; never regenerate it)"
[ -f "$ART" ] || problem "no state/build-artifacts.key: bash ../v15-build/scripts/artifact-key.sh $REPO state/build-artifacts.key"
if [ -f "$KEY" ] && command -v v15-release > /dev/null; then
  have=$(v15-release pubkey --key "$KEY" 2>/dev/null | tr -d '\r')
  [ "$have" = "$PUBKEY" ] || problem "$KEYFILE is the key $have, not release.pubkey $PUBKEY"
fi
git grep -q "$PUBKEY" HEAD -- '*.rs' || problem "release.pubkey is not compiled into the app (no .rs file at HEAD holds it)"
# the v15-kit it builds with (kit.sh): under the floor fails, behind the
# latest warns
kit=$(bash "$here/kit.sh" . 2>&1) && kit_ok=1 || kit_ok=0
while IFS= read -r l; do
  case "$l" in
    "kit: warning: "*) warn+=("${l#kit: warning: }") ;;
    "kit: ok"* | "") ;;
    *) problem "${l#kit: }" ;;
  esac
done <<< "$kit"
[ "$kit_ok" = 1 ] || [ ${#problems[@]} -gt 0 ] || problem "kit.sh failed"

if [ "$LOCAL" != 1 ] && gh auth status > /dev/null 2>&1; then
  secrets=$(gh secret list --repo "$V15_BUILDER" --json name -q '.[].name' 2>/dev/null | tr -d '\r')
  up=$(echo "$REPO" | tr 'a-z.-' 'A-Z__')
  # the app's, its deps' and its checkouts' keys, and the secrets named by its
  # sections
  for s in "KEY_$up" "ARTIFACT_$up" $(cfg "[].concat(
      (c.deps || []).filter(d => d.toLowerCase() !== '$REPO'.toLowerCase()).map(d => 'KEY_' + d.toUpperCase().replace(/[.-]/g, '_')),
      ...['windows', 'linux', 'linux-arm64', 'macos', 'ios', 'android'].map(p => !c[p] ? [] : [].concat(
        (c[p].secrets || []).map(s => s + '_$up'), (c[p].mask || []).map(s => s + '_$up'),
        c[p].keychain ? [c[p].keychain.cert + '_$up', c[p].keychain.password + '_$up'] : [],
        ...(c[p].checkouts || []).map(x => x.secret ? [x.secret + '_KEY_$up', x.secret + '_REPO_$up'] : ['KEY_' + x.repo.toUpperCase().replace(/[.-]/g, '_')]))))"); do
    grep -qx "$s" <<< "$secrets" || problem "the builder has no secret $s (README.md, \"An app\")"
  done
fi

if [ -n "$APK" ]; then
  ks=$(local_file "$(cfg 'c.release.android.sign.keystore')")
  kspw=$(local_file "$(cfg 'c.release.android.sign.password')")
  ksalias=$(cfg 'c.release.android.sign.alias')
  [ -s "$ks" ] && [ -s "$kspw" ] || problem "no Android keystore $(cfg 'c.release.android.sign.keystore') and its password file (never regenerate them)"
  bt=$(ls -d "${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$LOCALAPPDATA/Android/Sdk}}"/build-tools/* 2>/dev/null | sort -V | tail -1)
  zipalign=$bt/zipalign; [ -e "$zipalign.exe" ] && zipalign="$zipalign.exe"
  apksigner=$bt/apksigner; [ -e "$apksigner.bat" ] && apksigner="$apksigner.bat"
  [ -n "$bt" ] && [ -e "$apksigner" ] && [ -e "$zipalign" ] || problem "no Android build-tools (apksigner, zipalign): the Android SDK"
fi

pull_name() { basename "$1" .json; }
# Can the server's release-pull take files from the builder? Until it can,
# they come down here and go up in the release, as before.
FROM_BUILDER=0
if [ "$LOCAL" != 1 ]; then
  if ssh -o ConnectTimeout=15 "$REMOTE" "grep -q '^FEATURES = .*builder-artifacts' /usr/local/bin/release-pull" 2>/dev/null; then
    FROM_BUILDER=1
  else
    warn+=("$REMOTE's release-pull can't fetch from the builder yet, so the files come down here and go up to GitHub: bash ../v15-kit/ops/release-pull/install.sh $REMOTE $(echo "$PULLS" | head -1)")
  fi
fi
for pull in $PULLS; do
  [ -f "$pull" ] || { problem "no $pull (the release-pull config)"; continue; }
  name=$(pull_name "$pull")
  live=$(ssh -o ConnectTimeout=15 "$REMOTE" "cat /etc/release-pull/$name.json" 2>/dev/null) || live=""
  if [ -z "$live" ]; then
    msg="$REMOTE has no release-pull for $name: bash ../v15-kit/ops/release-pull/install.sh $REMOTE $pull"
    if [ "$DRY" = 1 ]; then warn+=("$msg"); else problem "$msg"; fi
  elif [ "$(printf '%s' "$live" | node -e 'console.log(JSON.stringify(JSON.parse(require("fs").readFileSync(0,"utf8"))))')" != "$(node -e 'console.log(JSON.stringify(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"))))' "$pull")" ]; then
    warn+=("$REMOTE's /etc/release-pull/$name.json differs from $pull (empire's is what installs; reinstall it with v15-kit's ops/release-pull/install.sh)")
  fi
  # the server fetches the run's files from the config's "builder" (default
  # v15-build): it must be the app's
  if [ "$FROM_BUILDER" = 1 ]; then
    pb=$(j "$pull" 'c.builder || "Emmet-v15/v15-build"')
    [ "$pb" = "$V15_BUILDER" ] || problem "$pull: \"builder\" is $pb, the app's is $V15_BUILDER (ops/build.json): set \"builder\": \"$V15_BUILDER\" in it"
    if [ -n "$live" ]; then
      lb=$(printf '%s' "$live" | node -e 'const c=JSON.parse(require("fs").readFileSync(0,"utf8"));console.log(c.builder||"Emmet-v15/v15-build")' | tr -d '\r')
      if [ "$lb" != "$V15_BUILDER" ]; then
        msg="$REMOTE's /etc/release-pull/$name.json fetches from $lb, the app builds on $V15_BUILDER: bash ../v15-kit/ops/release-pull/install.sh $REMOTE $pull"
        if [ "$DRY" = 1 ]; then warn+=("$msg"); else problem "$msg"; fi
      fi
    fi
  fi
done

if [ "$LOCAL" = 1 ]; then
  for p in $PLATFORMS; do
    case "$p" in windows) ;; android) [ -n "${NDK_HOME:-}" ] || warn+=("LOCAL=1: no NDK_HOME, android waits for the builder") ;;
      *) warn+=("LOCAL=1: $p can't be built on this PC; it waits for a run on the builder (BUILD=<id> without LOCAL)") ;; esac
  done
fi

for w in "${warn[@]}"; do echo "publish: warning: $w"; done
if [ ${#problems[@]} -gt 0 ]; then
  for p in "${problems[@]}"; do echo "publish: $p" >&2; done
  die "preflight failed: nothing built"
fi
[ "$CHECK" != 1 ] || { say "preflight passed"; exit 0; }

VERSION=$(cargo metadata --no-deps --format-version 1 --manifest-path "$DIR/Cargo.toml" 2>/dev/null \
  | node -e 'const m=JSON.parse(require("fs").readFileSync(0,"utf8"));const p=m.packages.find(p=>p.name===process.argv[1]);if(!p)process.exit(1);console.log(p.version)' "$PACKAGE" | tr -d '\r') \
  || die "no Cargo package $PACKAGE in $DIR"
BUILD="${BUILD:-$(date +%s)}"
case "$BUILD" in *[!0-9]*) die "BUILD: a build id (unix time)" ;; esac
WORK="$STATE/release/$BUILD"
FILES="$WORK/files"
mkdir -p "$FILES"
if [ -f "$WORK/sha" ] && [ "$(cat "$WORK/sha")" != "$SHA" ]; then
  die "build $BUILD was made from $(cut -c1-7 "$WORK/sha"), not ${SHA::7}: a new build (no BUILD) or check out that commit"
fi
echo "$SHA" > "$WORK/sha"
# a resumed build's runs are on the builder it started on (a build from before
# builders were per app has no record: v15-build)
if [ -f "$WORK/builder" ] || ls "$WORK"/run-* > /dev/null 2>&1; then
  was=$(cat "$WORK/builder" 2>/dev/null || echo Emmet-v15/v15-build)
  [ "$was" = "$V15_BUILDER" ] || die "build $BUILD ran on $was, not $V15_BUILDER: finish it there (V15_BUILDER=$was BUILD=$BUILD) or start a new build (no BUILD)"
fi
echo "$V15_BUILDER" > "$WORK/builder"
[ "$PUSH" = 0 ] || git push -q origin main || die "git push failed"
echo "== $APP $VERSION, build $BUILD, from ${SHA::7}$([ "$DRY" = 1 ] && echo ", dry run")$([ "$LOCAL" = 1 ] && echo ", built here") =="
# (a resumed build that is live already needs nothing, not even its builder files,
# which expire after a day)
live=1
for pull in $PULLS; do [ -f "$WORK/live-$(pull_name "$pull")" ] || live=0; done
[ "$DRY" = 1 ] || [ "$live" = 0 ] || { say "build $BUILD is live already"; archive_symbols; exit 0; }

# ── build ──────────────────────────────────────────────────────────────────
have_files() { local f; for f in $(files_of "$1"); do [ -f "$FILES/$f" ] || return 1; done; }
need=""
for p in $PLATFORMS; do have_files "$p" || need="$need $p"; done
if [ "$LOCAL" = 1 ]; then
  for p in $need; do
    case "$p" in windows) ;; android) [ -n "${NDK_HOME:-}" ] || continue ;; *) continue ;; esac
    say "$p: building here"
    bash "$here/local.sh" "$top" "$SHA" "$BUILD" "$p" "$FILES" || die "$p: the local build failed"
    echo local > "$WORK/run-$p"
  done
else
  todo=""
  for p in $need; do
    r=$(run_of "$p")
    if [ -n "$r" ] && [ "$r" != local ] && v15_build_has "$r" "$p"; then say "$p: built already (run $r)"; else todo="$todo $p"; fi
  done
  if [ -n "$todo" ]; then
    say "building$todo on the builder (the checks beside it in the same run, unless passed already at this commit)"
    ok=1
    v15_build "$REPO" "$SHA" "$BUILD" "$(echo $todo | tr ' ' ',')" || ok=0
    [ -n "${V15_RUN:-}" ] || die "the builder's run didn't start: LOCAL=1 builds here"
    for p in $todo; do v15_build_has "$V15_RUN" "$p" && echo "$V15_RUN" > "$WORK/run-$p"; done
    [ "$ok" = 1 ] || say "the run failed for some platforms: what built goes on; resume with BUILD=$BUILD"
    # new files: what was signed or made from the old ones is made again
    rm -f "$WORK/extra.done"
    case " $todo " in *" windows "* | *" linux "* | *" linux-arm64 "*) rm -f "$FILES/$MANIFEST" "$WORK"/linux*.signed ;; esac
  fi
  for p in $need; do
    r=$(run_of "$p")
    [ -n "$r" ] || continue
    # Each file stays on the builder (its hashes from the run's log) unless it
    # is signed here (the APK) or the server can't fetch it from there.
    stay=0
    { [ "$FROM_BUILDER" = 1 ] || [ "$DRY" = 1 ]; } && stay=1
    [ "$p" = android ] && [ -n "$APK" ] && stay=0
    [ "$p" = windows ] && [ -n "$EXE" ] && [ "$SIGN_HASH" = 0 ] && stay=0
    case " $LINUXES " in *" $p "*) [ "$SIGN_HASH" = 1 ] || stay=0 ;; esac
    if [ "$stay" = 1 ]; then
      v15_build_sums "$r" "$p" > "$WORK/sums-$p" && [ -s "$WORK/sums-$p" ] || { rm -f "$WORK/sums-$p"; die "$p: no v15-sum lines in run $r's log"; }
      # (a run from before the builder packed the exe's .br: downloaded, as before)
      if [ "$p" = windows ] && [ -n "$EXE" ] && [ -z "$(sum_of "$EXE.br")" ]; then rm -f "$WORK/sums-$p"; stay=0; fi
    fi
    if [ "$stay" = 1 ]; then
      say "$p: on run $r, not downloaded: $(awk '{printf "%s %s bytes, ", $3, $2}' "$WORK/sums-$p")"
    else
      v15_build_fetch "$r" "$FILES" "$ART" "$p" || die "$p: the files didn't come back from run $r"
    fi
  done
fi
t_built=$SECONDS

# ── sign ───────────────────────────────────────────────────────────────────
# The signed APK is written beside the unsigned one and replaces it only once complete, so if this
# is interrupted at any moment, signing starts over. $APK.signed stores the hash of what was signed
# here: a valid signature alone proves nothing, as the build could have signed it with a debug key.
if [ -n "$APK" ] && [ -f "$FILES/$APK" ]; then
  apk_hash() { sha256sum < "$FILES/$APK" | cut -d' ' -f1; }
  if [ "$(cat "$WORK/$APK.signed" 2>/dev/null)" != "$(apk_hash)" ]; then
    say "android: signing $APK with $(basename "$ks") (alias $ksalias)"
    "$zipalign" -f -p 4 "$FILES/$APK" "$WORK/$APK.aligned" > /dev/null || die "android: zipalign failed"
    # (pass the password via the environment: apksigner only reads the file up to the
    # newline)
    V15_KS_PASS=$(tr -d '\r\n' < "$kspw") "$apksigner" sign --ks "$ks" --ks-key-alias "$ksalias" \
      --ks-pass env:V15_KS_PASS --key-pass env:V15_KS_PASS \
      --out "$WORK/$APK.new" "$WORK/$APK.aligned" || die "android: signing failed"
    sha256sum < "$WORK/$APK.new" | cut -d' ' -f1 > "$WORK/$APK.signed"
    mv -f "$WORK/$APK.new" "$FILES/$APK"
    rm -f "$WORK/$APK.aligned" "$WORK/$APK.new.idsig"
  fi
  cert=$("$apksigner" verify --print-certs "$FILES/$APK" 2>/dev/null | grep -m1 "SHA-256 digest" | sed 's/.*: //' | tr -d '\r' || true)
  [ -n "$cert" ] || { rm -f "$WORK/$APK.signed"; die "android: $APK doesn't verify"; }
  say "android: $APK signed, certificate SHA-256 $cert"
fi

# The exe is signed from the file when it is here, otherwise from the hashes
# the builder printed for it and its .br (the same signed message: app,
# platform, build, size, sha256).
exe_sum=""
if [ -n "$EXE" ] && [ ! -f "$FILES/$EXE" ]; then
  exe_sum=$(sum_of "$EXE")
  br_sum=$(sum_of "$EXE.br")
  [ -z "$exe_sum" ] || [ -n "$br_sum" ] || die "windows: run $(run_of windows) printed no $EXE.br line"
fi
if [ -n "$EXE" ] && [ ! -f "$FILES/$MANIFEST" ] && { [ -f "$FILES/$EXE" ] || [ -n "$exe_sum" ]; }; then
  say "windows: signing $EXE into $MANIFEST (on $BASE)$([ -n "$exe_sum" ] && echo ", from the builder's hashes")"
  if [ -n "$exe_sum" ]; then
    what=(--sha256 "${exe_sum% *}" --size "${exe_sum#* }" --br-size "${br_sum#* }")
  elif [ -f "$FILES/$EXE.br" ]; then
    what=(--file "$EXE" --br-file "$EXE.br")  # the builder's, checked to unpack to the exe
  else
    what=(--file "$EXE" --br)
  fi
  (
    cd "$FILES"
    v15-release add --app "$APP" --platform windows-x86_64 --build "$BUILD" --version "$VERSION" \
      "${what[@]}" --url "$EXE_URL" --notes "$NOTES" \
      --base "$BASE" --out "$MANIFEST.tmp" --key "$KEY" --expect-pubkey "$PUBKEY"
  ) || die "windows: signing failed"
  mv "$FILES/$MANIFEST.tmp" "$FILES/$MANIFEST"
fi
if [ -n "$EXE" ] && [ -f "$FILES/$MANIFEST" ]; then
  # what an install of the live build would update to: this one
  # (no live manifest yet: a first release)
  prev=$({ curl -fsS --max-time 30 "$BASE" 2>/dev/null || true; } | node -e 'try{const m=JSON.parse(require("fs").readFileSync(0,"utf8"));console.log(m.latest||0)}catch{console.log(0)}' | tr -d '\r')
  [ -n "$prev" ] && [ "$prev" != "$BUILD" ] && [ "$prev" -lt "$BUILD" ] || prev=$((BUILD - 1))
  check=()
  [ -f "$FILES/$EXE" ] && check=(--file "$FILES/$EXE")
  v15-release verify --manifest "$FILES/$MANIFEST" --app "$APP" --platform windows-x86_64 \
    --pubkey "$PUBKEY" --current "$prev" "${check[@]}" > "$WORK/verify.log" 2>&1 \
    || { cat "$WORK/verify.log"; die "windows: the signed manifest doesn't verify"; }
  grep -q "^build $BUILD " "$WORK/verify.log" || { cat "$WORK/verify.log"; die "windows: an install of build $prev would not update to $BUILD"; }
  if [ -n "$exe_sum" ]; then
    # the build the manifest signs is the run's exe
    grep -q "^build $BUILD .* ${exe_sum#* } bytes sha256 ${exe_sum% *}\$" "$WORK/verify.log" \
      || { cat "$WORK/verify.log"; die "windows: $MANIFEST doesn't sign run $(run_of windows)'s $EXE ($exe_sum): sign it again (rm $FILES/$MANIFEST)"; }
  fi
  say "windows: $MANIFEST verified (an install of build $prev updates to $BUILD)"
fi

# Each Linux binary, signed the same way (no brotli copy), is added to the
# manifest the exe went into, or else to the live one.
sign_linux() {
  local p=$1 target=$2 bin bin_sum="" base=$BASE prev what check=() log="$WORK/verify-$1.log" url
  bin=$(bin_of "$p")
  [ -n "$bin" ] && [ ! -f "$WORK/$p.signed" ] || return 0
  # here, not in the subshell below: that one is in $FILES, where $CFG (relative) isn't
  url=$(bin_url "$p")
  case "$url" in */ | "") die "$p: no file name in its URL ($url)" ;; esac
  [ -f "$FILES/$bin" ] || bin_sum=$(sum_of "$bin")
  [ -f "$FILES/$bin" ] || [ -n "$bin_sum" ] || return 0
  [ -z "$EXE" ] || [ -f "$FILES/$MANIFEST" ] || return 0
  [ -f "$FILES/$MANIFEST" ] && base=$MANIFEST
  say "$p: signing $bin into $MANIFEST (on $base)$([ -n "$bin_sum" ] && echo ", from the builder's hashes")"
  if [ -n "$bin_sum" ]; then what=(--sha256 "${bin_sum% *}" --size "${bin_sum#* }"); else what=(--file "$bin"); fi
  (
    cd "$FILES"
    v15-release add --app "$APP" --platform "$target" --build "$BUILD" --version "$VERSION" \
      "${what[@]}" --url "$url" --notes "$NOTES" \
      --base "$base" --out "$MANIFEST.tmp" --key "$KEY" --expect-pubkey "$PUBKEY"
  ) || die "$p: signing failed"
  mv "$FILES/$MANIFEST.tmp" "$FILES/$MANIFEST"
  # (If a manifest fails, it is removed; the next run signs them all
  # again)
  bad() { cat "$log"; rm -f "$FILES/$MANIFEST" "$WORK"/linux*.signed; die "$p: $1"; }
  prev=$({ curl -fsS --max-time 30 "$BASE" 2>/dev/null || true; } | node -e 'try{const m=JSON.parse(require("fs").readFileSync(0,"utf8"));console.log(m.latest||0)}catch{console.log(0)}' | tr -d '\r')
  [ -n "$prev" ] && [ "$prev" != "$BUILD" ] && [ "$prev" -lt "$BUILD" ] || prev=$((BUILD - 1))
  [ -f "$FILES/$bin" ] && check=(--file "$FILES/$bin")
  v15-release verify --manifest "$FILES/$MANIFEST" --app "$APP" --platform "$target" \
    --pubkey "$PUBKEY" --current "$prev" "${check[@]}" > "$log" 2>&1 \
    || bad "the signed manifest doesn't verify"
  grep -q "^build $BUILD " "$log" || bad "an install of build $prev would not update to $BUILD"
  if [ -n "$bin_sum" ]; then
    grep -q "^build $BUILD .* ${bin_sum#* } bytes sha256 ${bin_sum% *}\$" "$log" \
      || bad "$MANIFEST doesn't sign run $(run_of "$p")'s $bin ($bin_sum)"
  fi
  touch "$WORK/$p.signed"
  say "$p: $MANIFEST verified (an install of build $prev updates to $BUILD)"
}
sign_linux linux linux-x86_64
sign_linux linux-arm64 linux-aarch64

# the app's own extra files (older manifests, archives), once
if [ ! -f "$WORK/extra.done" ] && [ -n "$(cfg 'c.release.extra && "y"')" ]; then
  while IFS= read -r cmd; do
    [ -n "$cmd" ] || continue
    V15_OUT="$FILES" V15_BUILD_ID="$BUILD" V15_VERSION="$VERSION" V15_SHA="$SHA" V15_APP="$APP" V15_KEY="$KEY" REMOTE="$REMOTE" \
      bash -c "$cmd" || die "extra: $cmd failed"
  done <<< "$(cfg 'c.release.extra')"
  touch "$WORK/extra.done"
fi

# ── each release: its files (the release-pull config's assets) and SHA256SUMS
ready=""
waiting=""
for pull in $PULLS; do
  name=$(pull_name "$pull")
  assets=$(j "$pull" '[...new Set(c.files.map(f => f.asset))]')
  missing=""
  remote=""
  from=""
  for a in $assets; do
    if [ -f "$FILES/$a" ]; then continue; fi
    if [ -n "$(sum_of "$a")" ]; then
      remote="$remote $a"
      # the run and platform it is on
      p=""
      for f in "$WORK"/sums-*; do awk -v n="$a" '$3 == n { f = 1 } END { exit !f }' "$f" && { p=${f##*sums-}; break; }; done
      case "$from" in *" --from $(run_of "$p")/$p"*) ;; *) from="$from --from $(run_of "$p")/$p" ;; esac
      continue
    fi
    missing="$missing $a"
  done
  if [ -n "$missing" ]; then
    [ "$pull" != "$(echo "$PULLS" | head -1)" ] || die "$name, the app's own release, is not ready: missing$missing"
    waiting="$waiting $name"
    say "$name: not ready, missing$missing"
    continue
  fi
  rel="$WORK/$name"
  rm -rf "$rel" && mkdir -p "$rel"
  local_assets=""
  for a in $assets; do [ -f "$FILES/$a" ] && { cp "$FILES/$a" "$rel/$a"; local_assets="$local_assets $a"; }; done
  # SHA256SUMS: the files made here, hashed here; the builder's, from its log
  # shellcheck disable=SC2086
  (cd "$rel" && v15-release sums --out SHA256SUMS $local_assets > /dev/null)
  for a in $remote; do s=$(sum_of "$a"); echo "${s% *}  $a" >> "$rel/SHA256SUMS"; done
  echo "$from" > "$WORK/$name.from"
  if [ -z "$remote" ]; then
    say "$name: ready"
  else
    say "$name: ready (made here:${local_assets:- none}; on the builder:$remote)"
  fi
  sed 's/^/    /' "$rel/SHA256SUMS"
  ready="$ready $pull"
done

if [ "$DRY" = 1 ]; then
  say "dry run: build $BUILD built and signed in $WORK, nothing released ($((SECONDS - t_built)) s here after the build)"
  [ -z "$waiting" ] || { say "waiting:$waiting (BUILD=$BUILD resumes it)"; exit 3; }
  exit 0
fi

# ── release and install ────────────────────────────────────────────────────
for pull in $ready; do
  name=$(pull_name "$pull")
  repo=$(j "$pull" 'c.repo')
  prefix=$(j "$pull" 'c.tag.replace(/^\^/, "").replace(/-\[0-9\]\+\$$/, "")')
  tag="$prefix-$BUILD"
  rel="$WORK/$name"
  replaced=0
  if gh release view "$tag" --repo "$repo" > /dev/null 2>&1 \
    && old=$(gh release download "$tag" --repo "$repo" -p SHA256SUMS -O - 2>/dev/null | tr -d '\r') \
    && [ -n "$old" ] && [ "$old" != "$(tr -d '\r' < "$rel/SHA256SUMS")" ]; then
    # (signed from a build that has since been made again)
    say "$tag: on GitHub with other files; replacing it"
    gh release delete "$tag" --repo "$repo" --cleanup-tag -y > /dev/null || die "$tag: deleting the stale release failed"
    replaced=1
  fi
  if gh release view "$tag" --repo "$repo" > /dev/null 2>&1; then
    up=$(gh release view "$tag" --repo "$repo" --json assets -q '.assets[].name' | tr -d '\r')
    for f in "$rel"/*; do
      grep -qx "$(basename "$f")" <<< "$up" && continue
      gh release upload "$tag" "$f" --repo "$repo" || die "$tag: uploading $(basename "$f") failed: resume with BUILD=$BUILD"
    done
    say "$tag: on GitHub"
  else
    say "$tag: releasing on GitHub ($(du -ch "$rel"/* | tail -1 | cut -f1) to upload)"
    gh release create "$tag" "$rel"/* --repo "$repo" --target "$SHA" --title "$prefix $BUILD" \
      --notes "Built from main at $SHA. $NOTES" || die "$tag: the release failed: resume with BUILD=$BUILD"
  fi
  # the newest 5 are kept
  gh release list --repo "$repo" --limit 100 --json tagName -q '.[].tagName' | tr -d '\r' | grep -E "^$prefix-[0-9]+$" \
    | sort -t- -k"$(($(echo "$prefix" | tr -cd - | wc -c) + 2))" -rn | tail -n +6 \
    | while read -r old; do gh release delete "$old" --repo "$repo" --cleanup-tag -y > /dev/null && say "pruned $old"; done

  from=$(cat "$WORK/$name.from" 2>/dev/null || true)
  # Installed already: the server's log says so, and what it installed is this
  # SHA256SUMS. A build resumed to add a platform signs the manifest again and
  # replaces the release, so the same tag has other files to install (live-<name>
  # holds the SHA256SUMS it was installed with; an empty one, from before, is
  # stale; none, from another PC or a pruned folder, goes by the log alone).
  installed=0
  ssh "$REMOTE" "grep -qF '$name: $tag installed' /var/log/release-pull.log" && installed=1
  if [ "$installed" = 1 ] && [ "$replaced" = 0 ] \
    && { [ ! -f "$WORK/live-$name" ] || cmp -s "$WORK/live-$name" "$rel/SHA256SUMS"; }; then
    say "$tag: installed already"
  else
    [ "$installed" = 0 ] || say "$tag: installed before with other files (signed again since); installing it again"
    if [ -n "$from" ]; then
      say "$tag → $REMOTE (release-pull $name, the builder's files from$(echo "$from" | sed 's/ --from / /g'))"
      # release-pull fetches the release and the run's files, decrypts them with
      # the artifact key (on stdin, after the token; never stored there), checks
      # them against SHA256SUMS and the signed manifest, places each file
      # (manifests last) and fetches every served file back to verify its hash.
      { gh auth token; tr -d '\r\n' < "$ART"; echo; } | ssh "$REMOTE" "release-pull $name '$tag'$from" \
        || die "$tag: release-pull failed: resume with BUILD=$BUILD"
    else
      say "$tag → $REMOTE (release-pull $name)"
      gh auth token | ssh "$REMOTE" "release-pull $name '$tag'" || die "$tag: release-pull failed: resume with BUILD=$BUILD"
    fi
  fi
  cp "$rel/SHA256SUMS" "$WORK/live-$name"
done

archive_symbols
# older builds' folders are removed (the newest 3 stay)
ls -d "$STATE/release"/*/ 2>/dev/null | sort -r | tail -n +4 | xargs -r rm -rf
[ -z "$waiting" ] || { say "released, but not:$waiting (BUILD=$BUILD resumes it)"; exit 3; }
say "live: $APP build $BUILD ($((SECONDS - t_built)) s here after the build)"
exit 0
}
