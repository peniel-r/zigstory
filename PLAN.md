# Implementation status

Updated November 6, 2026. Reviewed production schema-3 integration is committed
as `e37f5da` on `performance_optimizations`; the local installation was upgraded
and verified, with complete backups retained (details below). The user requested
committing and pushing all remaining changes. The branch remains unmerged.
GitHub Actions is not configured/used; local validation is the release gate.

## First-pass performance and usability

- [x] Fast-forward local `main` to `zig016-migration`, preserving that branch.
- [x] Create `performance_optimizations`; obtain user approval to commit the first pass.
- [x] Add timestamp and directory/timestamp indexes with deterministic ordering.
- [x] Share prepared recording statements across single and batch writes; update
  history, command statistics, and ranks atomically. Repair incomplete statistics
  during explicit rank recalculation, including databases with gaps in IDs.
- [x] Paginate substring search without reducing accessible results; reclaim old
  result memory, coalesce queued edits, and preserve filtering/counts on clear.
- [x] Use JSON serializers for PowerShell recording and `perf --format json`.
- [x] Add regression coverage, run the functional suite and `zig build run` with
  Zig 0.16, and update directly related documentation.

Validation completed with Zig 0.16.0: 13 core/TUI tests passed in both Debug and
ReleaseFast; 73 functional checks and 11 JSON regression checks passed. The
functional runner skipped its build step (the binary was rebuilt separately) and
four optional sqlite3 checks because sqlite3 is unavailable. Core tests verify
the new index query plans directly. Final `zig build run` succeeded.

The installed Engram executable does not support this project's documented
`status` or `impact` commands; those checks were attempted before source edits.
Do not push or commit the optimization changes without human review.

## Second pass

First pass committed as `a2d6e79`; second pass committed as `ad691b4`. Both were
pushed to `performance_optimizations` with user approval, without merging. The user chose to keep
immediate recording, so write batching is deferred.

- [x] Version database migrations; remove full-history startup scans and repeated
  ALTER attempts. Provide explicit FTS rebuild/optimization maintenance and avoid
  FTS updates for rank/hash-only changes.
- [x] Improve predictor cancellation, invalidate cached results after committed
  database changes, preserve returned suggestion ownership, and measure prefix
  query plans before selecting them.
- [x] Delete complete Unicode graphemes and permit colons in Windows-path searches
  while retaining `:q` from an empty query.
- [x] Add targeted regressions, benchmark representative histories, update docs,
  run functional suites and `zig build run`; leave the second pass for review.

Second-pass validation: 19 Zig regressions passed in Debug and ReleaseFast;
73 functional checks, 14 JSON/maintenance checks, and predictor regressions
passed. The same five functional skips apply as above. Final `zig build run`
succeeded. Migration tests also verify fewer than 50 SQLite page-cache misses on
reopening a migrated 10,000-row history, with no schema changes on reopen.

Warm 100,000-row query benchmark (median of 21 runs; SQL work only, not complete
prediction latency):

| Prefix | Previous query | Adaptive production query |
| --- | --- | --- |
| `git` (broad) | 0.058 ms | 0.075 ms |
| `notfound` | 19.756 ms | 0.011 ms |
| `git status 10000` (selective) | 23.003 ms | 0.025 ms |

Always using the bound-prefix plan took 11.019 ms for broad `git`; the bounded
128-candidate probe avoids that regression at a small common-prefix overhead.
These synthetic measurements are not a universal latency guarantee.

## Third pass

- [x] Preserve immediate asynchronous recording with durable per-user payloads,
  automatic success cleanup, persistent failure diagnostics and safe retry.
- [x] Capture pre-execution directory, actual execution time, session identity,
  64-bit duration and exit status without reusing stale native failure codes.
- [x] Profile a read-only snapshot of local history; expose aggregate results only,
  distinguish full startup/prediction timings from TUI paging/memory measurements.
- [x] Add failure-path/metadata/migration regressions, update docs and installation
  steps, and verify `zig build run`.

The user confirmed the installed upgrade works and approved committing and
pushing the third pass and safe-upgrade automation. Keep the branch unmerged.

Third-pass validation: 21 Zig regressions passed in Debug and ReleaseFast;
73 functional checks, 14 JSON checks, 32 recording checks, and predictor
regressions passed. The same five functional skips apply. Recording coverage
includes a separate shell exiting immediately after launching its importer.
Final `zig build run -Doptimize=ReleaseFast` succeeded.

