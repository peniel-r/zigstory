# zigstory — Functional Tests

This folder contains the PowerShell 7 functional, JSON, recording, asynchronous
recording, fzf, safe-upgrade and logging regression suites. The runner executes all seven;
Zig core/TUI and predictor tests run separately.

The runner also runs `async_recording_regressions.ps1`: it publishes a fresh helper
to a private fixture, loads it only in child shells, and checks worker imports,
launch failures, retry, preserved importer diagnostics, mixed direct/worker
tracking, exit-drain registration and a real shell exiting immediately after
submission. It measures the warm PowerShell recording helper including JSON and
payload writing, but excludes user prompt rendering.

## Prerequisites

| Tool | Minimum Version |
|------|----------------|
| Zig | 0.17.1 |
| PowerShell | 7.4 (predictor upgrade validation requires .NET 8+) |
| .NET SDK | 8.0 |
| sqlite3 (optional) | any | ← enables T20 DB-introspection tests |

## Running

```powershell
# From the repository root — build + run all tests
just prepare
pwsh -NoProfile -File tests/run_tests.ps1

# Skip rebuild (use existing zig-out\bin\zigstory.exe)
pwsh -NoProfile -File tests/run_tests.ps1 -SkipBuild

# Show stdout/stderr for every command under test
pwsh -NoProfile -File tests/run_tests.ps1 -Verbose

# Keep the temporary test database after the run (for inspection)
pwsh -NoProfile -File tests/run_tests.ps1 -KeepDb
```

## Test Groups

Core and TUI regressions run with Zig 0.17:

```powershell
zig build test
zig build test-core
zig build test-tui
zig build test -Doptimize=fast

# After building the executable
pwsh -NoProfile -File tests\json_regressions.ps1
pwsh -NoProfile -File tests\recording_regressions.ps1
```

Core tests check index selection, atomic recording/imports, validation, recency,
statistics repair, and rank recalculation with sparse IDs. TUI tests cover startup
resource ownership/first-frame rendering, more than 50,000 matches, directory
filtering, queued edits, page navigation, large viewports, and bounded result
memory. JSON regressions exercise the actual PowerShell recording serializer and
CLI output, including long, quoted, multiline, and Unicode commands. They extract
the recording helpers and mock process launch without installing hooks.
Core regressions also cover legacy-schema migration, atomic rollback, future
schema rejection, bounded startup page reads, FTS maintenance, and metadata-only
updates. TUI regressions include Unicode grapheme deletion and Windows-path
colons, cell-aware truncation/highlighting, unchanged-event redraw suppression,
deterministic latest-row deduplication, independent search caches, and cache
invalidation after same-connection and external writes (including read-only main
connections). Core tests also verify PSReadLine import chronology, multi-line
(backtick-continued) entries, idempotent re-imports that skip commands already
recorded live, `search`/`fzf --output` parsing and writing, and UTF-8-safe report
truncation; TUI tests cover status text with long queries and selections.
JSON regressions exercise the explicit maintenance command, ASCII-escaped `perf`
JSON, and UTF-8 `stats`/`list` reports on stdout with local-time hourly buckets.
Metadata filters, deletion (including that deleted text is gone from the database and
WAL files), previews and initial queries are covered by Core and TUI tests; the
`--schema3-check` predictor suite covers directory and repository ranking.
Recording tests run real asynchronous importers against isolated history, covering
launch, import, database-startup and post-commit cleanup failures,
retry/deduplication, shell exit before import completes, 64-bit duration,
history-filter preservation, and prompt status/directory/time. They also verify
that commands PSReadLine keeps out of its history file are not recorded, and that
Ctrl+R/Ctrl+F selections arrive through a private file without clipboard access.
They extract helper functions without loading the complete profile or predictor.

`pwsh -NoProfile -File tests\upgrade_regressions.ps1` exercises safe upgrades on
isolated installations with real executable/database validation. It publishes the
real predictor once and validates loading, registration and native SQLite in
separate NoProfile processes, then reuses that publish for the isolated cases.
It requires the .NET SDK and may restore the project's existing dependencies.
It covers
backups, replacement failure, post-migration failure, exact database restoration,
pending payloads, WAL separation, no prior history, busy-shell refusal, blocked or
incomplete rollback, and invalid source profiles. Predictor cases cover complete
module backups, stale-file removal, fresh installation, publishing/staging failures,
partial replacement, installed-module validation failure, native dependency
restoration, absence-preserving rollback, predictor restore failure, manifest
destinations and temporary-directory cleanup. Process inventory and injected
failures are mocked; no installed files or real user history are changed. This
suite also runs through `tests\run_tests.ps1`.

`tests\logging_regressions.ps1` verifies CLI/PowerShell default Error filtering,
case-insensitive overrides, Off, one-MiB rotation, private argument handling and
visible log-write failures in isolated directories. Predictor regressions verify
its default filtering, rotation and persistent database-error diagnostics.

For aggregate profiling of a real local history, without printing command text:

