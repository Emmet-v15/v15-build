#!/usr/bin/env bash
# The runner performs its initial steps in distinct calls, ensuring each
# step accesses only the specific secret it requires (a step reading all
# secrets would expose them):
#
#   source.sh names   checks REPO and REF, names the app's secrets
#   source.sh plan    with KEY: reads the app's ops/build.json at REF and
#                     outputs the platforms to run (PLATFORMS: only these)
#                     and their runners, for the build job's matrix
#                     (gate.sh plan makes it)
#   source.sh app     with KEY: clones the app (REPO at REF) into src/ and
#                     outputs, for PLATFORM, what the next steps need: the
#                     secrets of its "deps" (≤ 4) and "checkouts" (≤ 2), the
#                     names of its "secrets" (≤ 4), "mask" (≤ 2) and
#                     "keychain", its "dir", tools, cached Cargo workspaces
#                     and kept folder
#   source.sh mask    with M1, M2: masks those values in the log
#   source.sh deps    with D1..D4 (repos) and K1..K4 (their keys)
#   source.sh head    with KEY (push.yml): REPO's head of BRANCH (default
#                     main), appended to $RUNNER_TEMP/heads as "<repo> <sha>
#                     <branch>"; the key is gone when it returns
#
# Each key gets its own ssh host alias, ensuring the correct key maps to
# the correct repository, whose https URL points to that alias;
# consequently, cargo fetches git dependencies as specified and Cargo.lock
# remains unchanged. fetch.sh removes all of this.
set -euo pipefail
# jq on the Windows runner terminates lines with CR LF: its output passes
# through tr

id() { echo "$1" | tr 'a-z.-' 'A-Z__'; }
valid() { case "$1" in '' | *[!A-Za-z0-9._-]*) return 1 ;; esac; }
validref() { case "$1" in '' | -* | *[!A-Za-z0-9._/-]*) return 1 ;; esac; }
secret() { case "$1" in '' | *[!A-Z0-9_]*) return 1 ;; esac; }
out() { echo "$1" >> "$GITHUB_OUTPUT"; }
keys="$RUNNER_TEMP/keys"
# Network steps are attempted three times, with intervals of at most one
# minute.
retry() {
  local n
  for n in 1 2 3; do
    "$@" && return 0
    [ "$n" = 3 ] || { echo "retrying: $1 ($n)"; sleep $((n * 20)); }
  done
  return 1
}

add() {
  local repo="$1" key="$2"
  [ -n "$key" ] || { echo "no KEY_$(id "$repo") secret: scripts/add-repo.sh $repo"; exit 1; }
  mkdir -p "$keys" ~/.ssh
  # The GitHub host keys published at api.github.com/meta are stored here;
  # that API rate-limits a runner's address and is not needed to trust
  # github.com
  grep -q '^github.com ssh-ed25519 ' ~/.ssh/known_hosts 2> /dev/null || cat >> ~/.ssh/known_hosts <<'HOSTS'
github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl
github.com ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBEmKSENjQEezOmxkZMy7opKgwFB9nkt5YRrYMjNuG5N87uRgg6CLrbo5wAdT/y6v0mKV0U2w0WZ2YB/++Tpockg=
github.com ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCj7ndNxQowgcQnjshcLrqPEiiphnt+VTTvDP6mHBL9j1aNUkY4Ue1gvwnGLVlOhGeYrnZaMgRK6+PKCUXaDbC7qtbW8gIkhL7aGCsOr/C56SJMy/BCZfxd1nWzAOxSDPgVsmerOBYfNqltV9/hWCqBywINIR+5dIg6JTJ72pcEpEjcYgXkE2YEFXV1JHnsKgbLWNlhScqb2UmyRkQyytRLtL+38TGxkxCflmO+5Z8CSSNY7GidjMIZ7Q4zMjA2n1nGrlTDkzwDCsw+wqFPGQA179cnfGWOWRVruj16z6XyvxvjJwbz0wQZ75XK5tKSb7FNyeIEs4TT4jk+S4dhPeAUC5y+bDYirYgM4GC7uEnztnZyaVWQ7B381AK4Qdrwt51ZqExKbQpTUNn+EjqoTwvqNj4kqx5QUCI0ThS/YkOxJCXmPUWZbhjpCg56i+2aB6CmK2JGhn57K5mj0MNdBXA4/WnwH6XoPWJzK5Nyu2zB3nAZp+S5hpQs+p1vN1/wsjk=
HOSTS
  printf '%s\n' "$key" > "$keys/$repo"
  chmod 600 "$keys/$repo"
  cat >> ~/.ssh/config <<EOF
Host gh-$repo
  HostName github.com
  User git
  IdentityFile $keys/$repo
  IdentitiesOnly yes
EOF
  git config --global "url.git@gh-$repo:Emmet-v15/$repo.insteadOf" "https://github.com/Emmet-v15/$repo"
}

