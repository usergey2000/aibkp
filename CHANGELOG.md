# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [v02-04-00] - 2026-12-03

### Changed — retry pass now loops only over `error_tasks.list`, using the failed tasks' own content
- **Retry task list is built directly from the failed `.processing` files** — the retry pass loops only over `error_tasks.list` and requeues each entry by reading the content of that task's `.processing` file (which *is* the task line). The per-job queue dirs are now kept until the retry pass has read them and removed after (previously each queue dir was deleted right after its job's pool run, which is why the retry relied on the indirect content store below)
- **`$TMPDIR/taskcontent` store removed** — it was only needed because the queue dirs went away before the retry. This also removes one small file write per task from the pool's claim loop (10k tasks → 10k fewer writes per run)
- **Retry now runs in its own log dir; final analysis scans ONLY the retry logs** — the pass-1 error logs (deliberately kept in `tlogs` for debugging) are no longer re-grepped after the retry. This removes the wasted re-scan of large `-v` logs and stops the kept pass-1 error logs from being re-counted

### Fixed
- **Retry exited non-zero even when it succeeded** — the final analysis re-scanned the kept pass-1 error logs, so a task that failed in pass 1 and was fixed by the retry still made the script exit 1. Now a successful retry exits 0; a still-failing retry exits 1 (verified: transient failure fixed before retry → exit 0)
- **Multi-job retry lost or mis-resolved colliding task IDs** — the old content store was keyed by bare task basename, so with multiple `BACKUP_JOBS` entries, job B's `task_000001` clobbered job A's in the store and the retry requeued only one (or the wrong) task. The retry now resolves the basename across **all** kept queue dirs and requeues **every** matching `.processing` file (verified: two jobs, same failing task → both requeued)
- **Pool failure with no mappable task log exited 0** — a pool-level error whose logs match no task (or have no error text) was swallowed. Now it sets the pool-error flag and the script exits non-zero

### Cleanup
- **Vestigial retry-loop scaffolding removed** — the `while true` / `retry_iteration` / "Retry iteration N" / "clean old logs" block had exactly one live iteration (every path `break`ed after the inline retry). The flow is now linear: pass 1 → analyse → single retry over `error_tasks.list` → final analysis of the retry logs

### Validation
- `bash -n` clean
- 12-assertion suite (copy with `BACKUP_JOBS` redefined inline, per dev rule):
  - clean run: exit 0, dest == src, no retry, no `taskcontent` dir
  - persistent failure (`chmod 000` file): exactly the failed task requeued from its `.processing` content, clean tasks not requeued, final analysis ran, exit 1
  - transient failure (file made readable between pass 1 and retry): retry ran, exit 0
  - two jobs sharing the same failing task basename: both `.processing` files requeued (2)

## [v02-03-00] - 2026-11-30

### Fixed (split-feature correctness, found while implementing Speeedup.md items 4 & 6)
- **Split chunk 0 transferred only its last child** — the per-entry loop re-executed `include_list="./"` on **every** iteration, clobbering everything appended before it (both `chunk_subtree()` and `chunk_by_files()`). The `./` seed is now applied once, before the loop
- **Entries listed after a directory entry were silently dropped** — rsync is first-match-wins, and the old emission put each dir's `--exclude='*'` *before* the later `--include` lines of the same chunk. Emission is now: all `--include` rules first, then a single trailing `--exclude='*'`
- **File-only chunks transferred the whole tree** — they emitted no `--exclude` at all, and include rules alone do not exclude (verified against rsync 3.x: such a chunk copied the entire source). Every chunk now ends with `--exclude='*'`
- **Splitting was silently suppressed for `fd`-produced task sources** — `fd` emits directory paths with a trailing slash, so the single-pass size/count attribution awk built a double-slash root prefix, matched nothing, zeroed every child size, and the "total ≤ threshold" check skipped the split. Both chunk functions now strip trailing slashes
- **Chunk dir filters were level-unaware** — a task that runs recursive (`-r`, level ≥ max_depth) now gets `--include='d/' --include='d/**'` for each dir child (the chunk owns the subtree); non-recursive (`--dirs`) chunks get `--include='d/'` (entry only — content belongs to the deeper task). `--include='d'`/`'d/**'`-alone were proven insufficient against real rsync
- **Single-quotes in child names broke the filter line** — `--include='it's'` is not valid eval input; names are now single-quote-escaped at emission (`--include='it'\''s'`)

