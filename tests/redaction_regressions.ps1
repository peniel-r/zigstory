#Requires -Version 7.4
# Checks the shell hook's redaction against the cases shared with src/redact.zig,
# and that secrets never reach payloads, diagnostics or the database.
param([string]$Exe = (Join-Path (Split-Path $PSScriptRoot -Parent) 'zig-out\bin\zigstory.exe'))
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$directory = Join-Path ([IO.Path]::GetTempPath()) "zigstory_redaction_$([Guid]::NewGuid().ToString('N'))"
$saved = @{}
foreach ($name in 'USERPROFILE', 'HOME', 'ZIGSTORY_REDACTION', 'ZIGSTORY_REDACT_PREFIXES') { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
    Write-Host "[PASS] $Message"
}

function Test-StoredText([string]$Text) {
    # Database, WAL, payloads, diagnostics and logs, as raw UTF-8 bytes.
    foreach ($file in Get-ChildItem -LiteralPath (Join-Path $directory '.zigstory') -File -Recurse -Force) {
        if ([Text.Encoding]::Latin1.GetString([IO.File]::ReadAllBytes($file.FullName)).Contains($Text)) { return $true }
    }
    return $false
}

$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'scripts\zsprofile.ps1'), [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -gt 0) { throw ($parseErrors | Out-String) }
foreach ($function in $ast.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
    if ($function.Name -ne 'Global:Prompt') { Invoke-Expression $function.Extent.Text }
}

try {
    $null = New-Item -ItemType Directory -Path $directory
    $env:USERPROFILE = $directory
    $env:HOME = $directory
    $env:ZIGSTORY_REDACTION = $null
    $env:ZIGSTORY_REDACT_PREFIXES = $null

    $cases = Get-Content -LiteralPath (Join-Path $root 'src\redaction_cases.json') -Raw -Encoding utf8 | ConvertFrom-Json
    foreach ($case in $cases) {
        $env:ZIGSTORY_REDACT_PREFIXES = if ($case.PSObject.Properties['prefixes']) { $case.prefixes } else { $null }
        $actual = Protect-ZigstoryCommand $case.input.Replace('{+}', '')
        if ($actual -cne $case.expected) { throw "Redaction case failed: $($case.name)`nExpected: $($case.expected)`nActual:   $actual" }
        if ((Protect-ZigstoryCommand $actual) -cne $actual) { throw "Redaction is not idempotent: $($case.name)" }
    }
    $env:ZIGSTORY_REDACT_PREFIXES = $null
    Assert-True ($cases.Count -gt 0) "The shell hook matches all $($cases.Count) cases shared with the Zig implementation"

    $timer = [Diagnostics.Stopwatch]::StartNew()
    $large = "Write-Output '" + ('a-b_c.d ' * 20000) + "' --password hunter2"
    Assert-True ((Protect-ZigstoryCommand $large).EndsWith('--password <REDACTED>') -and $timer.Elapsed.TotalSeconds -lt 2) 'Large commands are redacted in bounded time'

    $Global:ZigstorySessionId = [Guid]::NewGuid().ToString()
    $Global:ZigstoryRecordingProcesses = [Collections.Generic.List[object]]::new()
    $Global:ZigstoryBin = Join-Path $directory 'not-installed.exe'
    try { ZigstoryRecordCommand 'tool --password live-secret-1' 'local' 0 1 } catch { }
    $pending = @([IO.Directory]::EnumerateFiles((Get-ZigstoryRecordingDirectory), '*.json'))
    $payload = Get-Content -LiteralPath $pending[0] -Raw | ConvertFrom-Json
    Assert-True ($payload[0].cmd -ceq 'tool --password <REDACTED>' -and -not (Test-StoredText 'live-secret-1')) 'Failed recordings never leave a secret in the pending payload or diagnostic'

    $exePath = (Resolve-Path -LiteralPath $Exe).Path
    # A payload written by an older hook still holds the original text.
    $old = Join-Path $directory 'old-payload.json'
    [IO.File]::WriteAllText($old, '[{"cmd":"tool --password old-secret-2","cwd":"local","event_id":"old"}]')
    & $exePath import --file $old --consume 2>&1 | Out-Null
    Assert-True ($LASTEXITCODE -eq 0) 'Older pending payloads still import'
    & $exePath add --cmd 'tool --password add-secret-3' --cwd local 2>&1 | Out-Null
    Assert-True ($LASTEXITCODE -eq 0) 'Commands with secrets can still be added'
    Assert-True (-not (Test-StoredText 'old-secret-2') -and -not (Test-StoredText 'add-secret-3')) 'Neither the database nor its search index contains the secrets'
    Assert-True (Test-StoredText 'tool --password <REDACTED>') 'The rest of the command remains searchable'

    $env:ZIGSTORY_REDACT_PREFIXES = 'corp_'
    & $exePath add --cmd 'use corp_abcd1234' --cwd local 2>&1 | Out-Null
    Assert-True (-not (Test-StoredText 'corp_abcd1234')) 'The executable honors custom token prefixes'
    $env:ZIGSTORY_REDACTION = 'typo'
    Assert-True ((Protect-ZigstoryCommand 'x --token abc') -ceq 'x --token <REDACTED>') 'An unrecognized setting keeps redaction on'
    $env:ZIGSTORY_REDACTION = 'off'
    & $exePath add --cmd 'tool --password kept-4' --cwd local 2>&1 | Out-Null
    Assert-True ((Protect-ZigstoryCommand 'x --token abc') -ceq 'x --token abc' -and (Test-StoredText 'kept-4')) 'Redaction can be turned off explicitly'
} finally {
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    if (Test-Path -LiteralPath $directory) { Remove-Item -LiteralPath $directory -Recurse -Force }
}