Local ReleaseFast profile of a read-only snapshot (4,108 history entries, warm OS
caches; no command text or prefixes reported):

| Measurement | Median | p95 |
| --- | --- | --- |
| CLI process startup + empty-directory metrics | 178.879 ms | 192.272 ms |
| Full predictor request with a new connection | 0.0575 ms | 0.5951 ms |
| Cached predictor request | 0.0043 ms | 0.0077 ms |
| TUI search/browsing data path | 0.7935 ms | 1.0224 ms |
| Headless TUI rendering, 160x240 stress viewport | 4.2659 ms | 4.6700 ms |

Across 80 TUI iterations, both result-arena halves peaked at 97,988 bytes;
frame-arena capacity peaked at 3,636 bytes. Sampled process working set peaked at
21,839,872 bytes (20.8 MiB). These measurements include headless rendering to a
discard sink, not terminal I/O, the input thread, or interactive startup latency.
CLI startup remains the largest measured cost; these are measurements, not a
claimed before/after speedup.

At third-pass validation, installed files and history had not been changed.
The user subsequently upgraded successfully. Back up the entire database
directory before upgrading because schema version 2 requires restoring that
backup when rolling back to an older binary.

## Safe upgrade automation

- [x] Add a dedicated Just recipe and fail-fast upgrade script with idle-process
  checks, persistent backups, post-install validation and database-aware rollback.
- [x] Exercise success, preflight refusal, and rollback against isolated installs;
  document invocation and recovery, then verify `zig build run`.

Initially added `just safe-upgrade` without rebuilding or changing predictor/PATH/
main-profile settings. Predictor publishing/replacement was subsequently added in
`64ddac2`; PATH and the main profile remain untouched.
Backups retain executable, hook, complete history/WAL/pending files, destination
manifest and result log. Checks require a quiet installation and a NoProfile
invocation chain; validation has a 30-second timeout. Failed history is preserved
separately before restoring the original directory. Live-process or restoration
failures report blocked/incomplete recovery instead of claiming rollback success.

Isolated regressions passed for success, incomplete backup, replacement failure,
post-migration failure, a real malformed-database validation error, absent prior
history, process refusal, rollback blockage/failure and invalid profile syntax.
Real process preflight refused an active shell as intended; Just dry-run resolves
the new recipe correctly. `zig build run -Doptimize=ReleaseFast` succeeded.
The updated PowerShell runner passed functional, JSON, recording and upgrade
regressions; the existing five functional skips remain unchanged.
No installation was performed by the agent; the user subsequently deployed and
smoke-tested successfully. Engram impact analysis remains
unavailable because the installed tool rejects the documented `impact` command.

## Logging and remaining optimizations

- [x] Add rotating local logs to CLI/TUI, PowerShell and predictor, defaulting to
  Error; exclude commands and history contents. Validate and commit logging first
  as explicitly requested (no push requested).
- [x] Correct Unicode truncation/highlight columns and imported-history chronology.
- [x] Replace per-cell fills and avoid redraws without visible state changes.
- [x] Split startup measurements into process, database and query costs; optimize
  measured bottlenecks rather than assuming a slow SQL query.
- [x] Benchmark and improve literal substring counts/grouping/deep pagination.
- [x] Add repeatable Windows CI performance gates and final regression validation.

Immediate recording remains required; batching and persistent-writer architecture
are excluded.

Logging validation passed: 21 core/TUI regressions, the complete PowerShell runner
(including 12 new logging checks), predictor regressions and ReleaseFast
`zig build run`. The user explicitly requested committing logging before the
remaining optimization work.

Logging was committed as `9f4c1b2`; the optimization pass as `f329806`, including
the correction preserving console diagnostics when persistent logging is disabled.
Both were reviewed, pushed and subsequently deployed by the user.

The remaining pass implements cell-aware grapheme truncation/highlighting, bulk
screen/row fills, visible-state redraw suppression and chronological PSReadLine
imports. Literal searches materialize deduplicated IDs in per-state SQLite TEMP
tables, invalidate after detected local/external writes, and page by indexed
position. Latest-row selection now uses timestamp then ID consistently, including
nonmonotonic timestamps and ties. Clearing the query releases its TEMP table.
Result strings stay page-bounded; SQLite TEMP storage still grows with matches.
No new persistent migration or recording batching is introduced.

