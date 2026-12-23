# ─────────────────────────────────────────────────────────────────────────────
# zigstory PowerShell Profile Integration
# ─────────────────────────────────────────────────────────────────────────────

# Auto-detect zigstory executable location
# Try APPDATA first (installed), then repository (dev)
$AppDataExe = Join-Path $env:APPDATA "zigstory\zigstory.exe"
if (Test-Path $AppDataExe) {
    $Global:ZigstoryBin = $AppDataExe
} else {
    # Try to find in repository (dev mode)
    $ScriptRepoRoot = Split-Path -Parent $PSScriptRoot
    $DevExe = Join-Path $ScriptRepoRoot "zig-out\bin\zigstory.exe"
    if (Test-Path $DevExe) {
        $Global:ZigstoryBin = $DevExe
    } else {
        # Last resort: assume it's in PATH
        $Global:ZigstoryBin = "zigstory.exe"
    }
}

# Commands to skip
$Global:ZigstorySkipPatterns = @(
    '^\s*$', '^[a-zA-Z]:$', '^exit$', '^cd\s+$',
    '^cd \.$', '^pwd$', '^cls$', '^clear$', '^$'
)

function Global:ZigstoryShouldRecord($cmd) {
    $trimmedCmd = $cmd.Trim()
    if ([string]::IsNullOrWhiteSpace($trimmedCmd)) { return $false }
    foreach ($pattern in $Global:ZigstorySkipPatterns) {
        if ($trimmedCmd -match $pattern) { return $false }
    }
    return $true
}

foreach ($name in @('ZigstoryRecordingProcesses', 'ZigstorySessionId', 'ZigstoryAcceptedCommand',
    'ZigstoryHistoryCaptureInstalled', 'ZigstoryPreviousHistoryHandler',
    'ZigstoryOldPromptScriptBlock', 'ZigstoryLastHistoryId')) {
    if ($null -eq (Get-Variable -Name $name -Scope Global -ErrorAction SilentlyContinue)) {
        Set-Variable -Name $name -Scope Global -Value $null
    }
}
if ($null -eq $Global:ZigstoryRecordingProcesses) {
    $Global:ZigstoryRecordingProcesses = [Collections.Generic.List[object]]::new()
}
if ($null -eq $Global:ZigstorySessionId) {
    $Global:ZigstorySessionId = [Guid]::NewGuid().ToString()
}
$Global:ZigstoryPromptDirectory = $PWD.ProviderPath