### Performance (Speeedup.md items 4 & 6)
- **Split phase (item 4, feature-gated on `--task-sizegb`/`--task-sizenf`)** — `chunk_subtree()`/`chunk_by_files()` list immediate children once (was twice), attribute size/count per child in a single `find`+`awk` pass (was one `find`+`stat` subtree walk **per child**), and emit filter lines with zero per-child forks (was `basename`+`dirname`+`sed` per child). Join uses POSIX `FNR==NR` (the WIP used gawk-only `ARGIND`, which zeroes all sizes under mawk/busybox)
- **`process_task()` plumbing (item 6)** — `task=$(<"$task_file")` builtin (was `cat`); single-quote escaping inlined (`escape_single_quotes()` removed); one `awk` pass extracts the last `total size is N[KMGTP]` (was `grep|tail|grep`); one `awk` pass computes bytes + rounded GB with a 0/0 fallback (was up to 2 awk forks + a `case`). New-vs-old chains verified identical on 11 log shapes
- **Note:** `eval "rsync_args=(…)"` is deliberately retained — split subtasks carry single-quoted patterns (`--include='name with spaces'`) that must become single argv words; `read -ra` would keep the quotes literal and silently break the include filters. `eval` is a builtin (0 forks) and, with names now quote-escaped at split time, its input is well-formed

### Cleanup
- **Duplicate commented-out job lines** — the default `BACKUP_JOBS` block contained 16 identical copies of `#BACKUP_JOBS=("/lstr/sahara|/raid60/metis_lstr_yesterday")`; collapsed to a single line (no functional change — they were comments)

### Documentation
- **README.md: `--mtime N` filter** — new section describing the directory-mtime semantics (directory mtime, not file mtimes; level-0 roots and max-depth targets always processed; skip-log format) with usage, dry-run, and `touch -d` testing examples; also added to the features list and the command-line options table
- **README.md: remote destinations** — features bullet for SSH remote destinations (`host:/path`, `user@host:/path`) and `BACKUP_JOBS` examples in the Examples section (remote-only, explicit-user, and mixed local/remote)

