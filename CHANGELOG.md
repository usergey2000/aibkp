# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [v02-00-16] - 2026-11-29

### Added
- **`--mtime N` parameter** — skip directories with mtime older than N days (default 0 = disabled) for backup tasks
  - Cutoff epoch computed in `run_worker_pool()` after task claiming, not at queue-build time (avoids stale data)
  - Only intermediate levels (depth 1..max_depth-1) are filtered; root folder (depth 0) and max_depth targets always processed
  - Guard against stale task files removed by other workers' cleanup phase
  - Safe `stat -c%Y` fallback: nonexistent paths default to epoch 0 (oldest, always skipped)
  - Defensive logging: basename fallback to full path for log messages on edge cases

## [v02-00-15] - 2026-11-29

### Fixed
- **`analyse_logs()` clean log deletion gated by `$any_error`** — zero-error logs were never removed on successful runs; now cleanup runs unconditionally, keeping only error logs for debugging
- **Redundant grep pass to identify clean logs** — workers now write clean filenames to per-chunk temp lists during the scan phase; post-scan deletes use those lists via `xargs -a`, eliminating a second full scan

## [v02-00-14] - 2026-11-29

### Changed
- **Unique per-run TMPDIR** — replace static `${LOG_DIR}/tmp` with `mktemp -d "${LOG_DIR}/run_XXXXXX"` for isolation between concurrent runs
- **tlogs moved under TMPDIR** — all 8 references updated from `$LOG_DIR/tlogs` to `$TMPDIR/tlogs`
- **`analyse_logs()` temp dir** also uses `$TMPDIR` instead of `${LOG_DIR:-/tmp}`

### Changed
- **TMPDIR naming** — use `${LOG_DIR}/tmp-$(date +%s)` instead of `mktemp` random suffix for predictable names (lock prevents concurrent run collisions)

## [v02-00-13] - 2026-11-29

### Added
- **`--mtime N` parameter** — skip directories with mtime older than N days (default 0 = disabled); only intermediate subdirs filtered, root task at depth 0 always included; cutoff computed as `now - days * 86400`, logged in GLOBAL_LOG

## [v02-00-12] - 2026-11-29

### Fixed
- **`analyse_logs()` clean log deletion gated by `$any_error`** — zero-error logs were never removed on successful runs; now cleanup runs unconditionally, keeping only error logs for debugging
- **Redundant grep pass to identify clean logs** — workers now write clean filenames to per-chunk temp lists during the scan phase; post-scan deletes use those lists via `xargs -a`, eliminating a second full scan

## [v02-00-11] - 2026-11-29

### Changed
- **Unique per-run TMPDIR** — replace static `${LOG_DIR}/tmp` with `mktemp -d "${LOG_DIR}/run_XXXXXX"` for isolation between concurrent runs
- **tlogs moved under TMPDIR** — all 8 references updated from `$LOG_DIR/tlogs` to `$TMPDIR/tlogs`
- **`analyse_logs()` temp dir** also uses `$TMPDIR` instead of `${LOG_DIR:-/tmp}`

### Changed
- **TMPDIR naming** — use `${LOG_DIR}/tmp-$(date +%s)` instead of `mktemp` random suffix for predictable names (lock prevents concurrent run collisions)

## [v02-00-10] - 2026-11-29

### Changed
- **`analyse_logs()` performance** — parallelize log scanning using 80% of available cores (matching the worker pool strategy)
  - Log files split into N contiguous chunks (N = 80% of nproc), each scanned by a background `grep -c` / `grep -i` worker
  - Error lines collected in per-chunk temp files, merged after all workers complete via `wait`
  - Output: one consolidated error block appended to `$GLOBAL_LOG` (preserving ordering within each chunk) instead of per-file `log_error` calls

## [v02-00-09] - 2026-11-29

### Changed
- **WEEKDAY_FILTER**: Added `aard` alongside existing `climlab_scratch` — weekdays now exclude both directories
- **SATURDAY_FILTER**: Replaced magic number `314159027` with explicit `aard` pattern for clarity
- **Unreleased section**: Added commented-out `BACKUP_JOBS` fallback entry pointing to lustre archive path

## [v02-00-08] - 2026-11-29

### Updated documentation
- **CLAUDE.md**: Added `TASK_SIZENF` to Expand phase, CLI table, Configuration section, and new Task splitting (--task-sizenf) + combined sections
- **README.md**: Added `--task-sizenf` to Features, Configuration table, Usage examples (including combined GB+NF), and CLI options; corrected `TASK_SIZEGB` default from `100` to `0`

## [v02-00-07] - 2026-11-29

### Added
- **TASK_SIZENF splitting** — new env var `TASK_SIZENF` and CLI flag `--task-sizenf N` to split tasks by maximum file count per chunk (complements existing `TASK_SIZEGB` which splits by size)
  - `chunk_by_files()` function mirrors `chunk_subtree()` pattern: counts files per immediate child subtree, first-fit-decreasing grouping with rsync include/exclude filters
  - Both can run independently or together (GB pass runs first, NF on remaining)
  - Distinct `GB`/`NF` markers distinguish which mechanism split a task in worker logs

## [v02-00-05] - 2026-11-29

### Changed
- **Task splitting (`--task-sizegb`) is now disabled by default** (was 100 GB)
  - Tasks are no longer auto-chunked unless `--task-sizegb N` is explicitly passed or `TASK_SIZEGB` env var is set to a positive value

## [Unreleased]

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