```powershell
zig build -Doptimize=fast
zig build profile-tools -Doptimize=fast
dotnet run --project tests\predictor\PredictorRegressionTests.csproj -c Release -- --profile "$env:USERPROFILE\.zigstory\history.db" "$PWD\zig-out\bin\zigstory.exe" "$PWD\zig-out\bin\zigstory-tui-profile.exe"
```

The profiler opens the source read-only and uses SQLite backup to include committed
WAL data, then migrates/profiles/deletes its temporary snapshot. It measures full
CLI process startup plus an empty-directory query, prediction requests on
internally sampled prefixes, and actual TUI search/browsing pages. It reports
median/p95 times and first/second-half result-arena peaks to expose memory growth.
It separately reports help-only process overhead and 21-sample internal runtime,
environment, database, query and shutdown timings using `zigstory-startup-profile`.
The TUI profiler also runs real rendering on a headless 160x240 stress viewport
with output discarded, alternates narrow/broad substring searches and browsing,
and reports frame-arena capacity and render timings.
Sampled process memory excludes terminal I/O and the input thread; interactive
first-frame latency is not measured.

Predictor regressions use an isolated .NET console harness without additional
test-framework packages:

```powershell
dotnet run --project tests\predictor\PredictorRegressionTests.csproj -c Release
# Optional 100,000-row warm query benchmark (median of 21 runs)
dotnet run --project tests\predictor\PredictorRegressionTests.csproj -c Release -- --benchmark

# Isolated per-event launch benchmark: submission, actual launch, full import,
# and direct Process.Start blocking (21 warm samples; no user history touched).
dotnet run --project tests\predictor\PredictorRegressionTests.csproj -c Release -- --recording-benchmark "$PWD\zig-out\bin\zigstory.exe"
```

These check cache freshness after committed writes/rank changes, stable suggestion
ownership, literal wildcard/path handling, concurrent callers, in-flight SQLite
    cancellation, error diagnostics, and that disposing the predictor releases the
database file. All databases are temporary; no profile is loaded or installed.

## Performance gates

```powershell
just performance
```

Requires Zig 0.17.1, .NET SDK 8+ and prepared dependencies (`just prepare`).
The recipe builds ReleaseFast CLI/profile tools and runs temporary synthetic
100,000-row fixtures. No installed files, profile or user history are modified.

| Budget | Limit |
| --- | --- |
| Full CLI startup plus empty metrics p95 | < 1,000 ms |
| New-connection / cached prediction p95 | < 50 / 10 ms |
| Prediction after background connection warm-up p95 | < 50 ms |
| Headless 160x240 frame p95 | < 50 ms |
| Loaded TUI rows / result-arena capacity | <= 237 / < 1 MiB |
| Second-half result-arena peak | <= first-half peak |
| Sampled TUI process working set | < 128 MiB |
| Broad substring initial / deep-page p95 | < 100 / 10 ms |
| SQLite synthetic fixture/cache memory peak | < 64 MiB |

`zigstory-search-benchmark` checks 25,000 distinct matches across 100,000 rows,
including nonmonotonic timestamps, and measures 21 initial/deep/next-page samples.
Result-string arenas are bounded independently of SQLite TEMP ID storage.
Budgets use warm OS caches and generous regression thresholds, not universal
latency promises. Process-memory sampling may miss transient peaks.

The project does not use GitHub Actions; run the documented checks locally. The profiler now includes an empty native
executable's process-creation/wall/CPU times to distinguish host startup overhead.

Windows `just performance` also checks an idle input reader and a producer blocked
on a full event queue; see `docs\vaxis-windows-stop.md`. The added probe is a console correctness check,
not a terminal-latency benchmark.

## Terminal and release checks

```powershell
# Actual Windows console I/O in an isolated 100x30 ConPTY:
dotnet run --project tests\predictor\PredictorRegressionTests.csproj -c Release -- --terminal-check "$PWD\zig-out\bin\zigstory.exe"

# Interactive measurement in the real current terminal:
just terminal-profile
```

ConPTY checks launch the actual CLI with private history, verify first-frame
timings and real output, type a query, and cancel without selecting a command.
They then select a command with Enter and verify it is written to a `--output`
file (replacing stale contents, with a space in the path), and run `stats` on
code pages 437 and 65001 to verify UTF-8 text and bars render and the console
code page is restored. The last scenario starts a real PowerShell prompt with the
profile loaded, presses Ctrl+R on a partly typed line, and verifies that Enter
replaces the line and that cancelling keeps its text and cursor.
An attached helper opens read/write console handles explicitly so a redirected
test runner's handles cannot leak into the TUI. Reports contain aggregate timings
only. This covers the Windows console path, not display composition or physical
key latency in Windows Terminal/WezTerm. The interactive recipe rejects redirected
I/O and removes its temporary report on exit.

Upgrade regressions also build/extract a real ZIP with a per-file manifest and
SHA256 sidecar, deploy it while publishing is deliberately forbidden, and verify
corrupt bundles fail before installation. `just release <version>` exercises the
complete local dependency/build/publish/package pipeline; outputs go to ignored
`dist`. No hosted workflow, installed files or public GitHub release is involved.