Warm 100k-row, 25k-distinct synthetic substring measurements:

| Measurement | Previous | Cached-ID implementation |
| --- | --- | --- |
| Initial query median | 55.67 ms | 59.14 ms |
| Deep page at offset 24,900 median | 42.68 ms | 0.039 ms |
| Next page median | 38.43 ms | 0.030 ms |

The initial query costs roughly 6% more; the gain is avoiding repeated grouping
and deep OFFSET work. SQLite fixture/cache peak was 10,752,184 bytes; result arena
was 22,412 bytes. Headless rendering was approximately 1.06 ms on a 4,113-row local
snapshot versus the earlier 4.27 ms on 4,108 rows; this is not an exact controlled
before/after comparison.

A validated synthetic profile: CLI empty metrics median 178.02 ms, help-only 174.26 ms;
internal runtime/environment/database/query/shutdown medians total about 3.11 ms.
External process launch/loading overhead remains unresolved; no specific host
component is blamed. Broad/narrow TUI searches peaked at 237 loaded rows and a
98,316-byte result arena in both halves. Headless frame median/p95 were
1.41/2.01 ms; sampled process working set peaked at 26,939,392 bytes.

`just prepare` applies the checked-in four-file Zig 0.16 SQLite compatibility patch
without overwriting divergent local changes. Pristine fetch/patch/ReleaseFast
tests and repeated preparation were verified. `just performance` builds profiling
tools and runs synthetic correctness/latency/memory gates locally. The checked-in
Windows workflow is an unused optional definition, not an active project service.

Final validation passed: 26 core/TUI regressions in both Debug and ReleaseFast;
73 functional checks (five existing skips), 14 JSON checks, 32 recording checks,
isolated safe-upgrade regressions, 13 logging checks, predictor regressions and
synthetic performance budgets. `zig build run -Doptimize=ReleaseFast` succeeded.
Formatting and tracked diff checks passed. Temporary investigation artifacts were
removed. Engram synchronization was attempted, but the installed tool also rejects
the documented `sync` command. Subsequent user-approved commits and deployment
are recorded in the current status above.

## Predictor deployment in safe-upgrade

- [x] Publish Release/win-x64 predictor into fresh temporary staging with SDK-local
  runtime selection; fail before installed changes if publishing/validation fails.
- [x] Back up the entire installed predictor directory and replace all published
  files, including native dependencies, without leaving stale DLLs.
- [x] Validate loading/registration and SQLite in a separate NoProfile process;
  include the predictor in rollback and preserve failed files for recovery.
- [x] Extend isolated success/failure/absence regressions, update automation docs,
  and verify the required ReleaseFast application run.

Committed and pushed as `64ddac2`; user-confirmed safe-upgrade deployment and
installed smoke testing are complete.

Validated a real Release/win-x64 publish and clean-process predictor
loading/registration/native SQLite. Expanded isolated regressions passed for
success, absent modules, failed publish, invalid staging, partial DLL replacement,
installed-module validation, predictor restoration failure, existing upgrade
rollback cases, manifest recovery destinations and staging cleanup. Displaced
modules are removed after successful validation; complete backup copies and
failed replacement directories remain available for recovery after failure.
`just safe-upgrade` dry-run and `zig build run -Doptimize=ReleaseFast` succeeded.
Only isolated fixtures were modified during agent validation.

## Final follow-up pass (high to low priority)

- [x] Add an empty same-compiler/native-CRT process baseline with process creation,
  wall and CPU timings. One run measured 163 ms empty-process median against
  143-172 ms full application medians; instrumented internal phases total ~3 ms.
  Host launch overhead is demonstrated, not eliminated or attributed to a specific
  security product. No security settings or persistent-writer architecture changed.
- [x] Replace window-partition sorting with a small SQLite latest-ID aggregate.
  Initial 100k-row/25k-distinct substring median is ~32 ms (previously ~60 ms),
  with ~0.04 ms deep pages. Preserve exact-command grouping, directory filters,
  max(timestamp, ID), local/external invalidation and bounded result strings.
- [x] Add opt-in actual-TTY first-frame, negotiation, output and input-to-frame
  timings; stamp the actual Ctrl+R launch path and provide `just terminal-profile`.
  An isolated 100x30 ConPTY check measured ~127 ms launch-to-first-frame and
  ~0.23 ms first-frame output; physical keys/display composition remain outside
  scope. Terminal-specific reports can now be collected directly on either host.
