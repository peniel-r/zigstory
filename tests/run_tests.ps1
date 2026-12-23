#!/usr/bin/env pwsh
#Requires -Version 7.0
<#
.SYNOPSIS
    Quick runner: build zigstory then execute the functional test suite.
    Run from the repository root:

        pwsh -NoProfile -File tests/run_tests.ps1

    Pass extra flags through to the test script, e.g.:
        pwsh -NoProfile -File tests/run_tests.ps1 -Verbose -KeepDb
#>
param(
    [switch]$SkipBuild,
    [switch]$Verbose,
    [switch]$KeepDb
)

$here = $PSScriptRoot
& "$here\functional_tests.ps1" @PSBoundParameters
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
& pwsh -NoProfile -File "$here\json_regressions.ps1"
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
& pwsh -NoProfile -File "$here\recording_regressions.ps1"
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
& pwsh -NoProfile -File "$here\redaction_regressions.ps1"
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
& pwsh -NoProfile -File "$here\async_recording_regressions.ps1"
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
& pwsh -NoProfile -File "$here\fzf_regressions.ps1"
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
& pwsh -NoProfile -File "$here\upgrade_regressions.ps1"
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
& pwsh -NoProfile -File "$here\logging_regressions.ps1"
exit $LASTEXITCODE