clone() {
  add "$REPO" "$KEY"
  # files as committed, as the owner's PC checks them out: the Windows
  # image's git turns LF into CRLF, so a test comparing a file's text (a
  # generated block) failed only here
  git config --global core.autocrlf false
  rm -rf src
  retry git clone -q --no-checkout ${1:+"$1"} "https://github.com/Emmet-v15/$REPO" src
  git -C src checkout -q "$REF"
}

# The `ops/build.json` file at the platform: a field within its section. An
# extra job ("jobs" → its name) reads as a section of its own: `.[$p]` is the
# job's (a job never has a platform's name)
platforms="windows linux linux-arm64 macos ios android"
cfg=src/ops/build.json
sec='(if (has($p) | not) and ((.jobs // {}) | has($p)) then .[$p] = .jobs[$p] else . end) | '
q() { jq -r --arg p "$PLATFORM" "$sec$1" "$cfg" | tr -d '\r'; }

case "${1:-}" in
  names)
    valid "$REPO" || { echo "repo: a repository name under Emmet-v15"; exit 1; }
    validref "$REF" || { echo "ref: a commit or branch"; exit 1; }
    { echo "key=KEY_$(id "$REPO")"; echo "artifact=ARTIFACT_$(id "$REPO")"; } >> "$GITHUB_OUTPUT"
    ;;

  plan)
    clone --filter=blob:none
    have=""
    if [ -f "$cfg" ]; then
      for p in $platforms; do
        [ "$(jq -r --arg p "$p" 'has($p)' "$cfg" | tr -d '\r')" = true ] && have="$have $p"
      done
    fi
    # An app without platform sections is a Windows app (the original form)
    [ -n "$have" ] || have=" windows"
    # extra jobs ("jobs" → name), each with its own "runner": they run only
    # when PLATFORMS names them, never in a run of all the app's platforms
    jobs=""
    [ -f "$cfg" ] && jobs=$(jq -r '(.jobs // {}) | keys[]' "$cfg" | tr -d '\r' | tr '\n' ' ')
    for j in $jobs; do
      valid "$j" || { echo "jobs: $j is not a name (A-Z, a-z, 0-9, ., _, -)"; exit 1; }
      case " $platforms " in *" $j "*) echo "jobs: $j is a platform's name"; exit 1 ;; esac
    done
    run=""
    for p in $(echo "${PLATFORMS:-}" | tr ',' ' '); do
      case " $have $jobs " in *" $p "*) run="$run $p" ;; *) echo "platforms: $p is not one of the app's:$have${jobs:+ (jobs: ${jobs% })}"; exit 1 ;; esac
    done
    [ -n "$run" ] || run="$have"
    matrix="["
    for p in $run; do
      case "$p" in
        windows) runner=windows-2025 ;;
        linux | android) runner=ubuntu-24.04 ;;
        linux-arm64) runner=ubuntu-24.04-arm ;;
        macos | ios) runner=macos-15 ;;
        *) runner="" ;;
      esac
      timeout=60
      # (scripts/gate.sh) checks: whether the platform has anything to
      # check; reuse: whether an earlier run's passing checks at this commit
      # stand for a release's, not so when a checkout is at a branch, which
      # may have moved since
      checks=true reuse=true
      if [ -f "$cfg" ]; then
        r=$(jq -r --arg p "$p" "$sec"'.[$p].runner // empty' "$cfg" | tr -d '\r')
        t=$(jq -r --arg p "$p" "$sec"'.[$p].timeout // empty' "$cfg" | tr -d '\r')
        [ -z "$r" ] || runner="$r"
        [ -z "$t" ] || timeout="$t"
        if [ "$(jq -r --arg p "$p" "$sec"'has($p)' "$cfg" | tr -d '\r')" = true ]; then
          [ "$(jq -r --arg p "$p" "$sec"'((.[$p].check // []) | length > 0) or ($p == "windows" and has("test"))' "$cfg" | tr -d '\r')" = true ] || checks=false
          [ "$(jq -r --arg p "$p" "$sec"'any((.[$p].checkouts // [])[]; (.ref // "main") | test("^[0-9a-f]{40}$") | not)' "$cfg" | tr -d '\r')" = false ] || reuse=false
        fi
      fi
      [ -n "$runner" ] || { echo "$p: a job names its \"runner\""; exit 1; }
      # pinned images only: "latest" moves under a build
      case "$runner" in windows-2025 | windows-2022 | ubuntu-24.04 | ubuntu-22.04 | ubuntu-24.04-arm | ubuntu-22.04-arm | macos-15 | macos-14) ;;
        *) echo "$p: runner $runner is not one of windows-2025, windows-2022, ubuntu-24.04, ubuntu-22.04, ubuntu-24.04-arm, ubuntu-22.04-arm, macos-15, macos-14"; exit 1 ;; esac
      case "$timeout" in '' | *[!0-9]*) echo "$p: timeout in minutes"; exit 1 ;; esac
      [ "$timeout" -ge 5 ] && [ "$timeout" -le 180 ] || { echo "$p: timeout 5 to 180 minutes"; exit 1; }
      matrix="$matrix{\"platform\":\"$p\",\"runner\":\"$runner\",\"timeout\":$timeout,\"checks\":$checks,\"reuse\":$reuse},"
    done
    matrix="${matrix%,}]"
    echo "$REPO at $(git -C src rev-parse --short HEAD):$run"
    out "matrix=$matrix"
    ;;

  app)
    clone
    echo "$REPO at $(git -C src rev-parse --short HEAD) ($PLATFORM)"
    n=0
    dir=.
    legacy=true
    if [ -f "$cfg" ]; then
      dir=$(q '.dir // "."')
      case "/$dir/" in *[!A-Za-z0-9._/-]* | */../* | //*) echo "dir: a folder inside the repository"; exit 1 ;; esac
      [ "$(q 'has($p)')" = true ] && legacy=false
      [ "$legacy" = false ] || [ "$PLATFORM" = windows ] || { echo "ops/build.json has no \"$PLATFORM\""; exit 1; }
      [ "$legacy" = false ] || [ -f "src/$dir/Cargo.toml" ] || { echo "dir: no Cargo.toml in $dir"; exit 1; }
      for dep in $(q '.deps[]? // empty'); do
        valid "$dep" || { echo "deps: a repository name under Emmet-v15: $dep"; exit 1; }
        [ "$dep" != "$REPO" ] || continue
        n=$((n + 1))
        [ "$n" -le 4 ] || { echo "deps: at most 4"; exit 1; }
        { echo "d$n=$dep"; echo "k$n=KEY_$(id "$dep")"; } >> "$GITHUB_OUTPUT"
      done
    fi
    out "dir=$dir"
    out "legacy=$legacy"
    # .node-version, when the app has one, is the Node of every job (over
    # "node" and "node:N"), as on the owner's PC
    nodev=""
    if [ -f src/.node-version ]; then
      nodev=$(tr -d ' \r\n' < src/.node-version)
      nodev=${nodev#v}
      case "$nodev" in '' | *[!0-9.]* | .* | *.) echo ".node-version: a version, like 24.11.0"; exit 1 ;; esac
      out "node=$nodev"
    fi
    app=$(id "$REPO")
    workspaces="src/$dir"

    if [ "$legacy" = true ]; then
      # the original form: top-level "tools"
      if [ -f "$cfg" ]; then
        for tool in $(jq -r '.tools[]? // empty' "$cfg" | tr -d '\r'); do
          case "$tool" in
            nasm) out "nasm=true" ;;
            bun) out "bun=1.4.2" ;;
            bun:[0-9]*) case "${tool#bun:}" in *[!0-9.]*) echo "tools: bun:<version>"; exit 1 ;; esac; out "bun=${tool#bun:}" ;;
            *) echo "tools: unknown $tool (nasm, bun[:version])"; exit 1 ;;
          esac
        done
      fi
    else
      for tool in $(q '.[$p].tools[]? // empty'); do
        case "$tool" in
          nasm) out "nasm=true" ;;
          node) [ -n "$nodev" ] || out "node=22" ;;
          node:[0-9]*) [ -n "$nodev" ] || out "node=${tool#node:}" ;;
          java) out "java=17" ;;
          java:[0-9]*) out "java=${tool#java:}" ;;
          android) out "android=true" ;;
          xcode:[0-9]*) out "xcode=${tool#xcode:}" ;;
          bun) out "bun=1.4.2" ;;
          bun:[0-9]*) out "bun=${tool#bun:}" ;;
          *) echo "tools: unknown $tool (nasm, node[:N], java[:N], android, xcode:N, bun[:version])"; exit 1 ;;
        esac
      done
      case "$(q '.[$p].tools // [] | join(" ")')" in *[!A-Za-z0-9.:\ ]*) echo "tools: names and versions"; exit 1 ;; esac
      list() {
        local v
        v=$(q "$1 // [] | join(\" \")")
        case "$v" in *[!A-Za-z0-9._+@\ -]*) echo "$2: names"; exit 1 ;; esac
        out "$2=$v"
      }
      list '.[$p].targets' targets
      list '.[$p].apt' apt
      list '.[$p].brew' brew

      # Other private repositories, beside `src/`, are specified as
      # `{"repo": "name"}` using its `KEY_<NAME>`, or as `{"secret":
      # "NAME"}`, where the repository and key are the app's secrets
      # `NAME_REPO_<APP>` and `NAME_KEY_<APP>` (a name that stays out of
      # the public log).
      i=0
      count=$(q '.[$p].checkouts // [] | length')
      [ "$count" -le 2 ] || { echo "checkouts: at most 2"; exit 1; }
      while [ "$i" -lt "$count" ]; do
        i=$((i + 1))
        path=$(q ".[\$p].checkouts[$((i - 1))].path // empty")
        ref=$(q ".[\$p].checkouts[$((i - 1))].ref // \"main\"")
        repo=$(q ".[\$p].checkouts[$((i - 1))].repo // empty")
        name=$(q ".[\$p].checkouts[$((i - 1))].secret // empty")
        valid "$path" || { echo "checkouts: path, a folder name beside the app"; exit 1; }
        case "$path" in src | builder | out) echo "checkouts: $path is the builder's"; exit 1 ;; esac
        validref "$ref" || { echo "checkouts: ref, a commit or branch"; exit 1; }
        out "c${i}_path=$path"
        out "c${i}_ref=$ref"
        if [ -n "$repo" ]; then
          valid "$repo" || { echo "checkouts: repo, a repository name under Emmet-v15"; exit 1; }
          out "c${i}_repo=Emmet-v15/$repo"
          out "c${i}_key=KEY_$(id "$repo")"
        else
          secret "$name" || { echo "checkouts: \"repo\" or \"secret\" (A-Z, 0-9, _)"; exit 1; }
          out "c${i}_repo_secret=${name}_REPO_$app"
          out "c${i}_key=${name}_KEY_$app"
        fi
      done

      # the app's own secrets, NAME_<APP>, each read by one step
      i=0
      for name in $(q '.[$p].secrets[]? // empty'); do
        secret "$name" || { echo "secrets: names (A-Z, 0-9, _)"; exit 1; }
        i=$((i + 1))
        [ "$i" -le 4 ] || { echo "secrets: at most 4"; exit 1; }
        { echo "n$i=$name"; echo "s$i=${name}_$app"; } >> "$GITHUB_OUTPUT"
      done
      i=0
      for name in $(q '.[$p].mask[]? // empty'); do
        secret "$name" || { echo "mask: secret names (A-Z, 0-9, _)"; exit 1; }
        i=$((i + 1))
        [ "$i" -le 2 ] || { echo "mask: at most 2"; exit 1; }
        out "m$i=${name}_$app"
      done
      cert=$(q '.[$p].keychain.cert // empty')
      if [ -n "$cert" ]; then
        pw=$(q '.[$p].keychain.password // empty')
        identity=$(q '.[$p].keychain.identity // empty')
        secret "$cert" && secret "$pw" || { echo "keychain: cert and password, secret names"; exit 1; }
        case "$identity" in *[!A-Za-z0-9\ ._\(\)-]*) echo "keychain: identity, a certificate's name"; exit 1 ;; esac
        out "kc_cert=${cert}_$app"
        out "kc_password=${pw}_$app"
        out "kc_identity=$identity"
      fi
      for c in $(q '.[$p].cache[]? | strings'); do
        case "/$c/" in *[!A-Za-z0-9._/-]* | */../* | //*) echo "cache: folders in the workspace"; exit 1 ;; esac
        workspaces="$workspaces
$c"
      done
      # {"path": "src/…", "key": ["src/…"]}: one folder, kept while the
      # files of its key are unchanged (their sha256 names it)
      n=$(q '[.[$p].cache[]? | objects] | length')
      [ "$n" -le 1 ] || { echo "cache: one {\"path\", \"key\"} folder"; exit 1; }
      if [ "$n" = 1 ]; then
        folder=$(q '[.[$p].cache[] | objects][0].path // empty')
        keyfiles=$(q '[.[$p].cache[] | objects][0].key // [] | if type == "string" then [.] else . end | .[]')
        for f in "$folder" $keyfiles; do
          case "/$f/" in *[!A-Za-z0-9._/-]* | */../* | //*) echo "cache: path and key, inside the workspace"; exit 1 ;; esac
        done
        [ -n "$keyfiles" ] || { echo "cache: $folder has no \"key\" files"; exit 1; }
        hash=$(for f in $keyfiles; do
          [ -f "$f" ] || { echo "cache: no key file $f" >&2; exit 1; }
          printf '%s\n' "$f"
          cat "$f"
        done | if command -v sha256sum > /dev/null; then sha256sum; else shasum -a 256; fi | cut -c1-16) || exit 1
        out "folder=$folder"
        out "folder_hash=$hash"
      fi
    fi
    { echo "workspaces<<V15_EOF"; echo "$workspaces"; echo "V15_EOF"; } >> "$GITHUB_OUTPUT"
    ;;

  mask)
    # as written, Capitalised and UPPER CASE
    for v in "${M1:-}" "${M2:-}"; do
      [ -n "$v" ] || continue
      for w in "$v" "$(echo "$v" | awk '{print toupper(substr($0,1,1)) substr($0,2)}')" "$(echo "$v" | tr a-z A-Z)"; do
        echo "::add-mask::$w"
      done
    done
    ;;

  deps)
    for i in 1 2 3 4; do
      d="D$i" k="K$i"
      [ -n "${!d:-}" ] || continue
      add "${!d}" "${!k:-}"
    done
    ;;
  head)
    # push.yml reads each app's head with that app's key alone, one step
    # per app; a missing key or an unreadable repository warns, and the
    # other apps are still read
    valid "$REPO" || { echo "repo: a repository name under Emmet-v15"; exit 1; }
    branch="${BRANCH:-main}"
    validref "$branch" || { echo "branch: a branch name"; exit 1; }
    sha=""
    if [ -n "${KEY:-}" ]; then
      add "$REPO" "$KEY"
      sha=$(retry git ls-remote "https://github.com/Emmet-v15/$REPO" "refs/heads/$branch" 2> /dev/null \
        | awk -v r="refs/heads/$branch" '$2 == r { print $1 }' | tr -d '\r') || true
      rm -rf "$keys" ~/.ssh/config
      git config --global --remove-section "url.git@gh-$REPO:Emmet-v15/$REPO" 2> /dev/null || true
    fi
    case "$sha" in *[!0-9a-f]* | '') sha="" ;; esac
    [ "${#sha}" = 40 ] || { echo "::warning::$REPO: no $branch read (KEY_$(id "$REPO"): scripts/add-repo.sh $REPO)"; exit 0; }
    echo "$REPO $sha $branch" >> "$RUNNER_TEMP/heads"
    echo "$REPO $branch at ${sha:0:7}"
    ;;
  *) echo "usage: source.sh names|plan|app|mask|deps|head"; exit 1 ;;
esac