- [x] Add a local Windows x64 release ZIP/SHA256 pipeline and checksummed prebuilt
  safe upgrades without local Zig/Git/.NET SDK requirements. Preserve all existing
  backups, validation and rollback; hashes are integrity checks, not signatures.
- [x] Refresh current commit/deployment status, scoped performance claims, roadmap,
  local validation and new usage documentation. Do not treat unused Actions as
  a merge prerequisite.

The user confirmed the final safe-upgrade deployment works and approved committing
and pushing these changes. Agent validation changed only isolated fixtures.

Final local validation: 28 core/TUI regressions passed in Debug and ReleaseFast,
including reference-window comparison for the new aggregate; the complete
PowerShell runner, predictor suite, ConPTY check and tightened performance gates
passed. The final substring run measured 31.80 ms initial median/33.12 ms p95,
0.038 ms deep-page median, and a 22,412-byte result arena. The empty native-process
baseline remained ~165 ms wall, with ~63 ms in creation and ~31 ms process CPU.
`just release 0.0.0-performance` created a local Windows x64 ZIP and SHA256
sidecar under ignored `dist`; package regression tests verify compiler-free
deployment and checksum refusal against isolated installations.

## Review bug-fix pass (October 29, 2026)

Fixes for defects found in the October 29 review, in priority order. No commit
without review; `zig build run` must succeed. The machine's `zig` is now 0.17.0,
which cannot build this project; validation uses an official, checksum-verified
Zig 0.16.0 placed outside the repository and the user's PATH.

- [x] Privacy: do not record commands PSReadLine keeps out of its history file
  (sensitive `MemoryOnly` lines, or `SkipAdding` from a user handler).
- [x] Ctrl+R/Ctrl+F: return selections through a private temporary file
  (`--output`) instead of the clipboard; standalone `search`/`fzf` keep copying.
- [x] PSReadLine import: reconcile occurrence counts so re-imports are idempotent
  and commands already recorded live are not duplicated.
- [x] PSReadLine import: rebuild backtick-continued multi-line entries the way
  PSReadLine reads its own file; ignore a UTF-8 BOM.
- [x] `stats`: local-time hourly chart, UTF-8 bars that render on any console code
  page, stdout output. `list` also writes to stdout.
- [x] JSON output escapes non-ASCII so it decodes correctly on non-UTF-8 consoles.
- [x] Small fixes: unreachable j/k navigation (remove dead branch, correct docs),
  status-bar buffer aliasing, unused `perf` truncation, predictor `Dispose()`
  leaving the database open, leftover `recalc-rank` debug output.
- [x] Regression coverage for each fix; full validation and `zig build run`.

Deferred: rank decay (ranks are fixed at insert time) is addressed by the planned
schema change (time-invariant decay score), not by a local fix. Duplicates created
by earlier re-imports are not removed automatically.

Baseline before changes (Zig 0.16.0): 28 Zig regressions, 73 functional checks
(five skips), recording/logging/upgrade suites and predictor regressions passed.
The JSON suite failed only in non-interactive shells whose console code page is
437, because PowerShell decoded the CLI's UTF-8 JSON with that code page; the
same happens to users with default consoles, so JSON output now escapes
non-ASCII instead of the test being changed.

Red/green evidence: before the fixes, a sandboxed second PSReadLine import added
every command again and split a three-line `foreach` into three entries; the new
predictor disposal test failed with driver pooling enabled; and the new ConPTY
report check failed against the previously installed binary on code page 437.
`zig fmt --check` flags only `fzf.zig`, `clipboard.zig`, `write.zig` and
`directory_filter.zig`, which are untouched CRLF working copies.

Final validation (Zig 0.16.0): 35 core/TUI regressions passed in Debug and
ReleaseFast (seven new); the complete PowerShell runner passed with 0 failures,
including 73 functional checks (the same five skips), 20 JSON/CLI-output checks,
43 recording checks, and the upgrade and logging suites; 25 predictor checks and
four ConPTY scenarios (first frame/cancel, Enter to `--output`, and UTF-8 reports
restoring code pages 437 and 65001) passed. `just performance` budgets passed:
substring initial median 32.44 ms (p95 34.47 ms), deep page 0.038 ms, headless
frame p95 1.98 ms, 22,412-byte result arena. `zig build run -Doptimize=ReleaseFast`
succeeded. The user deployed with safe-upgrade on November 3 and confirmed
Ctrl+R and predictions work, then approved committing this pass.

