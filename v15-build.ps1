<#
v15-build's commands in one place: .\v15-build.ps1 <command> [args]. Alone, or with help, it lists them; -WhatIf prints what a command would run.
#>
[CmdletBinding(SupportsShouldProcess, PositionalBinding = $false)]
param(
    [Parameter(Position = 0)][string]$Command = 'help',
    [Parameter(ValueFromRemainingArguments)][string[]]$Rest = @()
)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$bash = Join-Path $env:ProgramFiles 'Git\bin\bash.exe' # Git Bash: `bash` on PATH is WSL's

# Runs a Git Bash script of this repo (under -WhatIf, prints it); its failure is this script's exit code.
function Invoke-Script([string]$Script, [string[]]$ArgList) {
    if ($WhatIfPreference) { "What if: $bash scripts/$Script $($ArgList -join ' ')"; return }
    Push-Location $root
    try {
        & $bash "scripts/$Script" @ArgList
        if ($LASTEXITCODE) { exit $LASTEXITCODE }
    } finally { Pop-Location }
}

# The app's checks on the builder at its pushed main: dispatch.sh's v15_build.
function Invoke-Check {
    if (-not $Rest) { 'check: name the app (its folder beside this repo)'; exit 1 }
    $app = $Rest[0]
    # (in the app's folder: v15_build reads its builder from the app's ops/build.json)
    $line = 'source scripts/dispatch.sh && cd "../$1" && git fetch -q origin main && sha=$(git rev-parse origin/main) ' +
            '&& repo=$(git remote get-url origin | sed -E "s#\.git$##; s#.*[/:]##") && v15_build "$repo" "$sha"'
    if ($WhatIfPreference) { "What if: $bash -c '$line' _ $app"; return }
    Push-Location $root
    try {
        & $bash -c $line _ $app
        if ($LASTEXITCODE) { exit $LASTEXITCODE }
    } finally { Pop-Location }
}

$commands = [ordered]@{
    test    = @{ Help = "an app's tests: [app] [file|name|--changed [--list]] (scripts/test.sh)"
                 Run  = { Invoke-Script 'test.sh' $Rest } }
    bench   = @{ Help = "an app's benchmarks, never blocking: [app] [name|show] (scripts/bench.sh)"
                 Run  = { Invoke-Script 'bench.sh' $Rest } }
    status  = @{ Help = "each app's last push check, the poller, open issues (scripts/status.sh)"
                 Run  = { Invoke-Script 'status.sh' $Rest } }
    kit     = @{ Help = 'the v15-kit an app builds with, against the floor and the latest tag: <app>... (scripts/kit.sh)'
                 Run  = { Invoke-Script 'kit.sh' $Rest } }
    check   = @{ Help = "the app's checks and tests on the builder, at its pushed main: <app>"
                 Run  = { Invoke-Check } }
    'backup-keys' = @{ Help = "every app's keys into one encrypted archive: <folder on a USB drive> | --list (scripts/backup-keys.sh). The owner's"
                 Run  = { Invoke-Script 'backup-keys.sh' $Rest } }
    publish = @{ Help = "a release, the shared way: <app> (scripts/publish.sh; `$env:DRY=1 builds and signs only). Needs the owner's word"
                 Run  = {
                     if (-not $Rest) { 'publish: name the app (its folder beside this repo)'; exit 1 }
                     Invoke-Script 'publish.sh' @("../$($Rest[0])")
                 } }
}

if ($Command -in 'help', '-h', '--help', '/?') {
    'v15-build: .\v15-build.ps1 <command> [args]   (-WhatIf: show what it would run)'
    foreach ($name in $commands.Keys) { '  {0,-8} {1}' -f $name, $commands[$name].Help }
    return
}
if (-not $commands.Contains($Command)) {
    Write-Host "v15-build: no command '$Command'; .\v15-build.ps1 lists them"
    exit 1
}
& $commands[$Command].Run