### Notes
- `--delete-after` + chunk filters verified safe: files excluded by the chunk's filter rules are **not** deletion candidates, so sibling chunks' files survive (stale-file case checked too)
- Pre-existing, deliberately unchanged: task level is the slash count below the source, so the recursive (`-r`) branch in `process_task()` is currently unreachable for `fd`-generated tasks — all transfers run `--dirs`. The new level-aware chunk filters key off the actual execution mode, so they stay correct either way. See `Speeedup.md` (Pre-existing issues, #3)

## [v02-02-00] - 2026-11-29

### Fixed
- **`--mtime N` filter dropped every intermediate task** — `run_worker_pool()` ran the mtime check *after* renaming the task file to `.processing`, then tested the (now-gone) original path, so `[[ -f "$task_line" ]] || continue` always skipped the task. With `--mtime N` set, every grandchild-and-deeper directory was silently dropped. The task content is now read from the `.processing` file and only directories whose mtime is genuinely older than the cutoff are skipped (level-0 roots/immediate children and `max_depth` targets remain always processed, as designed). Verified: old-mtime grandchild skipped, recent-mtime grandchild processed
- **Retry list recorded the wrong task name and couldn't be resolved** — two coupled bugs: `analyse_logs()` used `task_name="${base%%_*}"` (strips from the *first* underscore → `task` for every task), and the retry loop then looked up a bare basename in a per-job `task_queue` that had already been deleted. Now `analyse_logs()` extracts the exact `task_XXXXX` from the `task_XXXXX_NNNgb.log` log name, and each task's content is persisted to `$TMPDIR/taskcontent` at claim time (fork-free) so the retry can requeue and re-run only the failed tasks. Verified end-to-end: one failing task requeued & re-attempted, clean tasks not requeued, persistent failure still reported (non-zero exit)

### Performance (no functional change)
- **Expand: removed per-directory subshells** — `build_task_queue()` canonicalizes the source path once up front (`src_dir=$(cd "$src_dir" && pwd)`), so `fd` emits absolute paths and the per-directory `cd/pwd/dirname/basename` (≈3 fork/exec per directory) is gone (`abs_src_dir="$dir"`)
- **Pool: O(N²)→O(N) task claiming** — `run_worker_pool()` loads the queue into an array once and advances a pointer instead of running `find|head` over the task dir for every task; the redundant `ln`-based claim (claims are serial — workers never claim) was removed, leaving a single atomic `mv`
- **Analyse: compute each log's error count once** — `analyse_logs()` runs its per-file `grep -c` a single time (was 3×: parallel scan + errored-task pass + clean-log deletion) and reuses the stored counts; per-chunk workers write `count<TAB>path` so paths with spaces stay intact
- Full recommendations with per-item gain estimates and validation notes: see `Speeedup.md`

### Notes
- No outstanding known issues from this change; see `Speeedup.md` for the full recommendation set and remaining lower-priority items

## [v02-01-00] - 2026-11-29

### Added
- **`--mtime N` parameter** — skip directories with mtime older than N days (default 0 = disabled) for backup tasks; applied in `run_worker_pool()` after task claiming, only on intermediate levels (depth 1..max_depth-1); root folder (depth 0) and max_depth targets always processed
  - Cutoff epoch computed as `now - days * 86400`
  - Guards: stale task file detection, empty src_dir from read failures, safe `stat -c%Y` fallback on nonexistent paths
  - Defensive logging: basename fallback to full path for log messages on edge cases
- **TASK_SIZENF splitting** — new env var `TASK_SIZENF` and CLI flag `--task-sizenf N` to split tasks by maximum file count per chunk (complements existing `TASK_SIZEGB`)
  - `chunk_by_files()` function mirrors `chunk_subtree()` pattern: counts files per immediate child subtree, first-fit-decreasing grouping with rsync include/exclude filters
  - Both can run independently or together (GB pass runs first, NF on remaining)
  - Distinct `GB`/`NF` markers distinguish which mechanism split a task in worker logs

### Changed
- **`analyse_logs()` parallelization** — log scanning now uses 80% of available cores (matching the worker pool strategy); chunks merged after all workers complete via `wait`; output is one consolidated error block instead of per-file `log_error` calls
- **`analyse_logs()` cleanup** — zero-error logs now always deleted (removed `$any_error` gate that prevented removal on successful runs); no wasted second grep pass — clean filenames collected during scan phase and used directly for deletion
- **Unique per-run TMPDIR** — replace static `${LOG_DIR}/tmp` with timestamped `mktemp -d "${LOG_DIR}/run_XXXXXX"`; all tlogs (8 references) moved to `$TMPDIR/tlogs`; `analyse_logs()` temp dir also uses `$TMPDIR`
- **TMPDIR naming** — use `${LOG_DIR}/tmp-$(date +%s)` for predictable names (lock prevents concurrent run collisions)
- **WEEKDAY_FILTER** — added `aard` alongside existing `climlab_scratch`; weekdays now exclude both directories
- **SATURDAY_FILTER** — replaced magic number `314159027` with explicit `aard` pattern for clarity

### Updated documentation
- **CLAUDE.md**: Added `TASK_SIZENF` to Expand phase, CLI table, Configuration section, and new Task splitting (--task-sizenf) + combined sections
- **README.md**: Added `--task-sizenf` to Features, Configuration table, Usage examples (including combined GB+NF), and CLI options; corrected `TASK_SIZEGB` default from `100` to `0`; added `WEEKDAY_FILTER` / `SATURDAY_FILTER` defaults


## [Unreleased]

### Changed
- **Error-driven retry** — task logs with errors are now kept; only errored tasks are retried (single pass)
  - `analyse_logs()` writes deduped `.processing` filenames of errored tasks to `$TMPDIR/error_tasks.list` (new `$2` parameter)
  - Clean (zero-error) logs are deleted; error logs are preserved for debugging and retry mapping
  - Retry loop reads from `$TMPDIR/error_tasks.list` instead of `failed_tasks.list` (exit-code only)
  - Eliminated double `retry_iteration++` in the original loop which caused incorrect reporting
  - Single retry pass is guaranteed by a hard `break` after the retry section

### Changed
- **2026-11-28** - Copy the global log (sum file) to `lastlog.sum` in LOG_DIR before compressing
  - `lastlog.sum` is now a plain-text copy of the global log, preserved uncompressed for quick inspection

### Added
- **2026-11-28** - Set `TMPDIR` to `${LOG_DIR}/tmp` so all temp file operations (mktemp, etc.) use the log directory's filesystem

### Changed
- **2026-11-28** - Rename task logs from `{src_dir_basename}_{TSgb}.log` to `{task_filename}_{TSgb}.log` (e.g. `task_0042_5gb.log`)
  - Logs now use the queue task ID as identifier instead of the source directory basename, preventing collisions when different subdirectories share the same name
  - Each log file is directly traceable to its corresponding queue entry

### Changed
- **2026-05-16** - Move `--dry-run` flag to rsync options before `run_worker_pool()`
  - `--dry-run` is now added to `rsync_opts` before building the task queue
  - Removed `dry_run` parameter from `run_worker_pool()` and `process_task()` functions

### Fixed
- **2026-05-26** - Batch of improvements from code review:
  - **Task claiming race** (critical): Use `ln` (atomic hard link) instead of `mv` for task claiming. `ln` fails with EEXIST if another worker already claimed the task, preventing duplicate work.
  - **Worker exit codes** (critical): `run_worker_pool()` now tracks failed task PIDs and propagates errors to `main()`, which exits 1 on pool failure. Previously all worker errors were swallowed by `|| true`.
  - **Remote paths with spaces** (critical): Added `escape_single_quotes()` helper for safe SSH command embedding; rsync options now passed as proper array `"${rsync_args[@]}"` instead of unquoted string.
  - **Grep filter partial matches** (important): `build_task_queue()` now uses `grep -vE "(^|/)$SRCFILTER(/|$)"` to anchor filter to directory boundaries, preventing false exclusions of similarly-named directories.
  - **rsync options splitting** (important): Options parsed into array via `eval` and passed as `"${rsync_args[@]}"` so spaces within options are preserved correctly.
  - **Core count caching** (important): `CORE_CACHE` associative array avoids repeated SSH queries to the same remote host at startup.
  - **Xattr support caching** (important): `XATTR_CACHE` associative array avoids repeated SSH/hardware probes for xattr support checks across calls.
  - **Saturday magic number** (minor): Added ISO weekday comment (`1=Mon ... 6=Sat`) to `is_saturday()`.
  - **LOG_DIR default** (minor): Changed to `${LOG_DIR:-/local/home/...}` so it can be overridden via environment variable.
  - **Garbled separator characters** (minor): Cleaned up visual decoration on configuration section headers.
  - **Legacy `let` syntax** (minor): Replaced `let max_depth=$depth+1` with `(( max_depth = depth + 1 ))`.
  - **build_task_queue logging** (minor): Removed noisy per-task log lines that polluted GLOBAL_LOG; queue building is now silent.
  - **Signal handling** (moderate): Added `trap handle_signal INT TERM` to forward signals to child processes and release lock on interrupt/kill.
  - **Dead code** (minor): Removed unused `task_file1` variable in `run_worker_pool()`.
  - **analyse_logs double-scan** (moderate): `grep -ciE` used for count; error lines reused from the same pass instead of grepping the same files twice.
  - **grep -v silent suppression** (important): Added `|| true` to `grep -vE` in `build_task_queue()` to handle empty result sets safely under `set -e`.
  - **Core validation** (important): Validate cores is a positive integer before caching in `CORE_CACHE`.
  - **Xattr check remote quoting** (critical): Single quotes properly escaped for remote SSH commands in `check_rsync_xattr_support()`.
  - **Pool error propagation** (critical): `main()` checks `run_worker_pool()` return code and exits 1 on pool-level failures.
  - **LOG_DIR directory creation** (minor): Added quotes around `$LOG_DIR` in `[ ! -d "$LOG_DIR" ]` to handle paths with spaces.

### Added
- **2026-05-15** - Use `find` instead of `ls` in `run_worker_pool()` to handle large task pools
  - Overcomes "Argument list too long" error for large pools
- **2026-05-15** - Restrict source folders listing with `--max-depth` in fd
- **2026-05-15** - Filter the pool at list level instead of using `--exclude` rsync option
- **2026-05-15** - Add remote destination support in `check_rsync_xattr_support()`
  - Uses SSH to test xattr support on remote destinations
- **2026-05-15** - Add Lustre filesystem detection with `check_lustre_xattr()`
  - Skips `-X` flag when source is on Lustre filesystem

### Fixed
- **2026-05-16** - Use string instead of array for `rsync_opts_str` in `process_task()`
- **2026-05-15** - Fix lustre.lov xattr filter syntax and logic
- **2026-05-13** - Task cleanup: Add removal of `.processing` files and empty task directories in `run_worker_pool()` and `main()`
- **2026-05-13** - Preserve global logs: Only clean task subdirectories, not the entire log directory
- **2026-05-13** - Fix task queue path mismatch: use task_dir directly instead of task_queue.tasks suffix
- **2026-05-13** - Fix worker pool not processing tasks: use mktemp -d for directory creation
- **2026-05-13** - Fix set -euo pipefail issues by removing 'local' from task_file in while loop
- **2026-05-13** - Fix LOCKFILE unbound variable: change to LOCK_FILE
- **2026-05-13** - Task for source folder (level 0) uses non-recursive `--dirs` instead of `-r`
  - Source folder task only backs up files and immediate subdirectories at depth 1
  - Intermediate tasks use `-r` to backup full subtree recursively

### Added
- **2026-05-13** - Add `--hidden` flag to fd in `build_task_queue()` to include hidden directories
  - Test data generator now creates both visible and hidden folders

## [0.1.0] - 2026-05-05

### Changed
- **2026-05-05T15:18:00** - `7f0c923` - Update README.md examples to use --depth 5 --jobs 20
  - Changed usage example to --jobs 20 --depth 5
  - Changed examples section to use --jobs 20 --depth 5
  - Remove rsync options example

### Changed

### Changed
- **2026-05-05T15:12:10** - `5f5c52a` - Update README.md: BACKUP_JOBS array format and ADMIN_EMAIL
  - Changed `BACKUP_JOBS` description to reflect array format
  - Added `ADMIN_EMAIL` to configuration table
  - Updated example to use array syntax

### Changed
- **2026-05-05T15:03:53** - `9589d33` - Change admin email to admin@example.com

### Changed
- **2026-05-05T15:01:53** - `26a3bf9` - Use array for BACKUP_JOBS instead of semicolon-separated string
  - Changed `BACKUP_JOBS` to a proper bash array of "source;destination" pairs
  - Removed `IFS=';' read -ra` parsing in 4 locations
  - Updated default value to use array syntax with conditional assignment
  - Updated help text and comments to reflect array format

## [0.0.0] - 2026-05-02

### Added
- **2026-05-02T00:06:01** - `149f2fa` - Add admin notification on lock conflict

### Changed
- **2026-05-01T23:50:53** - `beb9d36` - Update MAX_JOBS calculation to use 80% of minimum cores

### Changed
- **2026-05-01T23:45:35** - `a838381` - Use head -1 instead of tr -cd for filtering SSH output

### Changed
- **2026-05-01T23:36:31** - `ba7e94f` - Log MAX_JOBS in global log

### Changed
- **2026-05-01T23:34:12** - `cf85d36` - Rename DEFAULT_JOBS to MAX_JOBS

### Changed
- **2026-05-01T23:20:53** - `4990733` - Cap --jobs to DEFAULT_JOBS when specified value exceeds it

### Changed
- **2026-05-01T23:14:20** - `ae7fa31` - Remove cap on DEFAULT_JOBS

### Changed
- **2026-05-01T23:11:39** - `e500581` - Calculate DEFAULT_JOBS from minimum cores across all hosts in BACKUP_JOBS

### Changed
- **2026-05-01T22:59:54** - `3f64ab3` - Update CLAUDE.md: rename script to ai-backup.sh

### Changed
- **2026-05-01T22:58:11** - `aebd2ec` - Update README.md: rename script to ai-backup.sh

### Changed
- **2026-05-01T22:55:03** - `36fa779` - Rename ai-pbkp-lstr.sh to ai-backup.sh

### Added
- **2026-05-01T19:12:15** - `be3bbb4` - Update backup system with job limiting and root file backup

### Fixed
- **2026-05-01T18:47:14** - `ca942a1` - Fix task_id counter to not fail with set -e

### Changed
- **2026-05-01T18:24:57** - `25274d2` - Cap workers at 20 to avoid task queue race conditions

### Changed
- **2026-05-01T17:38:25** - `bd87743` - Update build_task_queue to include all subfolders up to specified depth

### Changed
- **2026-05-01T17:20:30** - `8b9bab0` - Fix calculate_depth to find max depth of entire tree

### Changed
- **2026-05-01T16:52:40** - `4c85088` - Add error check summary to global log

### Changed
- **2026-05-01T16:50:41** - `82bbfa2` - Log job start/end time, command line and BACKUP_JOBS to global log

### Added
- **2026-05-01T16:46:22** - `0311625` - Add global log file GLOBAL_LOG under LOG_DIR

### Changed
- **2026-05-01T16:31:14** - `f8169ca` - Remove --temp-dir from RSYNC_OPTS

### Changed
- **2026-05-01T16:25:50** - `8b3a114` - Update CLAUDE.md after removing pbkp check

### Changed
- **2026-05-01T16:25:03** - `b88cdf2` - Remove pbkp host check

### Changed
- **2026-05-01T16:23:04** - `3509399` - Check if remote host is reachable before backup

### Changed
- **2026-05-01T16:11:32** - `1e98420` - Update CLAUDE.md with recent code changes

### Changed
- **2026-05-01T16:10:19** - `70a40dc` - Update LOG_DIR and add log folders to CLAUDE.md

### Changed
- **2026-05-01T16:09:26** - `93d4fe2` - Change LOG_DIR to ./bkplog

### Changed
- **2026-05-01T15:58:19** - `df88ed1` - Change BACKUP_JOBS separator from : to |

### Added
- **2026-05-01T15:53:29** - `f89a2de` - Add admin notification on lock conflict

### Added
- **2026-05-01T15:52:29** - `236ce43` - Add note about not committing test folders

### Changed
- **2026-05-01T15:51:05** - `7bcf9bc` - Remove test data and backup folders

### Changed
- **2026-05-01T15:46:22** - `8e90ed1` - Update create_test_data.sh to create README in test_data root

### Changed
- **2026-05-01T15:24:00** - `9f4a1b7` - Update default BACKUP_JOBS

### Added
- **2026-05-01T15:14:59** - `934a627` - Support remote backup destinations (remoteserver:path format)

### Added
- **2026-05-01T15:04:43** - `1faea89` - Add README.md with project documentation

### Changed
- **2026-05-01T14:30:01** - `53f50d9` - Update ai-pbkp-lstr.sh configuration

### Changed
- **2026-05-01T14:12:25** - `e8f93ac` - Remove test data and logs

### Added
- **2026-05-01T14:09:10** - `c379426` - Initial commit: Parallel rsync backup system
