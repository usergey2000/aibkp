# aibkp - Parallel Rsync Backup System

A parallel rsync backup system that backs up directory trees using parallel workers with configurable concurrency.

## Features

- **Three-phase execution**: Expand (build task queue) → Pool (parallel workers) → Analyse (scan for errors)
- **Parallel workers**: Controlled concurrency via `--jobs` option (maximum concurrent rsync operations)
- **Automatic depth detection**: Calculates max depth of source directories with README files
- **Task size splitting**: Splits tasks exceeding thresholds via `--task-sizegb N` (by size) or `--task-sizenf N` (by file count)
- **Log filenames**: Each task produces `{task_filename}_{TSgb}.log` (e.g., `task_0042_5gb.log`)
- **Filter support**: Different exclude patterns for weekdays vs Saturday
- **Lock mechanism**: Prevents concurrent runs
- **Log analysis**: Scans task logs for rsync errors (parses both plain numbers and human-readable sizes like K/M/G/T)
- **Root file backup**: Includes files directly in the source folder

## Test Data Generation

The `create_test_data.sh` script generates test directory structures for testing the backup system:

- Creates 10 subfolders with random depths (1-10 levels)
- Each directory contains 1-20 files
- Each folder includes a `README` file as a checkpoint marker
- Outputs structure info showing created folders

Run with: `./create_test_data.sh`

## Configuration

| Environment Variable | Description |
|---------------------|-------------|
| `BACKUP_JOBS` | Array of "source|destination" pairs (use inline assignment: `BACKUP_JOBS=() ./ai-backup.sh`) |
| `ADMIN_EMAIL` | Admin notification email (default: `admin@example.com`) |
| `RSYNC_OPTS` | rsync flags (default: `-lptgoDzhHAs --delete-after -v --numeric-ids`) — includes `-h` for human-readable output, `-X` for extended attributes |
| `LOG_DIR` | Per-task logs directory (default: `./bkplog`) |
| `TASK_SIZEGB` | Chunk size threshold in GB (default: `0`; set to a positive value to enable chunking) |
| `TASK_SIZENF` | Maximum files per chunk (default: `0`; set to a positive value to enable file-count chunking) |
| `WEEKDAY_FILTER` | Directory patterns to exclude on weekdays (default: `aard|climlab_scratch`) |
| `SATURDAY_FILTER` | Directory pattern to exclude on Saturday (default: `aard`) |

## Usage

```bash
# Basic backup (uses 80% of available cores automatically)
./ai-backup.sh

# With custom concurrency and depth
./ai-backup.sh --jobs 20 --depth 5

# Split tasks larger than 1 GB into chunks
./ai-backup.sh --task-sizegb 1

# Split tasks with more than 100 files into file-count chunks
./ai-backup.sh --task-sizenf 100

# Combine both (GB splitting runs first, then NF)
./ai-backup.sh --task-sizegb 50 --task-sizenf 200

# Dry run (no changes made)
./ai-backup.sh --dry-run --jobs 20 --depth 5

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

## Log filenames

Each backup task produces a log file named `{task_filename}_{TSgb}.log`:

- `{task_filename}` is the queue task ID (e.g., `task_0042`)
- `{TS}` is the transfer size in GB, rounded to the nearest integer (literal `gb` suffix)

## Examples

```bash
# Backup multiple source directories (note: use inline assignment, not export)
BACKUP_JOBS=("/data|/backup/data" "/projects|/backup/projects") ./ai-backup.sh --jobs 20 --depth 5
```

## Requirements

- Bash 4.0+
- rsync
- fd (fast directory finder)
- flock (for atomic task processing)

## Notes

- Each source directory must contain a `README` file (used as a checkpoint/check mechanism)
- Lock file prevents concurrent runs: `/tmp/.running_backup_<script_name>`
- Error patterns are matched case-insensitively in log analysis
- The `--jobs` option limits the maximum number of concurrent rsync operations
- Files in the root source folder are included in the backup