## Approved follow-up sequence (November 3, 2026)

Keep `performance_optimizations` unmerged. Do not install changes automatically
or commit new implementation passes without review.

1. Commit the deployed and reviewed bug fixes.
2. Quick performance wins and cleanup: remove redundant module discovery,
   reduce predictor publishing dependencies, measure/handle cold prediction,
   remove verified unused code, consolidate database opening, correct docs and
   formatting; validate each change against local regressions/performance gates.
3. Prompt fix: move process launch off the prompt path while retaining immediate
   per-event payloads and asynchronous imports (no batching or persistent writer).
4. Schema change: prototype distinct-command storage, substring indexing and
   time-invariant decay; verify migration, rollback/version compatibility,
   directory-scoped semantics and query performance before changing production SQL.

### Quick performance and cleanup implementation

Bug fixes committed as `e21d0c5`; user-approved deployment was confirmed before
the commit. No push, merge, or further deployment is authorized.

- [x] Skip expensive PSReadLine disk discovery when the module is already loaded.
- [x] Replace the published full PowerShell SDK with a compile-only reference to
  its host-provided automation assembly; keep SDK runtime assets in the test host.
  Fresh publish/load/register/native SQLite check: 8 files / 1.90 MiB (was 312
  files / 50.6 MiB). Upgrade tests enforce no shell assemblies and <10 MiB.
- [x] Add optional background read-only connection warm-up on profile registration;
  synchronize with queries/disposal and tolerate missing history without creating
  it. Test concurrency, cancellation, retry and post-disposal behavior.
- [x] Reuse LRU nodes on updates; remove unused timestamps.
- [x] Benchmark moderately selective predictor prefixes and raise the bounded
  text-index probe from 128 to 1,024 candidates. A 400-row-match prefix benchmark
  changed from ~16 ms rank-first to ~0.08 ms adaptive; broad-prefix rank-first
  behavior is retained with bounded extra probe cost.
- [x] Consolidate database paths/opening for all CLI commands and recording
  consumption. `stats` now initializes a missing history directory.
- [x] Remove confirmed unused raw writer/pool, rank query/update helpers, paging
  helpers and invalid directory-filter helpers. Preserve useful assertions from
  five unwired pre-0.16 test files in the active suite before removing old files.
- [x] Correct supported compiler/phase docs; mark historical architecture/batching
  documents explicitly historical. Normalize remaining Zig formatting.
- [x] Full regression, publish/upgrade and performance validation; required app run.

Cold-start caveat: background warm-up moves connection opening off the input
path only if completed before input; it does not eliminate remaining JIT cost.
First-frame terminal negotiation and incremental TUI narrowing are not included
in this small pass: capability negotiation changes terminal lifecycle behavior,
and cache narrowing needs exact invalidation/filter semantics. Keep them separate
from the approved prompt and persistent-schema work rather than expanding this diff.

Engram `status` and `impact` were retried before edits and remain unsupported by
the installed executable. No real history or installed components are modified.

Validation: 39/39 Zig tests passed in Debug and ReleaseFast, 307 PowerShell checks
passed (same five functional skips), 30 predictor checks and four ConPTY scenarios
passed. Fresh slim-package native SQLite/loading/registration, isolated upgrade,
rollback and bundle checks all passed. `zig fmt --check src build.zig` and tracked
diff checks passed. `just performance` passed unchanged budgets plus the new
post-warm-up gate: cold-connection predictor p95 12.81 ms, post-warm-up 7.00 ms,
cached 0.095 ms; substring median/p95 32.41/42.41 ms, deep-page median 0.041 ms,
headless frame p95 2.03 ms. These are warm synthetic/local host measurements,
not an initial assembly-load or first-keystroke SLA. The first run exposed a
119.69 ms cold-request p95 with the old 128-candidate probe; threshold adjustment
was benchmarked before accepting the change, without relaxing any budgets.
`zig build run -Doptimize=ReleaseFast` succeeded. Quick-pass changes are not
installed. The user approved committing this pass on November 5, before moving
to the prompt-launch fix and then the schema stage.

## Prompt-launch fix (November 5, 2026)

Quick performance/cleanup committed as `286756a` with user approval. No push,
merge or deployment requested. Implement this stage separately from schema work.