function Global:Write-ZigstoryLog {
    param(
        [ValidateSet('Error', 'Warning', 'Info', 'Debug')][string]$Level = 'Error',
        [Parameter(Mandatory)][ValidatePattern('^[a-zA-Z0-9_.-]{1,128}$')][string]$Event,
        [ValidatePattern('^[a-zA-Z0-9_.-]{1,128}$')][string]$Code
    )
    $levels = @('Error', 'Warning', 'Info', 'Debug', 'Off')
    $threshold = if ($env:ZIGSTORY_LOG_LEVEL) { $env:ZIGSTORY_LOG_LEVEL } else { 'Error' }
    if ($threshold -notin $levels) {
        Write-Warning 'Invalid ZIGSTORY_LOG_LEVEL; using Error.'
        $threshold = 'Error'
    }
    $ranks = @{ Error = 0; Warning = 1; Info = 2; Debug = 3; Off = 4 }
    if ($threshold -eq 'Off' -or $ranks[$Level] -gt $ranks[$threshold]) { return }
    try {
        $directory = if ($env:ZIGSTORY_LOG_DIR) { $env:ZIGSTORY_LOG_DIR } else {
            Join-Path (Split-Path (Get-ZigstoryRecordingDirectory)) 'logs'
        }
        [IO.Directory]::CreateDirectory($directory) | Out-Null
        $lock = [IO.File]::Open((Join-Path $directory 'powershell.lock'),
            [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::ReadWrite)
        try {
            for ($attempt = 0; ; $attempt++) {
                try { $lock.Lock(0, 1); break }
                catch [IO.IOException] {
                    if ($attempt -ge 99) { throw }
                    Start-Sleep -Milliseconds 10
                }
            }
            try {
                $path = Join-Path $directory 'powershell.log'
                $line = ConvertTo-Json -Compress -InputObject @{
                    timestamp = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                    level = $Level
                    component = 'powershell'
                    event = $Event
                    code = $Code
                }
                $bytes = [Text.UTF8Encoding]::new($false).GetBytes("$line`n")
                if ([IO.File]::Exists($path) -and ([IO.FileInfo]::new($path).Length + $bytes.Length) -gt 1MB) {
                    [IO.File]::Move($path, "$path.1", $true)
                }
                $file = [IO.File]::Open($path, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::Read)
                try { $file.Write($bytes) } finally { $file.Dispose() }
            } finally { $lock.Unlock(0, 1) }
        } finally { $lock.Dispose() }
    } catch {
        Write-Warning "zigstory logging failed: $($_.Exception.GetType().Name)"
    }
}

function Global:Get-ZigstoryRecordingDirectory {
    $homeDirectory = if ($env:USERPROFILE) { $env:USERPROFILE } else { $env:HOME }
    if (-not $homeDirectory) { throw 'Cannot determine history recording directory' }
    return Join-Path $homeDirectory '.zigstory\pending'
}

function Global:Start-ZigstoryRecordingImport([string]$Path) {
    $launcher = 'zigstoryPredictor.RecordingImporter' -as [type]
    if ($null -ne $launcher) {
        Initialize-ZigstoryRecordingExit
        $operation = $launcher::Start($Global:ZigstoryBin, $Path)
        $Global:ZigstoryRecordingProcesses.Add([pscustomobject]@{ Operation = $operation; Path = $Path })
        return
    }
    # Recording-only installations without the helper retain direct launch.
    $process = [Diagnostics.Process]::new()
    try {
        $process.StartInfo = [Diagnostics.ProcessStartInfo]::new()
        $process.StartInfo.FileName = $Global:ZigstoryBin
        $process.StartInfo.UseShellExecute = $false
        $process.StartInfo.CreateNoWindow = $true
        $process.StartInfo.RedirectStandardError = $true
        foreach ($argument in @('import', '--file', $Path, '--consume')) {
            $process.StartInfo.ArgumentList.Add($argument)
        }
        if (-not $process.Start()) { throw 'Importer did not start' }
        $errorTask = $process.StandardError.ReadToEndAsync()
        $Global:ZigstoryRecordingProcesses.Add([pscustomobject]@{
            Process = $process
            ErrorTask = $errorTask
            Path = $Path
        })
    } catch {
        Write-ZigstoryLog -Event 'recording_launch_failed' -Code $_.Exception.GetType().Name
        $process.Dispose()
        [IO.File]::WriteAllText("$Path.error", "Launch failed: $($_.Exception.Message)")
        throw
    }
}

function Global:Initialize-ZigstoryRecordingExit {
    $subscription = Get-Variable -Name ZigstoryRecordingExitSubscription -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    if ($null -ne $subscription -and (Get-EventSubscriber -SubscriptionId $subscription -Force -ErrorAction SilentlyContinue)) { return }
    # Register once before submitting any background launch. Normal exit waits
    # for launch, not import completion; force termination retains retry payloads.
    Register-EngineEvent -SourceIdentifier PowerShell.Exiting -SupportEvent -Action {
        if (-not [zigstoryPredictor.RecordingImporter]::WaitForPendingLaunches(10000)) {
            Write-Warning 'zigstory importer launch did not finish before exit; pending payloads can be retried.'
        }
    }
    $Global:ZigstoryRecordingExitSubscription = (Get-EventSubscriber -SourceIdentifier PowerShell.Exiting -Force |
        Sort-Object SubscriptionId -Descending | Select-Object -First 1).SubscriptionId
}

function Global:Complete-ZigstoryRecordings {
    [CmdletBinding()]
    param()
    for ($i = $Global:ZigstoryRecordingProcesses.Count - 1; $i -ge 0; $i--) {
        $recording = $Global:ZigstoryRecordingProcesses[$i]
        if ($null -ne $recording.PSObject.Properties['Operation']) {
            if (-not $recording.Operation.Completion.IsCompleted) { continue }
            try {
                $result = $recording.Operation.Completion.GetAwaiter().GetResult()
                if (-not $result.Success) {
                    Write-Warning "zigstory recording failed. Payload: $($recording.Path); diagnostic: $($recording.Path).error. Run Retry-ZigstoryPendingRecordings after resolving the error."
                }
            } finally { $Global:ZigstoryRecordingProcesses.RemoveAt($i) }
            continue
        }
        if (-not $recording.Process.HasExited) { continue }
        try {
            $detail = $recording.ErrorTask.GetAwaiter().GetResult()
            if ($recording.Process.ExitCode -ne 0 -or [IO.File]::Exists($recording.Path)) {
                Write-ZigstoryLog -Event 'recording_import_failed' -Code "Exit_$($recording.Process.ExitCode)"
                if (-not [IO.File]::Exists("$($recording.Path).error")) {
                    [IO.File]::WriteAllText("$($recording.Path).error",
                        "Importer exited with code $($recording.Process.ExitCode) without consuming the payload. Verify the installed executable supports --consume. $detail")
                }
                Write-Warning "zigstory recording failed. Payload: $($recording.Path); diagnostic: $($recording.Path).error. Run Retry-ZigstoryPendingRecordings after resolving the error."
            }
        } finally {
            $recording.Process.Dispose()
            $Global:ZigstoryRecordingProcesses.RemoveAt($i)
        }
    }
}

function Global:Retry-ZigstoryPendingRecordings {
    Complete-ZigstoryRecordings
    $directory = Get-ZigstoryRecordingDirectory
    if (-not [IO.Directory]::Exists($directory)) { return }
    foreach ($path in [IO.Directory]::EnumerateFiles($directory, '*.json')) {
        if (@($Global:ZigstoryRecordingProcesses | Where-Object Path -eq $path).Count -gt 0) { continue }
        try {
            Start-ZigstoryRecordingImport $path
        } catch {
            Write-Warning "zigstory could not retry $path; see $path.error. $($_.Exception.Message)"
        }
    }
}

function Global:Get-ZigstoryRedactionRules {
    $prefixes = "$env:ZIGSTORY_REDACT_PREFIXES"
    $cached = Get-Variable -Name ZigstoryRedactionRules -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    if ($null -ne $cached -and $cached.Prefixes -ceq $prefixes) { return $cached }
    $custom = @(foreach ($item in $prefixes.Split(';')) {
        $prefix = $item.Trim(" `t".ToCharArray())
        if ($prefix -cmatch '\A[A-Za-z0-9_-]{3,}\z') { '|(?<v>' + [regex]::Escape($prefix) + '[A-Za-z0-9_-]{8,})' }
    }) -join ''
    $patterns = @{
        PrivateKey = '-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----(?<v>[\s\S]*?)(?=-----END|\z)'
        UrlPassword = '://[^ \t\r\n/?#''"@:]*:(?<v>[^ \t\r\n/?#''"]+)@'
        Name = '(?i)(?<![a-z0-9_-])(?:[a-z0-9_-]*?(?:password|passwd|pwd|passphrase|secret|token|(?:api|access|account)[_-]?key|authorization)|(?<=[?&])sig)(?![a-z0-9_-])'
        Assignment = '\G(?:[\\`]["'']|["'']{0,2})[ \t\r\n]*(?<op>[:=])(?<space>[ \t\r\n]*)'
        Blank = '\G(?:[ \t]|[\\`]\r?\n)+'
        EscapedValue = '\G[\\`](?<q>["''])(?<v>(?:(?!\k<q>)[^\\`])*)'
        DoubledValue = '\G(?<q>["''])\k<q>(?=[^ \t\r\n"'',;&|)}\]:])(?<v>(?:(?!\k<q>)[\s\S])*)'
        QuotedValue = '\G(?:"(?<v>(?:[^"`\\]|[`\\][\s\S]|"")*)|''(?<v>(?:[^'']|'''')*))'
        BareValue = '\G(?<v>[^ \t\r\n''"`;&|]+)'
        Scheme = '(?i)\G(?:bearer|basic|token|apikey)[ \t]+'
        SecureString = '(?i)ConvertTo-SecureString(?=[ \t])(?:[ \t]+-[a-z]+)*[ \t]*(?=["''])'
        CurlUser = '(?<![^ \t\r\n])(?:-[uU](?:[ \t]+|(?=["'']))|--(?:proxy-)?user[ \t=]+)(?:(?<q>["''])[^ \t\r\n''":]*:(?<v>(?:(?!\k<q>)[\s\S])+)|[^ \t\r\n''":]*:(?<v>[^ \t\r\n''"`;&|]+))'
        Format = '(?<![A-Za-z0-9])(?:(?i:bearer)[ \t]+(?=[A-Za-z0-9_.~+/=-]*[0-9])(?<v>[A-Za-z0-9_.~+/=-]{16,})' +
            '|(?<v>(?:gh[pousr]_|github_pat_|AIza|npm_|hf_|pypi-|dop_v1_)[A-Za-z0-9_-]{30,})' +
            '|(?<v>glpat-[A-Za-z0-9_-]{20,})|(?<v>sk-(?=[A-Za-z0-9_-]*[0-9])[A-Za-z0-9_-]{20,})' +
            '|(?<v>(?:xox[abprs]|xapp)-[A-Za-z0-9_-]{10,})|(?<v>(?:AKIA|ASIA|sk_live_|sk_test_|rk_live_)[A-Za-z0-9_-]{16,})' +
            '|(?<v>SG\.[A-Za-z0-9_.-]{30,})|(?<v>eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_.-]{8,})' + $custom + ')'
        Placeholder = '\A<[A-Za-z0-9_ .-]*>[,)}\]]*\z'
        Reference = '\A(?:<[A-Za-z0-9_ .-]*>[,)}\]]*|\$\([\s\S]*|\$[A-Za-z0-9_:{}.\[\],)]+|%[A-Za-z0-9_]+%)\z'
    }
    $rules = @{ Prefixes = $prefixes }
    foreach ($name in $patterns.Keys) {
        # A timeout throws, so a command that cannot be checked is not recorded.
        $rules[$name] = [regex]::new($patterns[$name], [Text.RegularExpressions.RegexOptions]::CultureInvariant, [TimeSpan]::FromSeconds(1))
    }
    $Global:ZigstoryRedactionRules = $rules
    return $rules
}

function Global:Get-ZigstorySecretValue($Rules, [string]$Text, [int]$At, [bool]$LiteralOnly, [bool]$Authorization) {
    # Returns the start, end and whether to keep the value (it only names a secret).
    if ($At -ge $Text.Length) { return }
    foreach ($kind in 'EscapedValue', 'DoubledValue', 'QuotedValue') {
        $match = $Rules[$kind].Match($Text, $At)
        if ($match.Success) { break }
    }
    if ($match.Success) {
        $value = $match.Groups['v']
        $start = $value.Index
        if ($Authorization) { $start += $Rules.Scheme.Match($value.Value).Length }
    } else {
        if ($LiteralOnly -or '(:='.Contains($Text[$At])) { return }
        $start = $At
        if ($Authorization) { $start += $Rules.Scheme.Match($Text, $At).Length }
        $value = $Rules.BareValue.Match($Text, $start)
        if (-not $value.Success) { return }
    }
    $end = $value.Index + $value.Length
    if ($end -eq $start) { return }
    # Single-quoted text is literal, so '$value' is not a variable reference.
    $rule = if ($Text[$At] -eq "'") { 'Placeholder' } else { 'Reference' }
    return $start, $end, $Rules[$rule].IsMatch($Text.Substring($start, $end - $start))
}

function Global:Find-ZigstorySecret($Rules, [string]$Rule, [string]$Text, [int]$From) {
    $next = $From
    while (($match = $Rules[$Rule].Match($Text, $next)).Success) {
        $next = $match.Index + $match.Length
        $found = $null
        if ($Rule -eq 'SecureString') {
            $found = Get-ZigstorySecretValue $Rules $Text $next $true $false
        } elseif ($Rule -eq 'Name') {
            $assignment = $Rules.Assignment.Match($Text, $next)
            if ($assignment.Success) {
                # `$name = word` runs a command, and `name = word` is code as well;
                # literals there are quoted.
                $literalOnly = ($match.Index -gt 0 -and $Text[$match.Index - 1] -eq '$') -or
                    ($assignment.Groups['op'].Value -eq '=' -and $assignment.Groups['space'].Length -gt 0)
                $authorization = $match.Value.EndsWith('authorization', [StringComparison]::OrdinalIgnoreCase)
                $found = Get-ZigstorySecretValue $Rules $Text ($next + $assignment.Length) $literalOnly $authorization
            } elseif ($match.Value[0] -eq '-') {
                $blank = $Rules.Blank.Match($Text, $next)
                $at = $next + $blank.Length
                if ($blank.Success -and $at -lt $Text.Length -and $Text[$at] -ne '-') {
                    $found = Get-ZigstorySecretValue $Rules $Text $at $false $false
                }
            }
        } else {
            $value = $match.Groups['v']
            $keep = if ($Rule -eq 'Format') { $false }
                elseif ($match.Groups['q'].Value -eq "'") { $Rules.Placeholder.IsMatch($value.Value) }
                else { $Rules.Reference.IsMatch($value.Value) }
            $found = $value.Index, ($value.Index + $value.Length), $keep
        }
        if ($null -ne $found) { return $found }
    }
}

function Global:Protect-ZigstoryCommand([string]$Command) {
    # Replaces recognizable secrets. src/redact.zig implements the same rules for
    # the other writers; change both and src/redaction_cases.json together.
    if ($env:ZIGSTORY_REDACTION -eq 'Off') { return $Command }
    $rules = Get-ZigstoryRedactionRules
    foreach ($rule in 'PrivateKey', 'UrlPassword', 'Name', 'SecureString', 'CurlUser', 'Format') {
        if ($rule -eq 'CurlUser' -and -not $Command.Contains('curl', [StringComparison]::OrdinalIgnoreCase)) { continue }
        $result = $null
        $copied = 0
        $position = 0
        while ($null -ne ($found = Find-ZigstorySecret $rules $rule $Command $position)) {
            $position = $found[0]
            # Kept values may still contain a nested secret, so continue inside them.
            if ($found[2]) { continue }
            if ($null -eq $result) { $result = [Text.StringBuilder]::new() }
            $null = $result.Append($Command, $copied, $found[0] - $copied).Append('<REDACTED>')
            $copied = $position = $found[1]
        }
        if ($null -ne $result) { $Command = $result.Append($Command, $copied, $Command.Length - $copied).ToString() }
    }
    return $Command
}

function Global:ZigstoryRecordCommand($cmd, $cwd, $exitCode, $duration,
    [long]$timestamp = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) {
    # Redact first: the payload below stays on disk if the import fails.
    $cmd = Protect-ZigstoryCommand $cmd
    $directory = Get-ZigstoryRecordingDirectory
    [IO.Directory]::CreateDirectory($directory) | Out-Null
    $eventId = [Guid]::NewGuid().ToString()
    $path = Join-Path $directory "$eventId.json"
    $payload = @{
        cmd = $cmd
        cwd = $cwd
        exit_code = $exitCode
        duration_ms = $duration
        timestamp = $timestamp
        session_id = $Global:ZigstorySessionId
        hostname = [Environment]::MachineName
        event_id = $eventId
    }
    $json = ConvertTo-Json -InputObject @($payload) -Compress
    [IO.File]::WriteAllText($path, $json, [Text.UTF8Encoding]::new($false))
    Start-ZigstoryRecordingImport $path
}

function Global:Initialize-ZigstoryHistoryCapture {
    if ($Global:ZigstoryHistoryCaptureInstalled) { return }
    $Global:ZigstoryPreviousHistoryHandler = (Get-PSReadLineOption).AddToHistoryHandler
    Set-PSReadLineOption -AddToHistoryHandler {
        param($line)
        $decision = if ($null -ne $Global:ZigstoryPreviousHistoryHandler) {
            $Global:ZigstoryPreviousHistoryHandler.Invoke($line)
        } else { $true }
        # Remember PSReadLine's decision: commands it keeps out of its history file,
        # such as lines that appear to contain secrets, are not recorded either.
        $Global:ZigstoryAcceptedCommand = [pscustomobject]@{
            Command = $line
            Directory = $PWD.ProviderPath
            HistoryOption = Get-ZigstoryHistoryOption $decision
        }
        return $decision
    }
    $Global:ZigstoryHistoryCaptureInstalled = $true
}

function Global:Get-ZigstoryHistoryOption($Decision) {
    # Interpret AddToHistoryHandler results the way PSReadLine does.
    if ($Decision -is [bool]) { return $(if ($Decision) { 'MemoryAndFile' } else { 'SkipAdding' }) }
    if ($null -ne $Decision) {
        try { return ([Microsoft.PowerShell.AddToHistoryOption]$Decision).ToString() } catch { }
    }
    return 'MemoryAndFile'
}

function Global:Test-ZigstoryHistoryAllowed([string]$Command, $Accepted) {
    # Record only commands that PSReadLine would also save to its history file.
    $option = if ($null -ne $Accepted) { $Accepted.PSObject.Properties['HistoryOption'] } else { $null }
    if ($null -ne $option) { return $option.Value -eq 'MemoryAndFile' }
    # Without an acceptance decision, apply PSReadLine's sensitive-data check when available.
    $readLine = 'Microsoft.PowerShell.PSConsoleReadLine' -as [type]
    if ($null -ne $readLine -and $null -ne $readLine.GetMethod('GetDefaultAddToHistoryOption')) {
        return $readLine::GetDefaultAddToHistoryOption($Command).ToString() -eq 'MemoryAndFile'
    }
    return $true
}

function Global:Get-ZigstoryExitCode([bool]$Succeeded, $NativeExitCode, [string]$Command) {
    if ($Succeeded) { return 0 }
    if ($null -eq $NativeExitCode -or $NativeExitCode -eq 0) { return 1 }
    $tokens = $null
    $parseErrors = $null
    $ast = [Management.Automation.Language.Parser]::ParseInput($Command, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count -eq 0 -and $ast.EndBlock.Statements.Count -gt 0) {
        $statement = $ast.EndBlock.Statements[-1]
        if ($statement -is [Management.Automation.Language.PipelineAst]) {
            $lastCommand = $statement.PipelineElements[-1]
            if ($lastCommand -is [Management.Automation.Language.CommandAst]) {
                $name = $lastCommand.GetCommandName()
                if ($name) {
                    $resolved = Get-Command $name -ErrorAction SilentlyContinue
                    while ($resolved -is [Management.Automation.AliasInfo]) { $resolved = $resolved.ResolvedCommand }
                    if ($null -ne $resolved -and $resolved.CommandType -eq 'Application') {
                        return [int]$NativeExitCode
                    }
                }
            }
        }
    }
    return 1
}

# IMPORTANT: Capture old prompt BEFORE we define ours, and only once
if ($null -eq $Global:ZigstoryOldPromptScriptBlock) {
    # Get the script block of the current prompt function, not a reference
    $currentPrompt = Get-Command Prompt -ErrorAction SilentlyContinue
    if ($currentPrompt -and $currentPrompt.ScriptBlock) {
        $Global:ZigstoryOldPromptScriptBlock = $currentPrompt.ScriptBlock
    }
}

if ($null -eq $Global:ZigstoryLastHistoryId) {
    $Global:ZigstoryLastHistoryId = -1
}

function Global:Prompt {
    # Capture status before any PowerShell statement can overwrite $?.
    $commandSucceeded = $?
    $nativeExitCode = Get-Variable LASTEXITCODE -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    $completedDirectory = $PWD.ProviderPath
    # Get history silently - no output
    $lastHistory = Get-History -Count 1 -ErrorAction SilentlyContinue
    
    if ($lastHistory -and $lastHistory.Id -ne $Global:ZigstoryLastHistoryId) {
        $Global:ZigstoryLastHistoryId = $lastHistory.Id
        try {
            $accepted = $Global:ZigstoryAcceptedCommand
            if ($null -ne $accepted -and $accepted.Command -cne $lastHistory.CommandLine) { $accepted = $null }
            if ((Test-ZigstoryHistoryAllowed $lastHistory.CommandLine $accepted) -and
                (ZigstoryShouldRecord $lastHistory.CommandLine)) {
                $duration = [long][Math]::Max(0, $lastHistory.Duration.TotalMilliseconds)
                $exitCode = Get-ZigstoryExitCode $commandSucceeded $nativeExitCode $lastHistory.CommandLine
                $cwd = if ($null -ne $accepted) { $accepted.Directory } else { $Global:ZigstoryPromptDirectory }
                $timestamp = ([DateTimeOffset]$lastHistory.StartExecutionTime).ToUnixTimeSeconds()
                ZigstoryRecordCommand $lastHistory.CommandLine $cwd $exitCode $duration $timestamp
            }
        }
        catch {
            Write-ZigstoryLog -Event 'recording_failed' -Code $_.Exception.GetType().Name
            Write-Warning "zigstory could not record the last command: $($_.Exception.Message)"
        }
    }
    $Global:ZigstoryAcceptedCommand = $null
    $Global:ZigstoryPromptDirectory = $completedDirectory
    try { Complete-ZigstoryRecordings }
    catch {
        Write-ZigstoryLog -Event 'recording_status_failed' -Code $_.Exception.GetType().Name
        Write-Warning "zigstory recording status check failed: $($_.Exception.Message)"
    }

    # Predictions prefer this directory and its repository. PowerShell does not give
    # predictors the current directory. Set ZIGSTORY_PREDICTION_SCOPE=Global to opt out.
    $activePredictor = Get-Variable -Name ZigstoryPredictor -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    if ($null -ne $activePredictor) {
        $activePredictor.SetWorkingDirectory($(if ($env:ZIGSTORY_PREDICTION_SCOPE -ne 'Global') { $completedDirectory }))
    }

    # Invoke the old prompt if it exists, otherwise return simple prompt
    if ($null -ne $Global:ZigstoryOldPromptScriptBlock) {
        & $Global:ZigstoryOldPromptScriptBlock
    } else {
        "PS $PWD> "
    }
}

Write-Host "zigstory enabled!" -ForegroundColor Green

# Load zigstory predictor assembly
# Auto-detect predictor DLL location
$PredictorModuleDir = Join-Path $env:USERPROFILE "Documents\PowerShell\Modules\zigstoryPredictor"
$ModulesDll = Join-Path $PredictorModuleDir "zigstoryPredictor.dll"

# Try modules directory first (installed), then repository (dev)
$possibleDllPaths = @()
if (Test-Path $ModulesDll) {
    $possibleDllPaths += $ModulesDll
} else {
    # Dev mode: check repository
    $ScriptRepoRoot = Split-Path -Parent $PSScriptRoot
    $possibleDllPaths += Join-Path $ScriptRepoRoot "src\predictor\bin\publish\zigstoryPredictor.dll"
    $possibleDllPaths += Join-Path $ScriptRepoRoot "src\predictor\bin\Release\net8.0\zigstoryPredictor.dll"
    $possibleDllPaths += Join-Path $ScriptRepoRoot "src\predictor\bin\Debug\net8.0\zigstoryPredictor.dll"
}

$dllLoaded = $false
foreach ($dllPath in $possibleDllPaths) {
    if (Test-Path $dllPath) {
        try {
            Add-Type -Path $dllPath
            $dllLoaded = $true
            break
        } catch {
            Write-ZigstoryLog -Event 'predictor_load_failed' -Code $_.Exception.GetType().Name
            Write-Warning "Failed to load zigstory predictor from $dllPath"
        }
    }
}

if ($dllLoaded) {
    # Only register if not already registered (prevents error if profile is re-sourced)
    $predictorId = "a8c5e3f1-2b4d-4e9a-8f1c-3d5e7b9a1c2f"
    $existing = Get-PSSubsystem -Kind CommandPredictor | Where-Object { $_.Id -eq $predictorId }

    if (-not $existing) {
        $predictor = [zigstoryPredictor.ZigstoryPredictor]::new()
        [System.Management.Automation.Subsystem.SubsystemManager]::RegisterSubsystem(
            [System.Management.Automation.Subsystem.SubsystemKind]::CommandPredictor,
            $predictor
        )
        # Open the read-only connection off the prompt/input path. Failure is
        # harmless here; a real prediction retries and reports database errors.
        $null = $predictor.WarmUpAsync()
        $Global:ZigstoryPredictor = $predictor
    }

    # Enable predictive IntelliSense
    # IMPORTANT: Use ONLY Plugin to avoid [History] tag showing up
    Set-PSReadLineOption -PredictionSource Plugin -ErrorAction SilentlyContinue
    Set-PSReadLineOption -PredictionViewStyle ListView -ErrorAction SilentlyContinue
    
    Write-Host "Predictive IntelliSense enabled (Plugin mode)" -ForegroundColor Green
} else {
    Write-Host "Warning: zigstory predictor DLL not loaded - history recording only" -ForegroundColor Yellow
}

# ─────────────────────────────────────────────────────────────────────────────
# Interactive History Search (TUI)
# ─────────────────────────────────────────────────────────────────────────────

if (Test-Path $Global:ZigstoryBin) {
    # Create a simple function to launch TUI search
    function Global:Search-ZigstoryHistory {
        # Launch TUI directly
        & $Global:ZigstoryBin search --session $Global:ZigstorySessionId
    }

    # Runs the TUI or fzf and returns the selected command, if any. The selection
    # comes back through a private temporary file instead of the clipboard, so the
    # clipboard and its history are untouched and text copied elsewhere meanwhile
    # is never mistaken for a selection.
    function Global:Invoke-ZigstorySelection {
        param(
            [Parameter(Mandatory)][ValidateSet('search', 'fzf')][string]$Command,
            [string]$Query
        )
        $output = [IO.Path]::GetTempFileName()
        $queryFile = $null
        try {
            # Start-Process joins arguments without quoting them, so quote paths explicitly.
            $arguments = @($Command, '--output', "`"$output`"")
            if ($Command -eq 'search') { $arguments += '--session', $Global:ZigstorySessionId }
            # The typed line may hold secrets, so it travels in a private file too.
            if (-not [string]::IsNullOrWhiteSpace($Query)) {
                $queryFile = [IO.Path]::GetTempFileName()
                [IO.File]::WriteAllText($queryFile, $Query, [Text.UTF8Encoding]::new($false))
                $arguments += '--query-file', "`"$queryFile`""
            }
            $savedLaunch = $env:ZIGSTORY_TUI_LAUNCH_NS
            try {
                if ($Command -eq 'search' -and $env:ZIGSTORY_TUI_PROFILE) {
                    $env:ZIGSTORY_TUI_LAUNCH_NS = [string][decimal]::Truncate(
                        [decimal][Diagnostics.Stopwatch]::GetTimestamp() * 1000000000 / [Diagnostics.Stopwatch]::Frequency)
                }
                # Start-Process -NoNewWindow is more reliable for TUIs from key handlers.
                Start-Process -FilePath $Global:ZigstoryBin -ArgumentList $arguments -Wait -NoNewWindow
            } finally { $env:ZIGSTORY_TUI_LAUNCH_NS = $savedLaunch }
            $selected = [IO.File]::ReadAllText($output)
            if ($selected) { return $selected }
        } finally {
            [IO.File]::Delete($output)
            if ($queryFile) { [IO.File]::Delete($queryFile) }
        }
    }
    
    # Create short alias
    Set-Alias -Name zs -Value Search-ZigstoryHistory -Scope Global
    
    # Bind Ctrl+R to interactive search
    if ((Get-Module PSReadLine) -or (Get-Module -ListAvailable PSReadLine)) {
        Import-Module PSReadLine
        Initialize-ZigstoryHistoryCapture
        Set-PSReadLineKeyHandler -Key "Ctrl+r" -ScriptBlock {
            # Search from what is already typed. A selection replaces the whole
            # (possibly multiline) buffer; cancelling leaves text and cursor alone.
            $line = $null
            $cursor = 0
            [Microsoft.PowerShell.PSConsoleReadLine]::GetBufferState([ref]$line, [ref]$cursor)
            $selected = Invoke-ZigstorySelection 'search' -Query $line
            if ($selected) {
                [Microsoft.PowerShell.PSConsoleReadLine]::Replace(0, $line.Length, $selected)
            }
        }

        # Bind Ctrl+F to fzf search
        Set-PSReadLineKeyHandler -Key "Ctrl+f" -ScriptBlock {
            $selected = Invoke-ZigstorySelection 'fzf'
            if ($selected) {
                [Microsoft.PowerShell.PSConsoleReadLine]::DeleteLine()
                [Microsoft.PowerShell.PSConsoleReadLine]::Insert($selected)
            }
        }
    }

    Write-Host "Type 'zs' or press 'Ctrl+R' for TUI search, 'Ctrl+F' for fzf search" -ForegroundColor Cyan
}

$pendingDirectory = Get-ZigstoryRecordingDirectory
if ([IO.Directory]::Exists($pendingDirectory) -and
    [IO.Directory]::EnumerateFiles($pendingDirectory, '*.json').GetEnumerator().MoveNext()) {
    Write-Warning "zigstory has pending recordings in $pendingDirectory. Inspect any .error files, then run Retry-ZigstoryPendingRecordings to retry safely."
}
