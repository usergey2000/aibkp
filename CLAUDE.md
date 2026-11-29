# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

This repository contains a parallel rsync backup system:

1. **ai-backup.sh** - Bash implementation with parallel workers

## Key Architecture

**Three-phase execution:**
1. **Expand** - Walks directory tree to build task queue (one task per directory up to --depth, plus root folder). Optionally splits tasks exceeding `--task-sizegb` or `--task-sizenf` using `chunk_subtree()` (by size) or `chunk_by_files()` (by file count), both grouping immediate children and emitting rsync include/exclude filters.
2. **Pool** - Drives tasks through a controlled worker pool (max concurrency defined by --jobs)
3. **Analyse** - Scans task logs for rsync errors, parsing both plain numbers and human-readable suffixes (K/M/G/T) from rsync `-h` output

**Worker strategy:**
- Root task (level 0): Non-recursive (`--dirs`) for immediate children
- Non-recursive (`--dirs`) for directories shallower than MAX_DEPTH
- Recursive (`-r`) for directories at exactly MAX_DEPTH (to cover full subtree)

**Job limiting:**
- `--jobs N` limits the maximum number of concurrent rsync operations
- Tasks are claimed atomically using `ln`/`mv` on task files
- Running PIDs are tracked and controlled to respect the job limit

**Task splitting (--task-sizegb):**
- When `--task-sizegb N` is specified, any task whose content exceeds N GB is split into chunks of ≤ N GB
- Each chunk becomes a sub-task with rsync include/exclude filters for its assigned children
- Sub-tasks are flagged in their log output as `CHUNKED subtask`
- A single oversized file gets its own chunk regardless of size threshold

## Commands

```bash
# Run the Bash version
./ai-backup.sh [--dry-run] [--jobs N] [--depth N] [--task-sizegb N] [--task-sizenf N]

# Validate syntax
bash -n ai-backup.sh

# Show help
./ai-backup.sh --help
```

### Command-line options

| Option | Description |
|--------|-------------|
| `--dry-run` | Show what would be done without making changes |
| `--jobs N` | Number of parallel workers (default: 80% of available cores) |
| `--depth N` | Maximum directory depth to process (auto-detected if omitted) |
| `--task-sizegb N` | Split any task exceeding N GB into chunks of ≤ N GB each |
| `--task-sizenf N` | Split any task with more than N files into chunks of ≤ N files each (complements --task-sizegb) |

## Configuration

Key environment/script constants:
- `BACKUP_JOBS` - Array of "source|destination" pairs (e.g., `./src|/dest ./src2|server:/path`)
- `RSYNC_OPTS` - rsync flags: `-lptgoDzhHAs --delete-after -v --numeric-ids` (defaults include `-X` for xattrs, `-h` for human-readable output)
- `WEEKDAY_FILTER` / `SATURDAY_FILTER` - Directory patterns to exclude based on day of week
- `LOG_DIR` - Per-task logs: `${LOG_DIR:-./bkplog-${SCRIPT_NAME}}`
- `TASK_SIZEGB` / `TASK_SIZENF` - Task splitting thresholds (default `0` = disabled; override via env var or CLI)

## Log filenames

Each task produces a log file named `{task_filename}_{TSgb}.log`:

- `{task_filename}` is the queue task ID (e.g., `task_0042`)
- `{TS}` is the transfer size in GB, rounded to the nearest integer (literal `gb` suffix)
- The script parses both plain bytes and rsync `-h` human-readable suffixes (K/M/G/T)

Example: `task_0042_5gb.log` (5 GB transferred)

## Task splitting (--task-sizegb)

When `--task-sizegb N` is specified, any task whose content exceeds N GB is split into subtasks:

- **`chunk_subtree()`** groups immediate children by cumulative size (first-fit decreasing), each chunk bounded to ≤ N GB
- A single file larger than the threshold gets its own chunk regardless of size
- Each chunk emits an rsync include/exclude filter line for its assigned children
- Sub-tasks are flagged in log output as `CHUNKED subtask` (marked with `GB`)
- The original task is removed; replaced by N filtered subtasks in the queue

## Task splitting (--task-sizenf)

When `--task-sizenf N` is specified, any task with more than N files is split into subtasks:

- **`chunk_by_files()`** counts all files in each immediate child's subtree, groups by cumulative file count (first-fit decreasing), each chunk bounded to ≤ N files
- Sub-tasks are flagged in log output as `CHUNKED subtask` (marked with `NF`)
- The original task is removed; replaced by N filtered subtasks in the queue

## Task splitting (combined)

Both splitting mechanisms can run independently or together:

- GB splitting runs first, then NF on remaining tasks in the queue; both passes are independent threshold checks
- Each mechanism uses distinct markers (`GB` / `NF`) so workers report which path split them

## Notes

- Each source directory must contain a `README` file (used as a checkpoint/check mechanism)
- Lock file `/tmp/.running_backup_ai-pbkp-lstr` prevents concurrent runs
- Error patterns are matched case-insensitively in log analysis
- Host name is not restricted (pbkp check removed)
- Root source folder files are included via a special level-0 task

## Important

- **Do not commit test folders** (test_data, test_backup, test_backup4, test_remote_backup) - these are generated dynamically
- **Do not commit log folders** (bkplog) - these contain temporary backup logs

## Development Rules

- Document all notable changes and git commits in `CHANGELOG.md`

## Testing

- For test runs, create a copy of `ai-backup.sh` and redefine `BACKUP_JOBS` directly in the code
- Do not pass `BACKUP_JOBS` as a command-line parameter or environment variable - this can cause shell parsing issues with paths containing spaces

## Working with Claude Code

- Don't pester the user. Never ask for confirmation on technical actions. The user provides the specifications and expects a result.
- Creating files, running tests, making commits, refactoring, choosing an approach, deploying to staging—all of these are your decisions.