- [x] Start each importer on a .NET worker instead of blocking the prompt on
  Process.Start. Snapshot executable, environment and working directory at request
  time; keep immediate durable payload writes and one importer per event.
- [x] Keep launch/import failures recoverable after the originating shell closes.
  On normal PowerShell exit, wait only for pending launches, not complete imports.
  Abrupt process termination still leaves payloads for explicit retry.
- [x] Preserve direct launch for recording-only installations without the helper,
  and handle mixed old/new operations when the profile is sourced again.
- [x] Test prompt nonblocking behavior with a deterministically blocked launcher,
  actual imports/failures/retries, normal shell exit, diagnostics privacy, and
  clean published-helper loading; measure request submission separately from
  launch and full import. Run all suites and `zig build run` before review.

Engram status/impact were attempted again and are still unsupported.

Validation: 39/39 Zig tests passed in Debug and ReleaseFast; 321 PowerShell
checks passed with zero failures (same five functional skips), including the
fresh-package async recording suite, clean child-shell exit, retry, mixed tracking,
upgrades/rollback/bundles and logging. The .NET suite passed 39 checks, including
nine deterministic launcher tests. Four ConPTY scenarios, all existing synthetic
performance gates, formatting/diff checks, and `zig build run -Doptimize=ReleaseFast`
passed. No installed files, user history, or persistent schema were changed.

Warm local launch benchmark, 21 samples: .NET submission median/p95 0.069/0.092 ms
vs direct Process.Start blocking 42.77/55.53 ms; actual worker launch median
41.45 ms, full import 139.29 ms. The PowerShell recording helper including JSON,
payload writing and exit-drain checks measured 1.98 ms median / 2.68 ms p95. These
exclude initial assembly/JIT loading and user prompt rendering, and are not an
end-to-end shell latency guarantee. Recording remains immediate per event.

The user approved committing the prompt stage on November 5 and starting the
schema stage next. No push, merge or deployment was requested.

A follow-up async suite run also passed with spaces, ampersand and apostrophe in
the recording home/payload paths (PowerShell submission median/p95 2.10/2.98 ms).
The SDK 10.0.403 publish command rejected an experimental staging path containing
an ampersand (MSB3094); publish staging uses the existing safe GUID path instead.
That SDK/publishing-path edge case is separate from importer argument handling and
remains a follow-up; normal generated staging and bundle/rollback tests pass.

## Schema prototype (November 5, 2026)

Prompt fix committed as `cb51319` with approval. Prototype persistent schema 3
only on disposable version-2 fixtures; do not wire it into normal CLI startup,
install it, or commit new work before review.

- [x] Separate exact command text/statistics from execution events. Preserve
  event IDs, row IDs, timestamps, nullable legacy metadata and ID high-water marks.
- [x] Add per-command/per-directory latest-event metadata so directory filters
  still select their own latest occurrence, with timestamp then ID tie-breaking.
- [x] Normalize exact directory text to integer identities as well. A mostly-unique
  long-path fixture exposed growth (78.4 -> 100.7 MiB) before this fix; the final
  layout uses 37.2 MiB and preserves exact path/case/filter behavior.
- [x] Add trigram FTS over distinct command text, always verified with existing
  literal LIKE semantics; short/unsupported queries fall back to catalog scans.
- [x] Prototype exponential frecency with a 30-day half-life in log space (sum
  decayed contributions from every event). Ranking order is time invariant;
  displayed scores would decay without periodically rewriting event rows.
- [x] Validate atomic migration failure, retry idempotency, same-text grouping,
  literal/Unicode/filter semantics, out-of-order events, index plans and repair.
- [x] Benchmark complete first-result materialization, deep pages, storage before
  and after explicit compaction, recording overhead and summary queries.
- [x] Run active regression suites and `zig build run`. Keep production schema 2
  unchanged until the prototype results/ranking policy are reviewed.

Integration gate: production SQL/predictor changes, version-0/1 migration paths,
maintenance/recalc compatibility, and deployment/rollback tests must be updated
before schema 3 is enabled. This first prototype is not a deployable migration.

### Terminal validation blocker found during prototype testing (November 6)

- [x] Confirm repeated Ctrl+C/Enter timeouts occur inside libvaxis `Loop.stop`,
  not the prototype SQL. Temporary markers showed stop begin without stop end.
