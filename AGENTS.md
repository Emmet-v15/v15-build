# v15-build — agent guidelines

The public builder (`Emmet-v15/v15-build`) for the owner's private apps: GitHub's free
runners check and build each app from its `ops/build.json` (`.github/workflows/build.yml`),
the push poller checks every new commit on an app's main (`push.yml`), and the scripts here
are the one way every app tests (`scripts/test.sh`), benchmarks (`scripts/bench.sh`) and
releases (`scripts/publish.sh`). star3 and sin run the same workflows from builder
repositories of their own (`Emmet-v15/v15-build-star`, `Emmet-v15/v15-build-sin`, named by
`"builder"` in their `ops/build.json`), each a thin caller of this one's, for a 10 GB cache
of their own (README.md, "Builders"). [README.md](README.md) is the full reference.

## Commands

One entry point, `.\v15-build.ps1 <command>` in PowerShell from the repo: alone it lists the
commands, `-WhatIf` prints what one would run. Each runs a script here in Git Bash.

| Verb | Command |
|---|---|
| test | `.\v15-build.ps1 test [app] [file\|name\|--changed [--list]]`: `bash scripts/test.sh`, an app's `ops/build.json` "test" commands (what the builder runs), one test, or what the diff touches through its `ops/test-map.json` (README.md, "Tests") |
| bench | `.\v15-build.ps1 bench [app] [name\|show]`: `bash scripts/bench.sh`, numbers into the app's `state/bench/history.jsonl`, flagged at 3x their baseline, never blocking (README.md, "Benchmarks") |
| status | `.\v15-build.ps1 status`: `bash scripts/status.sh`, each app's last push check, the poller, the open `push check` issues |
| check | `.\v15-build.ps1 check <app>`: the app's checks on the builder at its pushed main (`dispatch.sh`'s `v15_build`); an app's own `scripts/ci.sh` does the same for its branch |
| kit | `.\v15-build.ps1 kit <app>`: `bash scripts/kit.sh`, the v15-kit the app builds with; `bash scripts/bump-kit.sh <app>…` moves apps to a kit tag |
| backup | `.\v15-build.ps1 backup-keys <folder on a USB drive>`: `bash scripts/backup-keys.sh`, every app's keys in one gpg-encrypted archive, checked; `--list` shows the files. The owner's (README.md, "Keys") |
| deploy | `.\v15-build.ps1 publish <app>`: `bash scripts/publish.sh <app repo>`, an app's release (each app's own `scripts/publish.sh` calls it). Needs the owner's word |

## Live

- The workflows run on GitHub: `build.yml` only by `workflow_dispatch` (from `dispatch.sh`),
  `push.yml` every 10 minutes. A push to main here changes every app's next run, the
  apps' own builders included (they call this repository's workflows at `@main`).
- Releases install on empire through each app's release-pull config (v15-kit's
  `ops/release-pull`); symbols (on by default) in empire's
  `~/v15-reports/symbols/` (README.md, "Symbols").
- Don't dispatch builder runs, releases or push-poller runs without the owner's word: they
  cost Actions minutes, and a release goes live.

## Verification

`bash -n` every changed script; for `test.sh`, `test-plan.js` and `bench.sh`, a run on a
real app (`bash scripts/test.sh v15-kit notify/web/test/core.test.js`, `--changed --list`)
and a scratch repository with a fake `BENCH` command. A workflow change: re-read it whole
(every app builds with it) and parse it as YAML; the next push check or dispatched run is
its test, which the owner starts.

## Testing

Tests run while the owner is using this PC, so every automated test (`test.sh`, `bench.sh`,
the apps' `ops/build.json` "test", and any script a test runs) is silent and windowless:

- no window, console, tray icon, toast or sound; nothing captures the real screen, mic,
  camera or audio output; no real input (`SendInput`, hooks) and no changes to the real system.
- a process a test spawns gets `CREATE_NO_WINDOW`
  (`std::os::windows::process::CommandExt`, `.creation_flags(0x0800_0000)`), so no console
  flashes up even when the runner has none; a script starts its tools hidden
  (`Start-Process -NoNewWindow` or `-WindowStyle Hidden`; node's `spawnSync` with
  `windowsHide: true`).
- anything that needs a desktop is `#[ignore = "<what it does>: run with --ignored"]`, run by
  hand only when the owner asks: `cargo test -p <crate> <name> -- --ignored`.

Here: this repository has no tests of its own; its scripts run the apps' tests, with output
in files under the temp folder and cargo under the RAM rule (`ram.sh`). Benchmarks never
block. Loopback only: nothing here talks to a server but GitHub (`gh`) and, in `publish.sh`,
empire over ssh.

## Deploy

Push to main (fast-forward). The builder runs the workflow as main has it on the next
dispatch, and `push.yml`'s next poll. Check it landed: `.\v15-build.ps1 status`, or the next
run's log on GitHub.

## Conventions

- Public: nothing secret, no private app names beyond those the README already has, never
  `toJSON(secrets)`. Logs are public: steps print error lines only.
- Each secret is read by the one step that needs it; deploy keys are deleted before app code
  runs; actions pinned by commit, runner images by name.
- Scripts on the builder path (named in workflows, `ops/build.json`, apps' `ci.sh` and
  `publish.sh`) keep their names; `test.sh [app]` alone stays the whole "test" list.
- Bash scripts start with a synopsis comment; PowerShell only in `v15-build.ps1`.

## Off-limits

- Dispatching builds or releases, `publish.sh` without `DRY=1`, the poller's schedule, and
  anything on empire: the owner's word first.
- Secrets: never printed, never all exposed to one step.
- Apps' keys (`state/*.pem`, `*.key`, keystores) are theirs; never read, copy or regenerate.
  `backup-keys` is the owner's to run (it asks for the passphrase); test it only on a
  stand-in tree (`V15_KEYS_ROOT`, `V15_KEYS_PASS`, `ALLOW_C=1`).

## Docs

- [README.md](README.md): an app's `ops/build.json`, platforms, push checks, tests,
  benchmarks, the kit's version, releases, symbols, keys.
- `~/projects/WORKFLOW.md`: the standard every app follows (§4 CI, §6 scripts, §7 testing).
