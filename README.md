# Zigstory

> **High-Performance Shell History Manager with AI-Powered Predictions**

`zigstory` is a blazing-fast shell history manager for PowerShell that replaces the default text-file history with a powerful SQLite database. Built in Zig for maximum performance, it provides intelligent command suggestions, full-text search, and rich context tracking.

[![Built with Zig](https://img.shields.io/badge/Built%20with-Zig-orange?logo=zig)](https://ziglang.org/)
[![.NET 8](https://img.shields.io/badge/.NET-8-512BD4?logo=dotnet)](https://dotnet.microsoft.com/)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

## ✨ Features

### 🚀 **Blazing Fast Performance**

- **Indexed queries and cached predictions**, with repeatable local performance gates
- **Immediate asynchronous recording** with WAL mode and durable retry payloads
- **Paged TUI search** with bounded command-string memory and fast cached page seeks
- **Opt-in startup and terminal profiling**, separating host launch cost from application work

### 🧠 **AI-Powered Predictions**

- **Ghost text suggestions** as you type (powered by custom C# `ICommandPredictor`)
- **LRU caching** invalidated after committed events, scores or schema changes
- **Directory-aware ranking** - prefers commands used here, then in this repository
- **Cancellable SQLite queries** avoid finishing obsolete predictions
- **Adaptive prefix queries** favor text indexes for selective prefixes and ranking for broad prefixes
- **Exponentially decayed frecency** with a 30-day half-life and time-invariant score keys
- **Connection pooling** for optimal database performance
- **Background read-only connection warm-up** when the profile registers the predictor

### 🔍 **Interactive Search**

- **Built-in TUI** with trigram-indexed substring search and a final literal LIKE check
- **Virtual scrolling** handles massive histories efficiently
- **Multi-select** commands for piped execution (up to 5 commands)
- **Full-command preview** with exact time, directory, exit code, duration, host and session
- **Filters** by directory, repository, success/failure, time, session and host
- **Permanent deletion** of one execution or every execution of a command
- **Keyboard navigation** (↑/↓ or Ctrl+P/Ctrl+N, Ctrl+K/J for page navigation)
- **fzf integration** for users who prefer external tools
- **Starts from what you typed** - Ctrl+R uses the current command line as its query
- **Prompt insertion** - Ctrl+R/Ctrl+F insert the selection without touching the clipboard
- **Search highlighting** - matched terms highlighted in results

### 📊 **Rich Context Tracking**

- **Execution duration** (millisecond precision)
- **Exit codes** (success/failure tracking)
- **Working directory** (context-aware suggestions)
- **Session IDs** (track command sequences)
- **Timestamps** (full history timeline)

### 🔒 **Production Ready**

- **SQLite WAL mode** for concurrent read/write operations
- **Automatic duplicate detection** during imports
- **SQL injection protection** with parameterized queries
- **Graceful error handling** prevents shell disruption
- **FTS5 trigram index** over distinct command text; short queries scan the catalog

## 🏗️ Architecture

The system uses a **Split-Brain Architecture** optimized for both write and read performance:

```text
┌─────────────────────────────────────────────────────────────┐
│                      PowerShell Session                     │
├─────────────────────────────────────────────────────────────┤
│                                                             │
│  ┌──────────────────┐              ┌──────────────────┐     │
│  │  Write Path      │              │  Read Path       │     │
│  │  (Zig)           │              │  (.NET 8)        │     │
│  │                  │              │                  │     │
│  │  • Async writes  │              │  • LRU cache     │     │
│  │  • Sanitization  │              │  • Conn pooling  │     │
│  │  • Batch insert  │              │  • <5ms queries  │     │
│  └────────┬─────────┘              └────────┬─────────┘     │
│           │                                 │               │
│           └────────────────┬────────────────┘               │
│                            │                                │
│                            ▼                                │
│                  ┌──────────────────┐                       │
│                  │  SQLite (WAL)    │                       │
│                  │  ~/.zigstory/    │                       │
│                  │  history.db      │                       │
│                  └──────────────────┘                       │
└─────────────────────────────────────────────────────────────┘
```

### Components

1. **zigstory.exe** (Zig)
   - Command-line interface for history management
   - High-performance write operations
   - Interactive TUI search interface
   - Import/export utilities

2. **zigstoryPredictor.dll** (.NET 8)
   - PowerShell `ICommandPredictor` implementation
   - Real-time ghost text suggestions
   - Optimized read-only database access
   - Thread-safe connection pooling

3. **SQLite Database**
   - WAL mode for concurrent access
   - FTS5 virtual table for full-text search
   - Optimized indexes for prefix matching
   - Automatic schema migrations

The published predictor uses PowerShell's own `System.Management.Automation`
assembly; it does not bundle a second PowerShell SDK. A clean win-x64 publish is
eight files (about 1.9 MiB including native SQLite). Registration starts optional
connection warm-up on a worker thread. If history is unavailable, warm-up leaves
it untouched and the next prediction retries normally. This removes connection
opening from requests once warm-up has completed; it does not guarantee that the
very first keystroke arrives after warm-up or eliminate remaining .NET JIT cost.
The adaptive query probe now checks up to 1,024 matching rows before choosing the
rank-first plan, avoiding full rank-index walks for moderately selective prefixes.

## 🛠️ Prerequisites

- **OS**: Windows (win32)
- **Shell**: PowerShell 7+
- **Build Tools**:
   - [Zig](https://ziglang.org/) 0.17.1 or a newer 0.17 patch release
  - [.NET 8 SDK](https://dotnet.microsoft.com/)
- **Optional**: [fzf](https://github.com/junegunn/fzf) for fzf-based search

## 📦 Installation

### Automated Installation (Recommended)

The easiest way to install `zigstory` is using the provided installation script. This script handles building the binaries, setting up the PowerShell profile integration, and installing the predictor module.

```powershell
# 1. Clone the repository
git clone https://github.com/yourusername/zigstory.git
cd zigstory

# 2. Fetch the pinned dependencies
just prepare

# 3. Build and install automatically
just install
```

The script will:

- ✅ Build the Zig CLI and C# Predictor
- ✅ Copy binaries to `%APPDATA%\zigstory`
- ✅ Add `zigstory` to your User PATH
- ✅ Install the `zigstoryPredictor` module to your PowerShell Modules directory
- ✅ Add the necessary integration to your PowerShell `$PROFILE`

### Manual Installation

If you prefer to install manually:

1. **Build the Zig CLI**:

   ```powershell
   just prepare
   zig build -Doptimize=fast
   ```

2. **Build the C# Predictor**:

   ```powershell
   dotnet publish src/predictor/zigstoryPredictor.csproj -c Release -r win-x64 --self-contained false -o src/predictor/bin/publish
   ```

3. **Register the module**:
   Copy the contents of `src/predictor/bin/publish` to your PowerShell modules directory (e.g., `Documents\PowerShell\Modules\zigstoryPredictor`).

## ⚙️ Configuration

### 1. Enable Command Tracking

Add to your PowerShell profile (`notepad $PROFILE`):

```powershell
# Adjust path to where you cloned/installed zigstory
$ZigstoryPath = "C:\git\zigstory"

# Source the integration script
. "$ZigstoryPath\scripts\zsprofile.ps1"
```

This enables:

- ✅ Automatic command tracking on every execution
- ✅ Exit code and duration capture
- ✅ Working directory context
- ✅ Async writes (non-blocking prompt)

### 2. Automatic Configuration

The `zsprofile.ps1` script automatically configures:

- ✅ Predictor module loading
- ✅ Ghost text predictions enabled with `Set-PSReadLineOption -PredictionSource Plugin`
- ✅ Prediction view style set to `ListView`
- ✅ Ctrl+R keybinding for TUI search
- ✅ Ctrl+F keybinding for fzf search

The TUI reads the terminal size and draws its first frame without waiting for a
resize event. This avoids a blank alternate screen on terminals that do not emit
an initial resize event, including Windows Terminal configurations.

After updating the TUI binary, rebuild with Zig 0.17 and copy
`zig-out\bin\zigstory.exe` to `%APPDATA%\zigstory\zigstory.exe` if installed there;
the profile integration prefers that installed copy over the development binary.

For an existing installation, use the backup-aware automation instead of
`just install`. Close all other PowerShell sessions and zigstory processes, open
`pwsh -NoProfile` directly (not nested inside a still-running normal shell), and
keep other shells closed until the upgrade finishes:

```powershell
Set-Location C:\git\zigstory
# If needed, build first with Zig 0.17.1 on PATH:
just build-zig
just safe-upgrade
```

`safe-upgrade` uses the already-built Zig executable and **publishes the predictor**
in Release/win-x64 mode to a fresh temporary directory. It requires a .NET SDK 8+
and an existing installed executable and `zsprofile.ps1`; an absent predictor module
is installed automatically. It does not change PATH, your main PowerShell profile,
or import old PSReadLine history. It checks for
active shells/importers, validates the candidate executable and profile syntax,
and loads/registers the staged predictor with a native SQLite smoke check in a
separate NoProfile process. Publishing or staging validation failures leave installed
files untouched. Scoop's SDK is preferred when present; `DOTNET_ROOT` and
`DOTNET_ROOT_X64` are set for the selected publishing process to avoid mixed-runtime
resolution. Otherwise it uses `dotnet.exe` from PATH.

A timestamped backup under `%USERPROFILE%\.zigstory-backups` includes the installed
executable, profile script, **entire predictor module directory**, and **entire**
history directory, including pending payloads and any WAL/SHM files.

The executable is replaced before the script, file hashes are checked, and a
database/JSON smoke check performs any schema migration. The predictor is replaced
as a complete directory, including native/runtime dependencies, so obsolete DLLs
do not survive. Every published file is hash-checked and the installed module is
validated again in a separate process. Publishing times out after 180 seconds;
validation commands time out after 30 seconds.
A failed upgrade returns a nonzero exit status and restores installed files,
the original predictor directory (or its absence), and the original history.
Failed-upgrade history
is moved to a separate `.zigstory.failed-upgrade-*` sibling directory, not mixed
with the restored database. Backups are retained after success or failure.

If a new recording process appears or a restore fails, rollback stops or reports
**ROLLBACK INCOMPLETE/BLOCKED**, rather than claiming success. Close all shells and
inspect the printed backup's `result.txt` and `manifest.json`: they identify the
original destinations and failed-history/predictor locations. For manual recovery, preserve
the current history directory separately, restore the backup's `history`
directory in its place (or leave it absent if `had_history` is false), then restore
`zigstory.exe` and `zsprofile.ps1` to the manifest destinations. Move the current
predictor directory aside and restore the backup's `predictor` directory to the
manifest's `predictor` destination (or leave it absent if `had_predictor` is false).
Failed predictor replacements and, on failure, displaced originals are retained
at the manifest's `failed_predictor`/`previous_predictor` paths when present.
Do not copy old
database files on top of a newer WAL/SHM set. Restart PowerShell after success.
To choose a different backup root, invoke
`pwsh -NoProfile -File .\scripts\safe-upgrade.ps1 -BackupRoot 'D:\zigstory-backups'`;
it must be outside the history, executable, profile and predictor directories.

### Prebuilt release upgrades (no local compiler)

On a development machine, `just release 0.0.0-preview` prepares dependencies,
builds the Windows x64 CLI, publishes the predictor, validates both, and creates
`dist\zigstory-0.0.0-preview-win-x64.zip` plus its `.sha256` sidecar. Choose the
intended release version; existing artifacts are never overwritten.
This is a local release pipeline, not a GitHub Actions workflow.

On the target machine, verify the ZIP's SHA256 against the sidecar obtained from
a trusted source, extract it, then close other shells and use `pwsh -NoProfile`:

```powershell
# Replace with the directory where you extracted the trusted release:
pwsh -NoProfile -File C:\releases\zigstory\scripts\safe-upgrade.ps1 -PackageDirectory C:\releases\zigstory
# From a source checkout, the equivalent is:
just safe-upgrade-package 'C:\releases\zigstory'
```

The package contains executable, hook, upgrade script, complete predictor, README,
license and a per-file SHA256 manifest. The upgrader verifies required files, all checksums and
rejects unlisted files before installation. It uses the same backup/rollback
transaction but skips publishing: **no Zig, Git or .NET SDK is needed on the target**.
PowerShell 7.4+ (x64) is required for the net8.0 predictor; this upgrades an existing
zigstory installation. Hashes detect corruption, not authenticity or publisher
identity; only run bundles from a trusted source. Nothing is uploaded or released
publicly by this command.

For a manual durable-recording upgrade instead, close existing PowerShell sessions and wait for
background imports to finish. From `pwsh -NoProfile`, back up your installed
executable, `zsprofile.ps1`, and the entire `%USERPROFILE%\.zigstory` directory
(including WAL files, while no zigstory process is running). Then:

```powershell
Set-Location C:\git\zigstory
# Build with Zig 0.17.1
zig build -Doptimize=fast
Copy-Item .\zig-out\bin\zigstory.exe "$env:APPDATA\zigstory\zigstory.exe" -Force
$profileScript = Join-Path (Split-Path $PROFILE.CurrentUserCurrentHost) 'zsprofile.ps1'
Copy-Item .\scripts\zsprofile.ps1 $profileScript -Force
```

Open a normal PowerShell session afterward. Install the executable **before** the
script: the updated hook requires `import --consume`. Schema version 3 normalizes
commands/directories and replaces fixed ranks with decay keys; older schema-2
binaries cannot open it. Restore
the database backup as well as the old executable if rolling back. This update
does not change predictor DLLs.

**Note:** If you prefer inline view instead of list view, add this to your profile after sourcing `zsprofile.ps1`:

```powershell
Set-PSReadLineOption -PredictionViewStyle InlineView
```

## 📖 Usage

### Quick Start

```powershell
# Import your existing PowerShell history
zigstory import

# Search your history interactively
zigstory search

# List recent commands
zigstory list 10

# Use fzf for search (requires fzf installed)
zigstory fzf
```

### Commands

#### `zigstory add`

Add a command to history (typically called by the shell hook).

```powershell
zigstory add --cmd "git status" --cwd "C:\projects" --exit 0 --duration 125
```

**Options:**

- `-c, --cmd <TEXT>` - Command text (required)
- `-w, --cwd <PATH>` - Working directory (required)
- `-e, --exit <CODE>` - Exit code (default: 0)
- `-d, --duration <MS>` - Execution duration in milliseconds (default: 0)

#### `zigstory search`

Launch the interactive TUI search interface.

**Features:**

- Real-time substring search as you type
- Paged results with full match counts and no fixed result limit
- Reusable result memory and coalesced queued edits
- Directory filtering that applies to browsing and survives clearing the query
- Unicode-aware backspace removes complete graphemes, including combined emoji
- Colons within search queries remain literal, so Windows paths are searchable
- Multi-select support (up to 5 commands)
- Keyboard navigation (↑/↓ or Ctrl+P/Ctrl+N, Page Up/Down, Ctrl+K/J)
- Selected command copied to clipboard when run directly
- Indexed timestamp ordering for recent-history browsing

**Options:**

- `-o, --output <PATH>` - Write the selected command to this file instead of
  printing and copying it. The file is left empty when the search is cancelled.
  The Ctrl+R and Ctrl+F integrations use a private temporary file this way, so the
  clipboard and its history are never touched.
- `--query-file <PATH>` - Start with the text in this file as the query (at most
  4 KiB). Ctrl+R passes the current command line this way rather than as a visible
  process argument.
- `--session <ID>` - The session that the Ctrl+E filter restricts results to.

**Keybindings:**

- Type to filter results in real-time (case-insensitive); letters always edit the query
- `:q` enters quit-command mode only when the search query is empty

### ⌨️ Keyboard Shortcuts

| Key | Action |
|-----|--------|
| **F2** | **Toggle predictive IntelliSense on/off** (Ghost text/ListView) |
| **Right Arrow** | Accept current prediction suggestion |
| **Ctrl+F** (in terminal) | Open fzf search (requires fzf) |
| **Ctrl+R** | Open Interactive TUI search, starting from the current command line |
| **Tab** (in TUI) | Preview the full command and its details; Tab or Esc closes it |
| **Ctrl+F** (in TUI) | Cycle global / current directory / repository |
| **Ctrl+S** (in TUI) | Cycle any / succeeded / failed |
| **Ctrl+T** (in TUI) | Cycle any time / last 24 hours / 7 days / 30 days |
| **Ctrl+E** (in TUI) | Only this shell session (when opened with Ctrl+R or `zs`) |
| **Ctrl+O** (in TUI) | Only this host |
| **Ctrl+D** (in TUI) | Delete permanently: `e` this execution, `a` all of this command |
| **↑/↓** or **Ctrl+P/Ctrl+N** (in TUI)| Navigate search results |
| **Enter** (in TUI) | Accept selection (Ctrl+R replaces the command line with it) |
| **Ctrl+C** (in TUI) | Close search without selection |
| **Esc** (in TUI) | Clear query; close when the query is empty |

Closing the Ctrl+R search without a selection leaves the command line and cursor as
they were. Filters combine, and search results show each command's latest execution
that passes them. A repository is the closest directory at or above the current one
that contains `.git`, with everything below it. Commands with an unknown exit code
count as neither succeeded nor failed.

#### `zigstory delete`

Permanently delete executions, for example a command that contained a secret.

```powershell
zigstory list 10                      # Shows execution IDs
zigstory delete --id 1234             # Dry run: shows what would be deleted
zigstory delete --id 1234 --yes       # Deletes that execution
zigstory delete --id 1234 --all --yes # Deletes every execution of the same command
```

There is no undo. Counts, predictions and the search index are updated in the same
transaction, and freed database content is overwritten. Copies outside the database
are **not** removed: PSReadLine's history file (from which `zigstory import` can add
the command again), failed recordings in `.zigstory\pending`, and upgrade backups.

### Directory-aware predictions

Suggestions prefer commands used in the current directory, then elsewhere in the
same repository, then everything else; each group keeps its usual order. To rank
only by overall use, set `$env:ZIGSTORY_PREDICTION_SCOPE = 'Global'` in your profile.
This needs both the updated `zsprofile.ps1` and the updated predictor.

#### `zigstory fzf`

Launch fzf-based search (requires fzf installed). Accepts the same
`-o, --output <PATH>` option as `search`.

```powershell
zigstory fzf
```

#### `zigstory import`

Import existing PowerShell history.

```powershell
# Import from default PowerShell history location
zigstory import

# Import a JSON batch
zigstory import --file "C:\history.json"
```

**Features:**

- Safe to run again: PSReadLine history is reconciled with what is already stored
- Multi-line commands are rebuilt the way PSReadLine reads its own file
- Progress tracking during import
- Handles large history files (10,000+ commands)
- Estimates timestamps for PSReadLine history; JSON batches can supply execution time

PSReadLine's file has no timestamps, so its entries are matched by command text:
when history already holds N copies of a command, from an earlier import or from
live recording, the first N occurrences in the file count as already imported.
Repeating an import therefore adds nothing, while commands from sessions that were
not recorded (for example Windows PowerShell 5.1, which shares the file) are still
added. Duplicates created by earlier versions are not removed. Lines ending in a
backtick continue on the next line, as in PSReadLine.

Single-command recording and both import paths update history, command statistics,
and decayed command scores in one transaction. JSON imports require a nonempty `cmd`;
`cwd`, `exit_code`, and `duration_ms` default to the current directory, 0, and 0.
Malformed or out-of-range fields reject the batch rather than skipping entries.
Optional `timestamp` (Unix seconds), `session_id`, `hostname`, and `event_id` retain
recorded execution metadata. Without them, the existing import-time/default
behavior is preserved. Durations and timestamps must be nonnegative. Reimporting
an `event_id` is a no-op for history, frequency, and score; JSON without event IDs
continues allowing repeated imports.

### Diagnostic logging

CLI/TUI, PowerShell hooks and the predictor write local JSON-lines logs under
`%USERPROFILE%\.zigstory\logs`: `cli.log`, `powershell.log`, and `predictor.log`.
The default level is **Error**. Each component rotates at 1 MiB and retains one
previous file (`.log.1`); process locks serialize concurrent writes. Files are
created only when an enabled event occurs, not for successful commands.
Logs contain timestamps, component/severity, static event identifiers/templates
and error codes, never command text, input prefixes, history rows or exception
messages. Logging failures remain visible on stderr/PowerShell warnings or the
predictor's Trace error listener; they do not prevent recording.

Set environment variables before starting the application or in your profile:

```powershell
$env:ZIGSTORY_LOG_LEVEL = 'Error' # Error (default), Warning, Info, Debug, Off
# Optional custom location:
$env:ZIGSTORY_LOG_DIR = 'C:\local-logs\zigstory'
```

Level names are case insensitive. Invalid levels report a diagnostic and use Error.
Existing recording `.error` files remain independent recovery diagnostics.
`just safe-upgrade` updates all logging components: executable, hook and freshly
published predictor DLLs.

### Recording recovery

The hook immediately writes one JSON event to `%USERPROFILE%\.zigstory\pending`.
When the current predictor/helper DLL is available, a .NET worker starts its
importer without blocking the prompt on `Process.Start`; there is still one
importer per event, with no `cmd.exe`, timer, batching, or persistent writer.
Recording-only installations without that helper retain the direct launch path.
Normal PowerShell exit waits up to ten seconds for pending process launches, not
for imports to finish. Abrupt termination (or a launch timeout) leaves durable
payloads for explicit retry. Executable, environment and working directory are
snapshotted at submission so later commands cannot change a queued import's
destination. Successful
imports delete their own payload, even if the shell exits. Failures retain the
payload and a neighboring `.error` diagnostic; the next prompt reports failed
children, and a new session warns about outstanding payloads.

Worker launch failures retain their payload and `.error` diagnostic; failures
reported by the Zig importer preserve its own more specific diagnostic. Worker
logs contain static identifiers and error codes, never process output or command
text. Completing operations are checked on subsequent prompts; re-sourcing the
profile handles both direct and worker-launched operations.

After resolving a missing executable, database lock, or other reported issue:

```powershell
Retry-ZigstoryPendingRecordings
```

Only explicitly requested retries are launched. Events are idempotent even if the
database committed but file cleanup failed. Manual recovery is also available:

```powershell
zigstory import --file "C:\path\event.json" --consume
```

`--consume` requires event IDs and deletes the source only after a successful
transaction. It preserves failed input and writes `<file>.error`. Ordinary JSON
imports never delete the source. Pending payloads contain command text: keep them
private and remove obsolete ones only after inspecting the failure.

PSReadLine captures the directory when a command is accepted, without replacing
an existing history-filtering decision. The prompt records the history entry's
start time, a shell-wide session ID, and a 64-bit duration. Successful commands
record exit 0; failed simple native invocations retain their exit code.
PowerShell/compound/dynamic failures use status 1 when an exact native code cannot
be identified. A stale `$LASTEXITCODE` is never assigned to a successful cmdlet.
Without PSReadLine, directory capture falls back to the preceding prompt's
directory; noninteractive commands without a subsequent prompt are not recorded.

Commands that PSReadLine keeps out of its own history file are not recorded either.
By default that covers lines that look like they contain secrets (for example
`password`, `token`, `apikey`, or `secret`), and it respects any custom
`AddToHistoryHandler` installed before `zsprofile.ps1` is loaded: returning
`MemoryOnly` or `$false` keeps a command out of zigstory as well.

### Secret redaction

Recognizable secrets in all other commands are replaced with `<REDACTED>` before
anything is written: the pending payload, the database and its search index. This
covers live recording, `zigstory add`, and both kinds of import.

```powershell
curl -H "Authorization: Bearer abc123" https://api.example.com
# stored as: curl -H "Authorization: Bearer <REDACTED>" https://api.example.com
```

Redacted: values given to names ending in `password`, `pwd`, `passphrase`,
`secret`, `token`, or an API, access or account key (as options, assignments, JSON,
headers, query or connection strings); `Authorization` headers; URL and `curl -u`
passwords; `ConvertTo-SecureString` literals; PEM private keys; and common GitHub,
GitLab, AWS, Google, Slack, Stripe, npm, PyPI, SendGrid, Hugging Face,
DigitalOcean, `sk-` and JSON Web Token formats. Variables such as
`$env:API_TOKEN`, subexpressions and `<placeholders>` are kept.

A redacted command cannot run as stored. Search still finds it, so replace
`<REDACTED>` before running it; predictions never suggest it.

```powershell
$env:ZIGSTORY_REDACT_PREFIXES = 'corp_;acme-'  # Also redact tokens starting with these
$env:ZIGSTORY_REDACTION = 'Off'                # Store commands unchanged
```

Set these in your profile. A prefix needs at least three letters, digits, `_` or `-`,
and matches when eight or more such characters follow.

Redaction recognizes patterns, so it is not a guarantee: a secret passed as a plain
argument (`login me hunter2`) or a short option (`mysql -phunter2`) is not detected.
It does not change PSReadLine's own history file.

#### `zigstory redact`

Commands stored before redaction existed, or while it was off, are changed only
when you ask:

```powershell
zigstory redact                           # Lists matches; the secrets are not shown
zigstory redact --id 1234 --id 1250 --yes # Redacts those commands
zigstory redact --all --yes               # Redacts every match
```

Each match shows an execution ID and the command as it would be stored. An ID covers
every execution of that command. All executions are kept, and commands that become
identical are merged. There is no undo: use `zigstory delete` to remove a command
entirely. The database file is then rewritten so that old text does not remain in
unused space; if another program prevents that, the command says so.

Redacting history does not make an exposed secret safe again, so replace it. Copies
in PSReadLine's history file, `.zigstory\pending` and upgrade backups stay.

### Local performance profiling

```powershell
zig build -Doptimize=fast
zig build profile-tools -Doptimize=fast
dotnet run --project tests\predictor\PredictorRegressionTests.csproj -c Release -- --profile "$env:USERPROFILE\.zigstory\history.db" "$PWD\zig-out\bin\zigstory.exe" "$PWD\zig-out\bin\zigstory-tui-profile.exe"
```

The profiler makes a consistent read-only backup and migrates only the disposable
copy. It prints counts and aggregate CLI/prediction timings, plus TUI paging arena
usage and sampled process working set, including headless rendering on a
160-column/240-row stress viewport; no commands or prefixes are printed. CLI
timings include process startup and empty-directory metrics with warm OS caches.
The report separately measures a help-only process, an empty native-process
baseline (launch/wall/CPU time), and internal runtime, environment, database,
query and shutdown phases using the startup profiler.
TUI measurements exercise real search/browsing and rendering code using a discard
sink; terminal I/O, the input thread, and interactive first-frame latency are excluded.

Run repeatable synthetic correctness/performance gates with:

```powershell
just performance
```

This builds the CLI, four profiling tools and the Windows input-shutdown probe,
then checks a private 100,000-row fixture. The project uses **local validation, not GitHub Actions**; see
[`tests\README.md`](tests/README.md) for thresholds and limitations.

The pinned libvaxis revision wakes its own Windows input reader on shutdown, so
exit does not depend on another key event or a terminal status response. `just performance` checks idle-reader and full-queue shutdown in an
isolated console; see [`docs/vaxis-windows-stop.md`](docs/vaxis-windows-stop.md).

Substring searches materialize deduplicated IDs in a SQLite TEMP table once per
query or detected database change. Indexed page seeks avoid repeating grouping
and deep OFFSET scans; command strings remain page-bounded, but TEMP storage grows
with match count. Schema 3 stores latest event links in the catalog, uses trigram
candidates with a final literal check, and preserves directory-scoped latest links.
The schema-2 aggregate previously took about 32 ms on the 100k/25k fixture;
the integrated schema-3 path measured about 5.7 ms, with ~0.05 ms deep pages.
Headless rendering also uses bulk fills, skips unchanged frames, and truncates and
highlights complete Unicode graphemes using terminal-cell widths.

Startup profiling found roughly 3 ms inside the instrumented phases versus
143-172 ms for full processes in one run. Even an empty native executable took
163 ms median on that host (65 ms in process creation, 31 ms process CPU).
Host launch/loading/scheduling cost remains; the baseline does not identify a
specific OS/security component or justify changing security settings.
Immediate recording is unchanged; no batching or persistent writer is introduced.
New PSReadLine imports now preserve oldest-to-newest chronology; existing imported
timestamps are not rewritten. Schema 3 does change persistent storage; keep the
complete pre-upgrade database backup when rolling back to a schema-2 executable.

For this upgrade, rebuild the Zig executable and use `just safe-upgrade` from a
quiet `pwsh -NoProfile` session. The recipe publishes and replaces the predictor
alongside the executable and hook. Restart PowerShell after deployment.

### Actual terminal first-frame and I/O measurements

Run `just terminal-profile` directly in Windows Terminal or WezTerm. Search and
scroll, then cancel with Ctrl+C to print aggregate first-frame, negotiation,
render/flush and input-to-frame timings. Input/output must not be redirected.
The temporary report is removed afterward; no command or history text is stored.

To measure the actual Ctrl+R launch path after deploying the updated hook:

```powershell
$env:ZIGSTORY_TUI_PROFILE = Join-Path $env:TEMP 'zigstory-terminal.json'
# Press Ctrl+R, interact, then cancel.
Get-Content -LiteralPath $env:ZIGSTORY_TUI_PROFILE -Raw | ConvertFrom-Json
Remove-Item -LiteralPath $env:ZIGSTORY_TUI_PROFILE
Remove-Item Env:\ZIGSTORY_TUI_PROFILE
```

The hook stamps process launch with the monotonic Windows clock only when profiling
is enabled. Reports include actual terminal writes/flush, not physical key latency,
clipboard setup before launch, GPU composition or when pixels become visible.
An isolated Windows ConPTY regression exercises real console input/output and
first-frame reporting without touching user history. It is not a measurement of
Windows Terminal/WezTerm display composition.

#### `zigstory perf`

Display duration and success-rate metrics for a directory. JSON is written to
stdout with complete, correctly escaped commands, including multiline text.

```powershell
zigstory perf --cwd "C:\repo" --format json | ConvertFrom-Json
```

#### `zigstory list`

List recent commands from history.

```powershell
# Show last 5 commands (default)
zigstory list

# Show last 20 commands
zigstory list 20
```

#### `zigstory stats`

Display usage statistics and insights with text bar charts.

```powershell
zigstory stats
```

**Output:**

- **Overview**: Total commands, unique commands, history span
- **Top Commands**: Most used commands ranked by frequency with last used time
- **Success Rate**: Percentage of commands that succeeded (exit_code = 0)
- **Activity**: Usage by local hour of day (bar chart)
- **Directories**: Top 5 working directories by command count

`stats` and `list` write UTF-8 to stdout, so they can be piped or redirected. On a
console, they switch it to UTF-8 while printing and restore the previous code page,
so bars and non-ASCII commands display correctly. `perf --format json` escapes
non-ASCII characters, so it parses correctly whatever encoding the reader assumes.

#### `zigstory recalc-rank`

Compatibility alias for explicit catalog and search-index repair. Scores decay
without periodically rewriting event rows.

```powershell
zigstory recalc-rank
```

**Features:**

- Rebuilds lifetime counts, success counts, latest event links and directory locations
- Recomputes log-space scores from execution timestamps and validates trigram FTS
- Keeps stable event/command identities, including gaps in history IDs
- Uses `sum(2 ** ((execution_timestamp - now) / (30 * 86400)))`; the stored log key
  omits the common current-time term, so ranking needs no timer or daily rewrite

#### `zigstory maintenance`

Repair catalog metadata, rebuild/validate trigram FTS, then run SQLite's `PRAGMA optimize`. Normal
startup checks the schema version rather than scanning history or retrying ALTERs.
Existing databases receive a transactional, one-time migration; newer unsupported
schema versions are rejected without downgrading.

```powershell
zigstory maintenance
```

FTS triggers maintain distinct command inserts, text edits and deletes. Score and
count updates do not rewrite FTS entries. Direct event-table edits require explicit
repair; `recalc-rank` invokes the same operation. The `history` compatibility view
is read-only and no longer exposes obsolete per-event rank/hash columns.
PowerShell recording remains immediate, without a new batching delay.

#### `zigstory help`

Display comprehensive help documentation.

```powershell
zigstory help
# or
zigstory --help
```

## 🎯 Performance Benchmarks

Representative local ReleaseFast measurements, not universal latency promises:

| Measurement | Result |
| --- | --- |
| 100k events / 25k distinct substring matches, schema-3 initial median | ~5.7 ms |
| Cached deep-page median | ~0.05 ms |
| Result-string arena on that fixture | 39,556 bytes |
| Actual 100x30 ConPTY first-frame tty render/flush | ~0.23 ms |
| Launch-to-first-frame in that ConPTY sample | ~127 ms |

ConPTY is an isolated Windows console test, not a visible terminal benchmark.
Use `just performance` and `just terminal-profile` on your machine for current
results. Earlier insert/startup claims did not consistently include process
launch or terminal I/O and have been replaced with scoped measurements.

## 🗺️ Roadmap

See [docs/plan.md](docs/plan.md) for the detailed development roadmap.

- [x] **Phase 1**: Core Database & CLI ✅
- [x] **Phase 2**: Write Path & Shell Integration ✅
- [x] **Phase 3**: High-Performance Predictor ✅
- [x] **Phase 4**: TUI Search Implementation ✅
- [x] **Phase 5**: Frecency Ranking & Advanced Stats (initial feature set complete)

### Current Status

**Phase 4 Complete** - The TUI search interface is fully functional with:

- ✅ Real-time substring search
- ✅ Virtual scrolling for large datasets
- ✅ Keyboard navigation with vim-style bindings
- ✅ Clipboard integration
- ✅ Performance targets met

**Schema 3 integration** - Normalized storage, trigram searches and exponential
decay are implemented; deployment must use a quiet backup-aware upgrade:

- ✅ **Frecency Algorithm**: Hybrid frequency/recency scoring implemented
- ✅ **Real-time Ranking**: Ranks calculated on every command execution
- ✅ **Explicit Repair**: `zigstory recalc-rank` compatibility alias for catalog repair
- ✅ **Detailed Stats**: `zigstory stats` command with local-time text bar charts
- ✅ **fzf Integration**: `zigstory fzf` command with Ctrl+F binding
- ✅ **Performance**: Local correctness, latency and memory regression gates
- ✅ **Predictor Integration**: Rank-based sorting with committed-write cache invalidation
- ✅ **Directory Filtering**: Context-aware browsing and search in TUI

## 🤝 Contributing

Contributions are welcome! Please feel free to submit a Pull Request.

### Development Setup

```powershell
# Clone the repository
git clone https://github.com/yourusername/zigstory.git
cd zigstory

# Build in debug mode
zig build

# Run tests
zig build test

# Build predictor in debug mode
dotnet build src/predictor/zigstoryPredictor.csproj
```

### Code Style

- **Zig**: Follow standard Zig formatting (`zig fmt`)
- **C#**: Follow .NET conventions
- **No hidden allocations** in Zig code
- **Always handle errors** with `try` or `catch`
- **Prefer `GeneralPurposeAllocator`** for debug builds

## 📊 Database Schema

Schema 3 stores exact command text and paths once. Events retain original row/event
IDs and all execution metadata. Migration from versions 0/1/2 is transactional.

```sql
CREATE TABLE commands (
    id INTEGER PRIMARY KEY,
    cmd TEXT NOT NULL UNIQUE COLLATE BINARY,
    frequency INTEGER NOT NULL,
    success_count INTEGER NOT NULL,
    last_used INTEGER,
    latest_history_id INTEGER,
    score_key REAL NOT NULL
);
CREATE TABLE directories (id INTEGER PRIMARY KEY, cwd TEXT NOT NULL UNIQUE COLLATE BINARY);
CREATE TABLE history_events (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    command_id INTEGER NOT NULL REFERENCES commands(id),
    directory_id INTEGER NOT NULL REFERENCES directories(id),
    exit_code INTEGER,
    duration_ms INTEGER,
    session_id TEXT,
    hostname TEXT,
    timestamp INTEGER,
    event_id TEXT
);
CREATE UNIQUE INDEX idx_events_event ON history_events(event_id);
CREATE INDEX idx_events_time ON history_events(timestamp DESC,id DESC);
CREATE INDEX idx_events_directory_time ON history_events(directory_id,timestamp DESC,id DESC);
CREATE INDEX idx_commands_prefix ON commands(cmd COLLATE NOCASE);
CREATE INDEX idx_commands_score ON commands(score_key DESC,last_used DESC,latest_history_id DESC);
CREATE TABLE command_locations (
    command_id INTEGER NOT NULL REFERENCES commands(id),
    directory_id INTEGER NOT NULL REFERENCES directories(id),
    last_used INTEGER, latest_history_id INTEGER NOT NULL,
    PRIMARY KEY(command_id,directory_id)
) WITHOUT ROWID;
CREATE VIRTUAL TABLE commands_fts USING fts5(cmd, content='commands', content_rowid='id', tokenize='trigram');
-- A read-only history view joins events to commands/directories for compatible reads.
```

`catalog_metadata` records layout/ranking versions and half-life; incompatible
metadata is refused. See [the catalog design](docs/catalog-prototype.md) for details.

**Database Location:** `%USERPROFILE%\.zigstory\history.db`

## 🐛 Troubleshooting

### Predictor not showing suggestions

1. Verify the module is loaded:

   ```powershell
   Get-Module zigstoryPredictor
   ```

2. Check prediction source:

   ```powershell
   Get-PSReadLineOption | Select-Object PredictionSource
   ```

3. Ensure database has entries:

   ```powershell
   zigstory list 5
   ```

### TUI not launching

1. Verify binary exists:

   ```powershell
   Test-Path "C:\git\zigstory\zig-out\bin\zigstory.exe"
   ```

2. Check database location:

   ```powershell
   Test-Path "$env:USERPROFILE\.zigstory\history.db"
   ```

3. Run with verbose output:

   ```powershell
   zigstory search
   ```

### Import not finding history

PowerShell history location varies by version. Check:

```powershell
(Get-PSReadlineOption).HistorySavePath
```

## 📄 License

MIT License. See [LICENSE](LICENSE) for details.

## 🙏 Acknowledgments

- [Zig](https://ziglang.org/) - Amazing systems programming language
- [libvaxis](https://github.com/rockorager/libvaxis) - Excellent TUI library
- [SQLite](https://www.sqlite.org/) - Rock-solid embedded database
- [PSReadLine](https://github.com/PowerShell/PSReadLine) - PowerShell readline implementation
- [fzf](https://github.com/junegunn/fzf) - Blazing fast fuzzy finder

## 📞 Support

- **Issues**: [GitHub Issues](https://github.com/yourusername/zigstory/issues)
- **Discussions**: [GitHub Discussions](https://github.com/yourusername/zigstory/discussions)
- **Documentation**: [docs/](docs/)

---

**Made with ❤️ and Zig**