- [x] Add a narrow, checked-in patch to the pinned dependency: atomic stop flag,
  actual console focus-event wake, pre-publish stop check and cancellation/join
  of an input producer blocked by queue backpressure. POSIX wake remains unchanged.
- [x] Apply through `just prepare` without overwriting divergent target-file
  changes; verify already-patched preparation.
- [x] Add isolated idle/full-queue stop probes. The unpatched idle probe timed
  out; the patched probe passed. Six consecutive full ConPTY runs also passed
  all four scenarios. Remove temporary application markers.
- [x] Final regression/performance/app-run validation after the shutdown patch.

No dependency revision or installed files were changed. The shutdown fix is
separate from schema enablement and remains uncommitted pending review.

Final validation (November 6): 56/56 Zig tests passed in Debug and ReleaseFast;
321 PowerShell checks passed with the same five functional skips; existing .NET
regressions passed; nine standalone catalog fixture/refusal/storage checks passed.
All production performance gates passed, including the new idle and full-queue
shutdown probes. Formatting/diff checks and `zig build run -Doptimize=ReleaseFast`
passed. The intermittent ConPTY timeout was diagnosed rather than retried away:
unpatched idle-stop failed, patched idle/full-queue passed, and six consecutive
full ConPTY runs passed all four scenarios.

Final normalized-directory prototype, warm synthetic 100k events / 25k commands:
file-backed first-page medians 41.38 -> 7.70 ms broad, 13.80 -> 0.31 ms selective,
25.82 -> 12.23 ms directory-scoped; deep pages ~0.04-0.06 ms. Used storage
40.3 -> 23.4 MiB, SQLite allocation peak ~7 MiB; migration ~0.64 seconds in one
run. Mostly-unique long-path fixture uses 78.4 -> 37.2 MiB with ~8 MiB SQLite
peak. Actual disk compaction is separate from migration and benchmark figures
are not universal latency/memory guarantees. `docs/catalog-prototype.md` details
the proposed 30-day exponential policy and remaining production integration.

The user approved the 30-day policy, separate commits and production integration.
Shutdown fix committed as `945f009`; prototype commit follows. No schema 3
deployment, installation, push or merge has occurred. Engram status/impact/sync
remain unavailable with the installed executable. Production integration must
pass the complete migration, reader/cache and deployment gates before review.

## Production schema-3 integration (approved)

Reviewed prototype committed as `d4049cf`. No installation, push or merge.

- [x] Atomic version-0/1/2 upgrades; validate schema/layout/policy on reopen and
  preserve a read-only `history` compatibility view for existing read queries.
- [x] Shared prepared normalized Writer for add, JSON and PSReadLine imports;
  no hash allocations, per-event rank rewrites, batching delay or persistent writer.
- [x] Catalog-based trigram TUI materialization with existing per-state cache
  ownership, local/external invalidation, complete counts and bounded pages.
- [x] Normalized stats/perf/list/fzf reads and fast PSReadLine occurrence counts.
- [x] Predictor schema checks and catalog score-key/prefix queries; keep legacy
  read support during a quiet transition, but never write old schemas from C#.
- [x] Keep `recalc-rank` as a compatibility alias for explicit catalog/FTS repair;
  update maintenance, help and schema documentation.
- [x] Migration/retry/FTS/Unicode/cache/version tests, actual old-binary refusal,
  backup-aware upgrade/rollback, package checks and production performance gates.
- [x] `zig build run` and final validation.
- [x] Human review and approval to commit production integration (November 6).
- [x] User-authorized full local deployment and installed validation (November 6).

Integration notes: `history` is a read-only compatibility view without obsolete
rank/hash fields. Legacy schema construction is isolated in `legacy_schema.zig`;
the unused SHA/backfill/rank-rewrite APIs were removed. Production FK enforcement
is enabled. The fzf reader now uses NUL record boundaries to preserve full
multiline/Unicode/leading/trailing whitespace commands; embedded NUL commands are
explicitly refused rather than silently split. A native fake-fzf regression runs
through the PowerShell runner.

New checks exercise a live predictor across actual CLI migration, future/policy
refusal, normalized browsing/deduplication, independent read-only caches, external
commits, >50k results, caller-owned recording transactions and stable repair IDs.
`schema_upgrade_regressions.ps1` builds the actual schema-2 `cb51319` binary in a
disposable archive, verifies refusal of schema 3, and tests success and injected
post-migration failure restoring byte-identical old history and executable.