| ID | Area | What is tested |
|----|------|----------------|
| T01 | `help` | No-args, `--help`, `-h` — output structure |
| T02 | `add` | Single inserts with long and short flags |
| T03 | `add` validation | Missing required args produce an error |
| T04 | `import --file` | JSON batch import, count reporting, idempotency |
| T05 | `import` (auto) | Auto-locate PSReadline history file |
| T06 | `list` | Default count, explicit count, boundary |
| T07 | `stats` | All sections present, total count > 0 |
| T08 | `perf` text | Duration format, slow-command detection |
| T09 | `perf --format json` | JSON field presence and value sanity |
| T10 | `perf --threshold` | Custom threshold triggers warning |
| T11 | `recalc-rank` | Exit 0, idempotency |
| T12 | high-volume `add` | 20 sequential inserts, stats consistency |
| T13 | `list` boundary | `list 0` does not crash |
| T14 | `perf` unknown dir | Unknown cwd exits 0 |
| T15 | `import` missing file | Error reported, non-zero exit |
| T16 | special characters | Quotes, backslashes, `&`, `?` in cmd |
| T17 | Unicode / emoji | Multi-byte characters in cmd field |
| T18 | `perf --format text` | Explicit text format |
| T19 | `recalc-rank` post-bulk | Ranks rebuilt after mass inserts |
| T20 | DB introspection | sqlite3 row counts, FTS5 index health |
| T21 | `delete` | Dry run, one execution, every execution, missing IDs |

## Isolation

Each run creates a fresh temporary directory under `$env:TEMP` (e.g.
`%TEMP%\zigstory_functional_test_<8 hex chars>`), overrides `$env:USERPROFILE`,
`$env:HOME`, and `$env:APPDATA` for the duration of the run, then deletes the
directory on exit.  No existing user data is touched.

## Exit Codes

| Code | Meaning |
|------|---------|
| `0` | All tests passed |
| `1` | One or more tests failed |

## November cleanup coverage

### Schema-3 catalog and migration

`zig build test` also runs `src/catalog_tests.zig` against disposable databases.
To build/run the separate synthetic schema comparison:

```powershell
zig build catalog-prototype -Doptimize=fast
pwsh -NoProfile -File tests\catalog_regressions.ps1
```

The separate benchmark script checks exclusive file creation/refusal, result
equivalence, storage, allocation peak and cleanup. Production startup now upgrades
versions 0/1/2 atomically to 3; core tests cover rollback and normalized writer,
cache/browse/filter behavior, >50k matches and bounded memory.

Additional actual-binary checks. The schema-upgrade script also needs a Zig 0.16.0
compiler, because it builds a historical revision that predates Zig 0.17:

```powershell
dotnet run --project tests\predictor\PredictorRegressionTests.csproj -c Release -- --schema3-check "$PWD\zig-out\bin\zigstory.exe"
pwsh -NoProfile -File tests\schema_upgrade_regressions.ps1 -LegacyZig C:\tools\zig-0.16.0\zig.exe
```

The schema-upgrade script archives/builds `cb51319` in a disposable directory with
that revision's own pinned and patched dependencies, and tests old-binary
refusal after a real migration plus byte-identical rollback to the original schema-2
database/executable. The predictor check spans a live migration and verifies
score ordering, cache invalidation and unsupported schema/policy refusal.
The fzf suite uses a native fake executable to verify complete multiline/Unicode
commands and leading/trailing whitespace survive NUL-delimited selection.

The obsolete `db_test.zig`, `add_test.zig`, `write_test.zig`, `import_test.zig`,
and `ranking_perf_test.zig` were not wired into the build and used pre-0.16 APIs.
Their useful assertions now run in `src/regression_tests.zig` and the functional
suite: connection PRAGMAs, an actual WAL read snapshot during recording, generated
and supplied metadata, path/command validation, empty/quoted imports and rank
repair. Tests for the retired raw writer/pool and timestamp-based duplicate check
were removed with those unused APIs. They remain available in Git history.

Predictor tests exercise concurrent/cancelled warm-up, missing-history retry and
disposal, plus LRU update/eviction behavior. Upgrade tests verify fresh publishing
does not include PowerShell assemblies and stays below ten MiB, then load/register
that package in clean PowerShell processes and validate native SQLite.
The synthetic profiler reports connection warm-up and subsequent uncached requests
separately. These run in an already-started .NET host; they do not measure initial
assembly loading or establish an end-to-end first-keystroke latency guarantee.
`--benchmark` also compares text-index and rank-index queries on 400-match
prefixes and a broad 100k-match prefix. Production probes up to 1,024 candidates
before choosing rank-first, so moderately selective prefixes use the text index.

The helper regression harness deterministically blocks process creation on a
worker and verifies submission has already returned, the exit drain sees it, and
request-time environment/arguments survive later changes. Worker failure tests
check privacy and durable diagnostics; the existing recording suite continues to
exercise the recording-only fallback with no helper DLL loaded.

## Secret redaction

`pwsh -NoProfile -File tests\redaction_regressions.ps1` checks the shell hook
against the cases shared with `src\redact.zig`, and searches payloads, diagnostics
and database files for leaked secrets in an isolated home. Samples in
`src\redaction_cases.json` are split with `{+}` so secret scanners ignore them.
