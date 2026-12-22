# v15-build

This is the sole path for checking, building, and releasing the owner's
private apps. GitHub's free runners (Windows, Linux, macOS, iOS, Android)
handle checks and builds for apps that pay for their own Actions minutes.
Any task requiring keys held by the owner—such as update signing, the
Android keystore, releasing, and installing—is performed on the owner's
machine using a single shared script, `scripts/publish.sh`.

Runs do not trigger on push or pull requests; the owner starts each run
(`workflow_dispatch`, from `scripts/dispatch.sh`), and the push poller
checks each new commit on an app's main ([Push checks](#push-checks)). A run fetches the app and
its private repositories using each repository's read-only deploy key, then
deletes the keys before running the app's code. Each other secret an app
names is read only by the step that needs it; no step sees every secret
(GitHub would then hold every run for approval). Because logs are public,
steps output only error lines. Release files are encrypted with the app's
key, kept for one day, and their sha256 and size are printed in the log
(`v15-sum` lines), so a build is signed and compared without downloading it.
A Windows exe also gets its brotli copy, `<exe>.br`, made on the runner. Runner
images and actions are pinned (images by name, actions by commit). Some apps
run this workflow from a builder repository of their own, for its own cache
([Builders](#builders)).

On this PC, `.\v15-build.ps1 <command>` in PowerShell runs the scripts through
Git Bash (alone it lists them; `-WhatIf` prints what one would run):

| command | |
|---|---|
| `test [app] [file\|name\|--changed]` | an app's tests ([Tests](#tests)) |
| `bench [app] [name\|show]` | an app's benchmarks ([Benchmarks](#benchmarks)) |
| `status` | each app's last push check ([Push checks](#push-checks)) |
| `kit <app>…` | the v15-kit an app builds with ([The kit's version](#the-kits-version)) |
| `check <app>` | the app's checks on the builder, at its pushed main |
| `publish <app>` | a release ([A release](#a-release)); needs the owner's word |

## An app

`ops/build.json` in the app's repository. A Windows-only Rust app
requires only the top-level keys (the original form, all optional):

```json
{
  "deps": ["v15-kit"],
  "dir": ".",
  "tools": ["nasm"],
  "package": "myapp-app",
  "exe": "myapp.exe",
  "features": ["tauri/custom-protocol"],
  "before_release": ["npm --prefix ui ci && npm --prefix ui run build"],
  "checks": ["fmt", "clippy"],
  "test": ["cargo test --workspace --locked", "node --test web/test/"],
  "commands": ["node scripts/lint.js"],
  "release": { "app": "myapp", "pubkey": "…", "windows": { "files": ["myapp.exe"], "link": "myapp.exe" } }
}
```

| key | |
|---|---|
| `deps` | private repositories it pulls down, as cargo git dependencies on `https://github.com/<owner>/<repo>` (≤ 4), pinned to the commits that any `Cargo.lock` in the repository specifies ([Several locks](#several-locks)) |
| `dir` | the path to the Cargo workspace folder, relative to the root; default `.` |
| `tools` | tools the build needs beyond Rust and Node: `nasm`, `bun` (`bun:<version>`; default 1.4.2) |
| `package`, `exe` | what a release builds (with `V15_BUILD_ID` set to the build id) |
| `features` | cargo features for the release build (`tauri/custom-protocol` embeds a Tauri app's UI, as `tauri build` does) |
| `before_release` | commands executed in the repository's root prior to the release build, e.g. building the UI it embeds |
| `test` | the app's tests: [Tests](#tests). Every app has it |
| `checks` | any of `fmt`, `clippy` (warnings are errors), `test` (`cargo test --workspace --locked`, only when there's no `test` key); default is all three |
| `commands` | additional checks, run in the repository's root after the Rust ones and the tests |
| `release` | how it gets released: [A release](#a-release) |

### Platforms

Apps that ship on more platforms than Windows assign a section to each
platform (`windows`, `linux`, `linux-arm64`, `macos`, `ios`, `android`). Each section runs
as a separate job on its own runner, using the app's own commands. If any
section exists, the top-level `tools`, `package`, `exe`, `features`,
`before_release`, `checks` and `commands` do not apply; `deps`, `dir` and
`test` still do (`test` runs in the `windows` job, after its `check`). star's (`Emmet-v15/star3`) is the full example:

```json
"ios": {
  "tools": ["node"],
  "brew": ["xcodegen"],
  "targets": ["aarch64-apple-ios", "wasm32-unknown-unknown"],
  "timeout": 90,
  "checkouts": [{"secret": "PLUGIN", "path": "plugin", "ref": "main"}],
  "secrets": ["PLUGIN_ID"],
  "mask": ["PLUGIN_ID"],
  "cache": ["plugin"],
  "check": ["cargo check --manifest-path src-tauri/Cargo.toml --locked --target aarch64-apple-ios"],
  "build": ["bash scripts/build-release.sh ios"]
}
```

| key | |
|---|---|
| `runner` | the image, one of `windows-2025`, `windows-2022`, `ubuntu-24.04`, `ubuntu-22.04`, `ubuntu-24.04-arm`, `ubuntu-22.04-arm`, `macos-15`, `macos-14`; default `windows-2025` (windows), `ubuntu-24.04` (linux, android), `ubuntu-24.04-arm` (linux-arm64, a Raspberry Pi), `macos-15` (macos, ios). Linux packages built on the oldest image run on the most systems |
| `timeout` | Minutes before the job stops; default is 60 |
| `tools` | `node` (the app's `.node-version`, else 22; `node:20`), `java` (Temurin 17; `java:21`), `android` (the runner's SDK and NDK as `ANDROID_HOME` and `NDK_HOME`, and the NDK's compilers for cargo's Android targets), `xcode:16.4` (that Xcode selected), `nasm`, `bun` (1.4.2; `bun:1.4.3`) |
| `targets` | Rust targets added to every toolchain the job's cargo can run with: the app's (`rust-toolchain.toml`, otherwise stable), each other pin in the checkouts, and the runner's default (stable), which builds a checkout that pins nothing or `stable`, such as one an app's build moves back to a commit from before its pin |

Every app pins its Rust in a `rust-toolchain.toml` at its root (the kit's:
an exact stable version, `profile = "minimal"`, `rustfmt` and `clippy`), so
rustup gives this PC and the builder the same compiler. Every run installs
the pin (the original form too) and fails when the runner's `rustc` isn't
it; an app without a pin warns. An app whose build runs Node pins it the
same way in `.node-version` (`24.11.0`): every job of the app installs that
Node, and `test.sh` warns here when this PC's differs.
| `apt`, `brew` | packages installed first (Linux, macOS) |
| `checkouts` | up to 2 more private repositories, checked out beside the app (`src/`) at `path`, at `ref` (default `main`) with their history: `{"repo": "name"}` with its `KEY_<NAME>`, or `{"secret": "NAME"}`, whose repository and key are the app's secrets `NAME_REPO_<APP>` and `NAME_KEY_<APP>` (a name that stays out of the public log) |
| `secrets` | up to 4 of the app's own secrets, `NAME_<APP>`, in the environment of its `check` and `build` commands as `NAME` |
| `mask` | up to 2 of the app's secrets whose value (as written, Capitalised and UPPER CASE) is hidden in the log from the start |
| `keychain` | macOS: `{"cert": "MAC_CERT", "password": "MAC_CERT_PASSWORD", "identity": "…"}`, the app's secrets `MAC_CERT_<APP>` (a base64 .p12) and its password, are imported into the runner's keychain and trusted for code signing; the build signs with `APPLE_SIGNING_IDENTITY` |
| `cache` | other Cargo workspaces whose `target` is cached too (`"plugin"`, a checkout; `"src/agent"`, a second workspace in the app), and at most one folder the app's commands make and skip when it's already there, such as a library built from source: `{"path": "src/native/third_party/ffmpeg-slim", "key": ["src/native/win/ffmpeg.sh"]}`, kept while its `key` files (in `src/`) are unchanged. Paths are from the runner's workspace, where the app is `src/` |
| `check` | commands execute in the repository's root on every run |
| `build` | On a release run, the commands execute at the repository's root with `V15_BUILD_ID` and `V15_OUT`; they place the platform's release files (`release` → the platform → `files`) into `$V15_OUT`. |

### Extra jobs

`"jobs"` holds builds other than the app's platforms, such as a library it
loads, each under a name of its own (not a platform's) with the same keys
as a platform section, plus its `runner` (required) and its `outputs`, the
files its `build` puts in `$V15_OUT` (there's no `release` entry for a
job). A job runs only when it is named, never in a run of all the app's
platforms, so `ci.sh` and `publish.sh` never see one:

```json
"jobs": {
  "lib-macos": {
    "runner": "macos-14",
    "targets": ["aarch64-apple-darwin", "x86_64-apple-darwin"],
    "build": ["bash scripts/build-lib.sh macos"],
    "outputs": ["lib.dylib"]
  }
}
```

```bash
source ../v15-build/scripts/dispatch.sh
v15_build myapp "$sha" "$(date +%s)" lib-macos && v15_build_fetch "$V15_RUN" out key lib-macos
```

A check run's jobs run the checks. A release builds each platform (job
`<platform>`) and checks it at the same time on a runner of its own (job
`<platform> check`), and the build's files leave the runner only once that
check passed (its `gate` step), so a release never ships unchecked code and
doesn't wait for its checks before building. When an earlier run of the same
builder commit passed a platform's checks at the same app commit (an app's
`ci.sh`, a push check, an earlier release), the release doesn't check that
platform again; a section with a `checkouts` entry at a branch always checks
again, since the branch may have moved.

Builds and checks keep separate Cargo caches (the release profile; the dev
and test profiles), one per app, platform and runner image, saved only by
runs of main's commits and releases so branches never overwrite main's.
Checks are cached on Windows only (the job with the tests, the longest);
elsewhere a check is a `cargo check`, shorter than the build beside it. The
key leaves out the app's own version, so a release restores the previous
one's cache whole and saves nothing unless a dependency changed. The apps on
a builder share its 10 GB of cache (an app with its own builder has that
one's to itself, [Builders](#builders)): after a run that saved, its `prune`
job keeps only the newest of each (build, checks, folder) for that app and
platform, and GitHub drops the least recently used beyond that. Checks and tests build with
`CARGO_INCREMENTAL=0` and `CARGO_PROFILE_DEV_DEBUG=line-tables-only`
(smaller and faster; backtraces keep files and lines); release profiles are
the app's own. Push checks (cache `none`) neither restore nor save any of it.

### Setting one up

In Git Bash while `gh` is signed in:

```bash
bash scripts/add-repo.sh myapp                 # the app, and each of its deps once
bash scripts/add-repo.sh other-repo myapp NAME # a {"secret": "NAME"} checkout
bash scripts/artifact-key.sh myapp ../myapp/state/build-artifacts.key
bash scripts/app-secret.sh myapp MAC_CERT ../myapp/state/mac-signing.p12 --base64
bash scripts/app-secret.sh myapp MAC_CERT_PASSWORD ../myapp/state/mac-signing.pw
```

For an app with its own builder, the same with `V15_BUILDER=Emmet-v15/<its
builder>` set ([Builders](#builders)).

Checks, run from the app's `scripts/ci.sh`:

```bash
source ../v15-build/scripts/dispatch.sh
v15_build myapp "$(git rev-parse HEAD)" || exit 1
```

`v15_build <repo> <sha> [build] [platforms]` waits for the run to complete
(up to `V15_DEADLINE` minutes, default 120, then cancels it) and reruns its
failed jobs once only if the failure was due to infrastructure issues (a
lost runner, a timeout, or a network fault during setup), not if a check or
the build failed. `V15_BUILDER_REF=<branch>` executes the builder's
workflow from a branch (for an app with its own builder, that repository's
branch).

## Builders

Each GitHub repository has its own 10 GB of Actions cache; what runs at once
(20 jobs, 5 of them macOS, on the free plan) is the account's, shared by every
builder. The two apps whose caches crowded the others out have a builder
repository of their own, public like this one:

| app | builder |
|---|---|
| star3 | `Emmet-v15/v15-build-star` |
| sin | `Emmet-v15/v15-build-sin` |

The build logic stays here. Each builder holds two thin workflows that call
this repository's (`workflow_call`, at `@main`, so a push to main here changes
their next runs too):

- `build.yml`: dispatched as this one is (the same inputs and run name),
  it calls ours with the app's secrets passed one by one by name (never all
  of them); ours declares those names (`workflow_call` → `secrets`), and
  each step still reads only the one it needs. Its runs, caches, artifacts
  and `prune` are that repository's. Every job checks out this repository at
  the commit the run called (the run's `referenced_workflows`, the plan job's
  `builder` step), not the builder's own files. Its jobs are named
  `build / windows` and so on: the scripts compare names without the prefix.
- `push.yml`: calls ours every 10 minutes with its app and that app's key
  (`app`, secret `KEY`), so the app's push checks and their `push check:`
  issues are in that repository; this one's `push.yml` leaves the app out.

An app names its builder in `ops/build.json`, `"builder":
"Emmet-v15/v15-build-star"` (default `Emmet-v15/v15-build`). `dispatch.sh`
(`v15_build`, run in the app's checkout: its `ci.sh`, `.\v15-build.ps1
check`; at the commit it builds, so a branch from before the move stays on
the old builder), `publish.sh` and `status.sh` read it. The app's release-pull configs
name it too (`"builder"`), since the server fetches the run's files from
there; `publish.sh`'s preflight stops when a config, or empire's copy, names
another (reinstall it with v15-kit's `ops/release-pull/install.sh`). A
release resumed with `BUILD=<id>` stays on the builder it started on.

Another one, in Git Bash while `gh` is signed in:

```bash
gh repo create Emmet-v15/v15-build-<name> --public
# its build.yml and push.yml as v15-build-star's, with the app's name and
# secrets; here, the app's secret names in build.yml's workflow_call secrets
export V15_BUILDER=Emmet-v15/v15-build-<name>
bash scripts/add-repo.sh myapp       # a deploy key of the builder's own
bash scripts/add-repo.sh v15-kit     # (titled with its name: v15-build's stays)
bash scripts/artifact-key.sh myapp ../myapp/state/build-artifacts.key
gh api -X PUT repos/$V15_BUILDER/actions/permissions/workflow -f default_workflow_permissions=read -F can_approve_pull_request_reviews=false
gh api -X PUT repos/$V15_BUILDER/actions/permissions/fork-pr-contributor-approval -f approval_policy=all_external_contributors
```

then `"builder"` in the app's `ops/build.json` and its release-pull configs,
and the app's old caches here deleted (`gh cache delete <id> --repo
Emmet-v15/v15-build`, the keys `v0-rust-<repo>-…` and `keep-<repo>-…`).
GitHub turns a builder's scheduled `push.yml` off after 60 days without a
commit to it: `status.sh` shows each poller and how to turn it back on.

## Push checks

`.github/workflows/push.yml` runs every 10 minutes (GitHub may start it
later). It reads each app's main head with that app's own deploy key, one
step per app, and `scripts/push.sh` starts this workflow's check of each
head not yet checked: run `<app> <sha> push`, checks and tests only (no
build id: nothing is built for release, signed, kept or published), with
no build cache, so it passes only as a clean runner builds it. When it
finishes:

- **fails**: an issue in the builder (here, or the app's own), `push check: <app>`, mentions the owner (so
  GitHub notifies them) with the commit, the failed jobs and steps, and the
  error lines; a later failure adds to it. A failure outside the app's own
  steps (a lost runner, a network fault in setup) runs once more first.
- **passes**: that app's open issue is closed.

```bash
bash scripts/status.sh                     # each app's last checked commit and result
gh workflow run push.yml --repo Emmet-v15/v15-build                      # poll now
gh workflow run push.yml --repo Emmet-v15/v15-build -f repos=zerodisk -f branch=wip   # a branch
gh workflow run push.yml --repo Emmet-v15/v15-build-sin -f branch=wip                # an app with its own builder
```

An app is one step in `push.yml` (its name and `KEY_<APP>`), or its own
builder's `push.yml` ([Builders](#builders)). It polls rather
than reacting to a push: the apps' repositories are private and can't run
Actions, git has no hook after a push, and a hook on this PC would miss
pushes from anywhere else. GitHub turns a scheduled workflow off after 60
days without a commit to this repository; `status.sh` says so and how to
turn it back on.

## Tests

Every app is tested with one command, the same in each repository; its
AGENTS.md `test` row says so:

```bash
bash ~/projects/v15-build/scripts/test.sh            # the app in this folder
bash ~/projects/v15-build/scripts/test.sh myapp      # or a folder beside v15-build
```

It runs the app's `test` commands from `ops/build.json`, in the repository's
root, in order:

```json
"test": [
  "cd app && cargo test --workspace --locked",
  "node --test web/test/"
]
```

- Each command runs, even after one fails; the script exits 1 if any did.
  It prints `ok (<s> s): <command>` or the failure's error lines and where
  its whole output is.
- Every `cargo build|check|test|clippy|run|bench|doc` passes `--locked` (or
  `--frozen`); the script refuses one that doesn't, so a test never moves
  `Cargo.lock`. Cargo calls a command makes itself (an npm script) can't be
  seen: pass `--locked` there too.
- On this PC, cargo gets the RAM rule before each command
  (`scripts/ram.sh`): floor((free GB − 6) / 1.5) jobs, at least 1, and 1
  while another build runs.
- The builder runs the same script in every run's `windows` job (the
  original form: in place of the `test` check, before `commands`; a
  platform section: after the `windows` `check`). So passing here is
  passing there, and only what a clean runner can do belongs in `test`
  (no admin, no running server, no live hosts); slower suites stay the
  app's own, named in its AGENTS.md.

A library bump across every app is then one loop, in Git Bash: bump it in
each, then

```bash
for app in myapp otherapp; do bash ~/projects/v15-build/scripts/test.sh $app || echo "$app: failed"; done
```

and commit in each that passed.

### One test, or what changed

```bash
bash ~/projects/v15-build/scripts/test.sh myapp crates/core/src/scan.rs   # one file
bash ~/projects/v15-build/scripts/test.sh myapp scan_skips_links          # one test, by name
bash ~/projects/v15-build/scripts/test.sh myapp --changed --list          # what the diff runs, and why
bash ~/projects/v15-build/scripts/test.sh myapp --changed [--since <rev>]
```

- **A file**: a Rust file runs its crate's tests in it (`tests/x.rs`: `--test x`;
  `src/a/b.rs`: the filter `a::b::`; `lib.rs`: `--lib`); a JS/TS test file (`*.test.*`,
  `*.spec.*`, `test-*`, under `test/` or `tests/`) runs with `bun test` in a bun
  repository, else `node --test`; a `test_*.py` or `test-*.sh` runs by itself; a test the
  test map names runs as the map says; any other file runs what the map runs for it.
- **A name**: a test the map names, else cargo's (`cargo test --workspace --locked <name>`)
  or bun's (`bun test -t <name>`) tests whose name holds it.
- **`--changed`**: the files changed since the merge base with `origin/main` (or
  `--since <rev>`), committed or not, and new ones, through the test map. A file the map
  doesn't name, or one of its `everything`, runs everything: the `test` list and every test
  the map names. With no test map, it is the whole `test` list.

The test map, `ops/test-map.json` (or `scripts/test-map.json`), is only for an app whose
slower integration suites aren't all worth running for every change; its format is star's:

```json
{
  "tests": { "smoke": { "file": "test-smoke.js" }, "ui": { "file": "test-ui.js" } },
  "benches": { "gpu": { "file": "bench-gpu.js", "env": "BENCH_GPU" } },
  "everything": ["scripts/harness.js", "package.json"],
  "map": [
    { "files": ["**/*.md", "docs/**"], "run": [] },
    { "files": ["public/*.css"], "run": ["ui"] },
    { "files": ["src/**"], "run": ["unit", "smoke"] }
  ],
  "run": "node scripts/test-all.js --server {names}",
  "always": ["smoke"]
}
```

A test's `file` is beside the map (else from the root). `map` globs (`**` any folders, `*`
within a name, `?` one character) run the union of what every entry a file matches names:
`[]` nothing, `["*"]` everything, `unit` the `test` list. Optional: `run`, the app's own
harness for named tests (`{names}`, `{files}`; without it each file runs by itself), and
`always`, names every scoped run includes.

## Benchmarks

Measurements (kbps, dB, latency, fps, memory) are numbers, not pass marks (WORKFLOW.md §7):

```bash
bash ~/projects/v15-build/scripts/bench.sh myapp          # every bench (or name one)
bash ~/projects/v15-build/scripts/bench.sh myapp show     # the last run against its baselines
bash ~/projects/v15-build/scripts/bench.sh record <name> <value> [unit] [lower|higher]
```

It runs `ops/build.json`'s `"bench"` commands and the test map's `benches` (one with `env`
only when that variable is `1`; `benchRun` is their harness, like `run`). Each prints
`BENCH {"name": "…", "value": 12.5, "unit": "ms", "better": "lower"}` lines (`"floor"`: a
ratio's least change worth a flag; `"abs"`: flagged when worse by more than this). Every
number is appended to the main checkout's `state/bench/history.jsonl` (gitignored; a worktree
shares it; `BENCH_DIR` elsewhere), the records star's `scripts/bench.js` writes, and compared
with the median of its last 5 ok runs on this PC (3 at least): 3x worse is flagged. It never
blocks: it exits 0, and a bench command that fails is reported and its numbers kept out of
the baselines.

## The kit's version

Every run first reads which v15-kit the app's Cargo.lock files build with
(`scripts/kit.sh`, the `kit` step; `publish.sh` runs it in its preflight):

- **Older than the floor fails**: the run, and the release before anything
  is built. The floor is `FLOOR` in `scripts/kit.sh`, the oldest kit every
  app must ship with. It moves only for a kit release that every app needs
  (a security fix, the update protocol, a broken self-update), and moving it
  stops every app behind it until it is bumped.
- **A path dependency on a local kit fails**: it builds only on this PC.
- **Behind the newest kit tag warns** (here, not on the builder, which can't
  see the kit's tags): the release goes ahead.

Moving apps to a kit release is one command; it fixes each `tag =` (or a
`rev` or `branch`), Tauri's exact pins, and the Cargo.lock files, for the
kit alone, then runs the app's tests. It commits nothing:

```bash
bash ~/projects/v15-build/scripts/bump-kit.sh myapp otherapp            # to the newest tag
bash ~/projects/v15-build/scripts/bump-kit.sh --to v0.8.0 --no-test myapp
```

An app with uncommitted Cargo.toml or Cargo.lock changes is skipped.

v15-notify is part of the kit from v0.9.0 (`crates/v15-notify`; v15-shell
re-exports it as `v15_shell::notify`). Moving to v0.9.0 or later also points a
dependency on the old `Emmet-v15/v15-notify` at the kit's tag and drops
`"v15-notify"` from `deps`. A lock that still holds the old repository's copy
warns, and fails once the kit beside it is v0.9.0 or later (two copies are two
notification clients, and on Android duplicate JNI symbols). The kit's own
repository builds its crates by path (it releases the notify host), so its
locks are not checked.

### Several locks

A repository may hold crates with a `Cargo.lock` alongside the one in `dir`.
Before the keys are deleted, a run (`scripts/fetch.sh`) downloads everything in
`dir`'s lock, plus from every other tracked lock only the commits it pins from
the `deps` repositories, so those crates can pin a different kit than `dir`'s.
Whatever is public in them gets fetched when a command builds them; a lock
nothing builds costs nothing. An unfetchable commit triggers a warning: it
only fails the job if a command actually builds that crate. `kit.sh` and
`bump-kit.sh` also read every tracked lock, for any crate in the kit.

## A release

The `release` section and the app's release-pull config (`ops/<app>.json`
by default, see `pull`; installed on the server as
`/etc/release-pull/<app>.json` via v15-kit's `ops/release-pull/install.sh`)
cover everything:

```json
"release": {
  "app": "myapp",
  "site": "https://v15.studio/myapp",
  "pubkey": "a6c8…",
  "windows": { "files": ["myapp.exe"], "link": "myapp.exe" }
}
```

| key | |
|---|---|
| `app` | the name in the update manifest, the release tags (`<app>-<build>`) and release-pull |
| `site` | where the app's files and `manifest.json` are served; default is `https://v15.studio/<app>` |
| `pubkey` | the public half of the update key, as it appears in the compiled app |
| `key` | the update key's file, relative to the repository (a worktree uses its main checkout's); default `state/update-signing.pem` |
| `package` | the Cargo package whose version the manifest shows; default is the top-level `package` |
| `windows`, `linux`, `linux-arm64`, `macos`, `ios`, `android` | For each platform, the `files` (built by the builder; on Windows, the first one is the exe installed by the kit's updater, served at `url`, defaulting to `<site>/<file>`, with its `.br`; on Linux, the first one is the binary the kit's updater installs, `linux-x86_64` (`linux-arm64`: `linux-aarch64`) in the same manifest, served at `url` without a `.br`) and the `link`, whose download link is at the site root (installed by the release-pull config) |
| `android.sign` | `{"keystore": "…", "password": "…", "alias": "…"}`: The unsigned APK is signed here using zipalign and apksigner; the keystore remains on this machine. |
| `manifest`, `base` | the signed manifest's asset name (default `manifest.json`) and the live manifest it extends (default `<site>/manifest.json`) |
| `extra` | commands that add the app's own files to the release (`$V15_OUT`, with `V15_BUILD_ID`, `V15_VERSION`, `V15_KEY` (the update key's file), `REMOTE`), such as an older manifest; files left on the builder (all but the APK) are not in `$V15_OUT`: their `v15-sum` lines are in `$V15_OUT/../sums-<platform>` |
| `<platform>.symbols` | file names (not paths) the platform's build puts in `$V15_OUT` beside its files: a PDB, split debug info, an unstripped `.so`, source maps. In the original form, `windows.symbols` names files in `target/release/` (`myapp.pdb`). They leave the runner in their own artifact, `<platform>-symbols`; a missing one only warns. [Symbols](#symbols) |
| `pull` | Release-pull configurations, one per release, starting with the app's own; the default is the first of `ops/<app>.json`, `<dir>/ops/<app>.json`, and `ops/release-pull/<app>.json`. A release contains only its configuration's assets and their `SHA256SUMS`. The first release must be complete, whereas a subsequent release (such as star's desktop packages) proceeds once it is ready. |

The app stores a single-line `scripts/publish.sh`:

```bash
exec bash "$(dirname "$0")/../../v15-build/scripts/publish.sh" "$(dirname "$0")/.."
```

`bash scripts/publish.sh` then:

1. **Preflight**: Before building, list all problems with their fixes: main matches GitHub
   (pushing local main ahead if needed), no uncommitted changes; the update key
   (`state/update-signing.pem`, or `key`) and `state/build-artifacts.key` exist, the key's public
   half (`v15-release pubkey`) equals `pubkey`, and `pubkey` is compiled into the app (stored in
   an `.rs` file); `gh` is signed in and the builder holds the app's secrets; the server holds
   each release-pull config (identical to the repo's); for Android, the keystore and the SDK's
   apksigner are present.
2. **Build**: Execute one run on the builder for every platform, generating a build id (unix
   time); each platform's checks run beside its build, or not again when they passed at this
   commit already ([Platforms](#platforms)). The built files stay there: their sha256 and size are read from the
   run's `v15-sum` lines. Only the unsigned APK comes down (decrypted and checked against those
   lines), because the keystore never leaves this PC.
3. **Sign**: Sign the APK with the keystore; sign the exe into the live manifest from its hashes
   (`v15-release add --sha256 --size --br-size`: the signed message is app, platform, build,
   size and sha256, the same as signing the file) and a Linux binary into the same manifest
   (`--platform linux-x86_64`, `linux-aarch64`), then `v15-release verify` checks for each that
   installing the live build would update to this one and that the manifest names the run's
   exe.
4. **Release**: Create a small GitHub release for each release-pull config, holding only what
   was made here (manifests, the app's extra files, the signed APK) and `SHA256SUMS`, which
   lists the builder's files by the run's hashes. Then run the server's
   `release-pull <config> <tag> --from <run>/<platform> ...`, sent the gh token and the artifact
   key on stdin: it fetches the release and the run's encrypted files from GitHub, decrypts them
   (the key is never stored there), checks each against `SHA256SUMS` and the signed manifest,
   installs files in the config's order (manifests last), and fetches each served file back to
   verify its hash there. It keeps the newest five builds' files for
   `release-pull <config> --rollback <tag>` (`--kept` lists them). The five newest GitHub
   releases are retained, as the record of what shipped.

Nothing large crosses this PC's connection except an APK (star's, doomsday's: about 17 MB down
and 17 MB up). Until the server's release-pull is the version that can fetch from the builder
(preflight warns), the files come down and go up in the release as before.

`DRY=1` halts once signing is done, leaving every file except the APK on the builder. `CHECK=1`
runs the preflight on its own, under a release's rules, for an app whose script does something
before the release (star's `deploy.sh`). `BUILD=<id>` picks up a build by skipping any finished
steps (built, signed, on GitHub, installed), so a mid-failure is retried rather than rebuilt
from scratch; a release re-signed during a resume (say a platform was added later) replaces its
GitHub release and gets installed again, because `state/release/<build>/live-<config>` retains
the `SHA256SUMS` they were each installed with; main may have advanced past the build's commit,
provided no newer build exists; the builder's files expire after a day, and any platform rebuilt
is signed again. `LOCAL=1` builds locally instead (for Windows and Android, via the same cargo
command and features or the same build commands, subject to the RAM rule) to work around a
GitHub outage or billing block; those files are uploaded in the GitHub release as usual. Work is
kept in `state/release/<build>/` (retaining the 3 most recent).

### Symbols

Crash reports name frames as module + offset; the build's symbols turn them into functions
and lines. Each release (on since the owner turned reports on, 2026-12-06; `SYMBOLS=0` skips it)
archives each platform's `symbols` on the server after the release,
in `~/v15-reports/symbols/<app>/<build>/`: the server fetches the run's `<platform>-symbols`
artifact itself (the gh token and the artifact key on stdin, as release-pull gets them),
decrypts it and checks each file against the run's `v15-sym` lines, so nothing large crosses
this PC. A `LOCAL=1` build's go up over ssh. A file already there with other content is kept.
A failure only warns (the release is live by then); `BUILD=<id> SYMBOLS=1` tries again while
the run's artifact lasts (a day).

## Keys

Each app's `state/` (gitignored) contains its update key
`update-signing.pem` and `build-artifacts.key`; star's also includes its
macOS certificate (`mac-signing.p12`, `.pw`), and its Android keystore is
`star.keystore` (`.pw`) in its root. These files are the only copies:
losing the update key or the keystore strands every installed app. The
owner backs them up with `.\v15-build.ps1 backup-keys <folder on a USB drive>`
(`scripts/backup-keys.sh`): every app's keys in one tar, encrypted with gpg
(AES-256, a passphrase only the owner knows, asked twice), checked by
decrypting it again, never written unencrypted; one copy on the drive, a
second off-site. `--list` shows the files it takes; folders named in
`~/projects/.key-backup-skip` are left out. Restore into an empty folder
with `gpg -d v15-keys-<date>.tar.gpg | tar -xf -` and copy back only what's
lost: a lost key is restored, never remade.

The repository, and each app's own builder, requires approval for all
outside collaborators on fork pull requests, so no outside workflow runs
occur here.