Final integration validation: 61/61 Zig tests passed in Debug and ReleaseFast;
322 PowerShell checks passed (same five functional skips); 39 existing .NET
checks, nine live schema-3/predictor checks, ten actual legacy-upgrade/rollback
checks and nine standalone catalog checks passed. ConPTY Ctrl+C/Enter/code-page
checks and idle/full-queue shutdown probes passed. Existing production performance
budgets now exercise normalized schema 3: 100k events / 25k matches initial
median/p95 5.52/6.05 ms, deep page 0.051 ms, result arena 39,556 bytes, SQLite
fixture/cache allocation peak 33,978,568 bytes (<64 MiB). These are warm synthetic
measurements, not full shell/terminal latency guarantees.

Formatting/diff checks and `zig build run -Doptimize=ReleaseFast` passed. No real
history or installed files changed. The user reviewed production integration and
approved committing it on November 6. Deployment must update executable and predictor together from a
quiet NoProfile shell with the full database backup retained; rollback restores
that schema-2 directory as well as the old binary/module.

## Local installation upgraded (November 6, 2026)

The user explicitly requested a full local upgrade. The real idle guard passed
without bypassing it or closing user sessions. Dependencies were verified,
ReleaseFast `zig build run` succeeded, and the backup-aware upgrader published
and replaced CLI, installed hook and the complete predictor directory, migrating
the installed history from schema 2 to 3.

Backup: `C:\Users\mfweax\.zigstory-backups\upgrade-20261106-091905-71531249aac544beb95010bcaabba3e8`.
The result log records success. Read-only post-install verification compared all
4,323 event rows with the backup, including exact command/path bytes, status,
duration, session/host metadata, timestamps and event identities. Integrity and
foreign-key checks and command frequency/success/latest-link checks passed.
There are 1,669 exact commands and 202 directories. The installed predictor loads,
registers and returns five actual-history suggestions (no text reported); its
directory has eight files / 1.92 MiB. CLI/hook hashes match the current sources,
and the main profile references the installed hook. Main profile and PATH were
not edited. Restart PowerShell to load the new DLL and hook in normal sessions.

The user subsequently authorized committing this deployment note and pushing all
current branch changes on November 6. No merge was requested.

## Zig 0.17.1 migration (December 23, 2026)

- [x] Repin zig-sqlite to `1eba1e4` and libvaxis to `30c3095` (its `zig-0.17`
  branch); both support Zig 0.17 upstream.
- [x] Remove the local SQLite compatibility and libvaxis shutdown patches. The
  statement-preparation workarounds are not needed on 0.17.1, and libvaxis now
  wakes its own Windows reader on stop.
- [x] Port `build.zig` and sources to the 0.17 language/std changes, and scripts to
  the new optimize mode names.
- [x] Build the historical schema-2 revision with an explicit Zig 0.16.0
  (`-LegacyZig`) in `tests\schema_upgrade_regressions.ps1`.
- [x] Point functional test T20 at schema-3 tables; it was previously skipped
  wherever `sqlite3` was not on PATH.

## Search, deletion and prediction features (December 23, 2026)

- [x] Start Ctrl+R from the current command line; Enter replaces the line and
  cancelling keeps its text and cursor.
- [x] Discard encoded key events left when the TUI closes. They could otherwise be
  typed into the prompt, or clear it.
- [x] Full-command preview (Tab), with control and bidirectional characters shown
  as symbols and long commands bounded to 65,536 characters.
- [x] Permanent deletion in the TUI (Ctrl+D) and CLI (`zigstory delete`, a dry run
  unless `--yes`), repairing only the affected summaries in one transaction.
- [x] Repository, status, time, session and host filters.
- [x] Prefer the current directory and repository in predictions.

## Secret redaction (December 23, 2026)

- [x] Redact recognizable secrets in `record.Writer`, which every writer uses, and
  in the shell hook before its pending payload is written.
- [x] Keep the Zig and PowerShell rules equal with shared cases
  (`src/redaction_cases.json`); keep variable references and placeholders.
- [x] Never suggest redacted commands; keep PSReadLine re-imports idempotent, also
  for originals stored before redaction existed.
- [x] Add an off switch and custom token prefixes.

- [x] Clean commands stored earlier with `zigstory redact`: a scan that never shows
  secrets, then `--id` or `--all` with `--yes`. Merge identical results, keep all
  executions, and rewrite the file so old text does not remain in unused space.
