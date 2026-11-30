#!/bin/bash
#
# Parallel rsync backup system
# Implements three-phase execution:
#   1. Expand - Walk directory tree to build task queue
#   2. Pool   - Drive tasks through fixed-size worker pool
#   3. Analyse - Scan task logs for rsync errors
#

set -euo pipefail

# ====== Configuration =====
ADMIN_EMAIL="admin@example.com"
DATE="$(date +%Y%m%d)"
HOSTNAME="$(hostname -s)"
# Source|destination pairs (array of "source;destination" strings)
# Default: local backup and remote backup to localhost
# Remote format: server:path (rsync will use SSH for remote destinations)
# Example: BACKUP_JOBS=("./src|/dest" "server:/path|/local/dest") ./ai-backup.sh
# Or use a wrapper script that sets the array before sourcing
# Note: Array cannot be exported from shell environment, so use string fallback
#
BACKUP_JOBS=("${BACKUP_JOBS[@]+"${BACKUP_JOBS[@]}"}")
if [[ ${#BACKUP_JOBS[@]} -eq 0 ]] && [[ -n "${BACKUP_JOBS:-}" ]]; then
    # BACKUP_JOBS is a string (from export), parse it
    IFS=';' read -ra BACKUP_JOBS <<< "${BACKUP_JOBS:-}"
fi

if [[ ${#BACKUP_JOBS[@]} -eq 0 ]]; then
    #BACKUP_JOBS=("./test_data|localhost:$PWD/test_remote_backup/test_data")
    BACKUP_JOBS=("./test_data|$PWD/test_remote_backup/test_data")
    #BACKUP_JOBS=("/lstr/sahara/archive/metis_home/serguei4|/scratch/aibkp/serguei4")
    #BACKUP_JOBS=("/lstr/sahara|/raid60/metis_lstr_yesterday")
    #BACKUP_JOBS=("/lstr/sahara|/raid60/metis_lstr_yesterday")
    #BACKUP_JOBS=("/lstr/sahara|/raid60/metis_lstr_yesterday")
    #BACKUP_JOBS=("/lstr/sahara|/raid60/metis_lstr_yesterday")
    #BACKUP_JOBS=("/lstr/sahara|/raid60/metis_lstr_yesterday")
    #BACKUP_JOBS=("/lstr/sahara|/raid60/metis_lstr_yesterday")
    #BACKUP_JOBS=("/lstr/sahara|/raid60/metis_lstr_yesterday")
    #BACKUP_JOBS=("/lstr/sahara|/raid60/metis_lstr_yesterday")
    #BACKUP_JOBS=("/lstr/sahara|/raid60/metis_lstr_yesterday")
    #BACKUP_JOBS=("/lstr/sahara|/raid60/metis_lstr_yesterday")
    #BACKUP_JOBS=("/lstr/sahara|/raid60/metis_lstr_yesterday")
    #BACKUP_JOBS=("/lstr/sahara|/raid60/metis_lstr_yesterday")
    #BACKUP_JOBS=("/lstr/sahara|/raid60/metis_lstr_yesterday")
    #BACKUP_JOBS=("/lstr/sahara|/raid60/metis_lstr_yesterday")
    #BACKUP_JOBS=("/lstr/sahara|/raid60/metis_lstr_yesterday")
    #BACKUP_JOBS=("/lstr/sahara|/raid60/metis_lstr_yesterday")
fi

# rsync flags
RSYNC_OPTS="-lptgoDzhHAs --delete-after -v --numeric-ids"

# Maximum task size in GB before chunking (0 = disabled; override via env var or --task-sizegb)
TASK_SIZEGB="${TASK_SIZEGB:-0}"

# Maximum number of files per chunk when splitting (0 = disabled; override via env var)
TASK_SIZENF="${TASK_SIZENF:-0}"

SCRIPT_NAME=$(basename "$0" .sh)

# Directory patterns to exclude (weekdays vs Saturday)
WEEKDAY_FILTER="aard|climlab_scratch"
SATURDAY_FILTER="aard"

# Log directory - default to user's home if not explicitly set
LOG_DIR="${LOG_DIR:-/local/home/root/lstrbkp/bkplog-${SCRIPT_NAME}}"

# Cached xattr support results: keyed by destination path
declare -A XATTR_CACHE=()

# Cached remote core counts: keyed by hostname
declare -A CORE_CACHE=()

# ====== Helper Functions =====

# Function to get core count from a host (local or remote) - with caching
get_host_cores() {
    local host="$1"
    if [[ -n "${CORE_CACHE[$host]+x}" ]]; then
        echo "${CORE_CACHE[$host]}"
        return
    fi
    local cores=4
    if [[ "$host" == "localhost" ]] || [[ "$host" == "127.0.0.1" ]] || [[ "$host" == "$(hostname)" ]]; then
        cores=$(nproc 2>/dev/null || echo 4)
    else
        # SSH to remote host and get core count
        cores=$(ssh -o ConnectTimeout=5 -o BatchMode=yes "$host" "nproc" 2>/dev/null | head -1 || true)
        cores="${cores:-4}"
    fi
    # Validate cores is a positive integer
    if [[ "$cores" =~ ^[0-9]+$ ]] && [[ "$cores" -gt 0 ]]; then
        CORE_CACHE[$host]=$cores
        echo "$cores"
    else
        CORE_CACHE[$host]=4
        echo 4
    fi
}

# Check if destination supports rsync -X option (extended attributes)
# Returns "yes" if supported, "no" otherwise
# Result is cached to avoid repeated SSH/hardware probes
check_rsync_xattr_support() {
    local dest_dir="$1"

    # Return cached result if available
    if [[ -n "${XATTR_CACHE[$dest_dir]+x}" ]]; then
        echo "${XATTR_CACHE[$dest_dir]}"
        return
    fi

    local result="no"

    # Check if rsync supports -X first
    local rsync_help
    rsync_help=$(rsync --help 2>&1 | grep '\-X, --xattrs' || true)
    if [[ -z "$rsync_help" ]]; then
        XATTR_CACHE[$dest_dir]="no"
        log_info "rsync does not support -X"
        echo "no"
        return 0
    fi

    # Parse destination to check if remote
    local remote_host=""
    if [[ "$dest_dir" =~ ^([^:]+):(.+)$ ]]; then
        remote_host="${BASH_REMATCH[1]}"
        dest_dir="${BASH_REMATCH[2]}"
    fi

    local test_dir="${dest_dir}/.rsync_xattr_test_$$"

    # Create test directory (local or remote)
    if [[ -z "$remote_host" ]]; then
        # Local destination
        if ! mkdir -p "$test_dir" 2>/dev/null; then
            XATTR_CACHE[$dest_dir]="no"
            log_info "Cannot create test directory $test_dir"
            echo "no"
            return 0
        fi
    else
        # Remote destination - escape single quotes for SSH command
        local escaped_dir
        escaped_dir="${dest_dir//\'/\'\\\'\'}"
        if ! ssh -o BatchMode=yes "$remote_host" "mkdir -p '${escaped_dir}'" 2>/dev/null; then
            XATTR_CACHE[$dest_dir]="no"
            log_info "Cannot create test directory $test_dir on remote host"
            echo "no"
            return 0
        fi
    fi

    # Try to set an extended attribute
    if [[ -z "$remote_host" ]]; then
        # Local
        if setfattr -n user.test -v "test" "$test_dir" 2>/dev/null; then
            if rsync -X --dry-run "$test_dir"/ "$test_dir"/backup >/dev/null 2>&1; then
                result="yes"
            fi
        fi
    else
        # Remote - use SSH to run commands
        local escaped_dir
        escaped_dir="${dest_dir//\'/\'\\\'\'}"
        local escaped_test
        escaped_test="${test_dir//\'/\'\\\'\'}"
        if ssh -o BatchMode=yes "$remote_host" "setfattr -n user.test -v 'test' '${escaped_test}'" 2>/dev/null; then
            if ssh -o BatchMode=yes "$remote_host" "rsync -X --dry-run '${escaped_test}'/' '${escaped_test}'/backup" >/dev/null 2>&1; then
                result="yes"
            fi
        fi
    fi

    # Cleanup (local or remote)
    if [[ -z "$remote_host" ]]; then
        rm -rf "$test_dir" 2>/dev/null || true
    else
        local escaped_test
        escaped_test="${test_dir//\'/\'\\\'\'}"
        ssh -o BatchMode=yes "$remote_host" "rm -rf '${escaped_test}'" 2>/dev/null || true
    fi

    # Cache and return result
    XATTR_CACHE[$dest_dir]="$result"
    log_info "Result: $result"
    echo "$result"
}

# Calculate minimum cores across all hosts in BACKUP_JOBS
calculate_min_cores() {
    local min_cores
    min_cores=$(nproc 2>/dev/null || echo 4)

    # Parse BACKUP_JOBS to extract remote hosts
    for job in "${BACKUP_JOBS[@]}"; do
        IFS='|' read -r src dest <<< "$job"
        # Extract host from destination (format: server:path or just path for local)
        if [[ "$dest" =~ ^([^:]+): ]]; then
            local host="${BASH_REMATCH[1]}"
            cores=$(get_host_cores "$host")
            if [[ $cores -lt $min_cores ]]; then
                min_cores=$cores
            fi
        fi
    done
    echo "$min_cores"
}

# Default concurrency (80% of minimum cores across all hosts)
MIN_CORES=$(calculate_min_cores)
MAX_JOBS=$((MIN_CORES * 4 / 5))
if [[ $MAX_JOBS -lt 1 ]]; then
    MAX_JOBS=1
fi

# Lock file to prevent concurrent runs (use script name without extension)
LOCK_FILE="/tmp/.running_backup_${SCRIPT_NAME}"

# Global log file (defined after SCRIPT_NAME is set)
GLOBAL_LOG="${LOG_DIR}/${SCRIPT_NAME}_$(date '+%Y%m%d_%H%M%S').sum"

# Check for fd (fast directory finder) dependency
check_fd_dependencies() {
    if ! command -v fd &> /dev/null; then
        log_error "Command 'fd' not found. Please install the fd-find package:"
        log_error "  sudo apt-get install fd-find  # Debian/Ubuntu"
        log_error "  sudo yum install fd-find      # RHEL/CentOS"
        log_error "  brew install fd               # macOS"
        exit 1
    fi

    # Verify fd version (requires fd 8.0+ for --min-depth)
    local fd_version
    fd_version=$(fd --version | head -1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
    if [[ -n "$fd_version" ]]; then
        local major
        major=$(echo "$fd_version" | cut -d. -f1)
        if [[ $major -lt 8 ]]; then
            log_error "fd version $fd_version found, but version 8.0+ is required"
            log_error "Please update fd-find package"
            exit 1
        fi
    fi
}

# ====== Logging =====
log() {
    local level="$1"
    shift
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [$level] $*" >&2
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [$level] $*" >> "$GLOBAL_LOG"
}

log_info() { log "INFO" "$@"; }
log_error() { log "ERROR" "$@"; }

# Check if today is Saturday (ISO: 1=Mon ... 7=Sun, 6=Saturday)
is_saturday() {
    [[ $(date +%u) -eq 6 ]]
}

# Get appropriate filter based on day of week
get_filter() {
    if is_saturday; then
        echo "$SATURDAY_FILTER"
    else
        echo "$WEEKDAY_FILTER"
    fi
}

# Escape single quotes in a string for safe embedding in SSH/eval commands
escape_single_quotes() {
    local str="$1"
    echo "${str//\'/\'\\\'\'}"
}

# Calculate the depth of a directory tree (max depth) - OPTIMIZED
# Uses fd with --max-depth and wc -l instead of bash loops
calculate_depth() {
    local src_dir="$1"
    local max_depth=0

    # Find deepest directory using fd's depth info
    max_depth=$(fd --type directory --min-depth 1 --max-depth 100 . "$src_dir" 2>/dev/null | \
        sed "s|^[^/]*||" | tr -cd '/' | wc -L)

    # Return at least 1, or 0 if no directories found
    if [[ $max_depth -eq 0 ]]; then
        echo 1
    else
        echo "$max_depth"
    fi
}

# ====== Lock Management =====

acquire_lock() {
    if [[ -f "$LOCK_FILE" ]]; then
        local pid
        pid=$(cat "$LOCK_FILE" 2>/dev/null)
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            log_error "Backup already running (PID: $pid)"
            log "Backup at $HOSTNAME @ $DATE: Lock file $LOCK_FILE is present; assume the previous backup is still running; exit"
            echo "FYI" | mailx -s "Backup at $HOSTNAME @ $DATE: Lock file $LOCK_FILE is present; assume the previous backup is still running; exit"  ${ADMIN_EMAIL}
            exit 1
        fi
        # Stale lock file, remove it
        rm -f "$LOCK_FILE"
    fi
    echo $$ > "$LOCK_FILE"
    trap release_lock EXIT
}

release_lock() {
    rm -f "$LOCK_FILE"
}

# ====== Phase 1: Expand - Build Task Queue =====

build_task_queue() {
    local src_dir="$1"
    local dest_dir="$2"
    local depth="$3"
    local task_dir="$4"
    local rsync_opts="$5"
    local task_size_gb="${6:-0}"  # optional: max GB per chunk (0 = no splitting)
    local task_size_nf="${7:-0}"  # optional: max files per chunk (0 = no splitting)

    # Canonicalize the source to an absolute path ONCE, up front. This lets fd
    # emit absolute paths below, so the per-directory loop no longer needs
    # cd/pwd/dirname/basename subshells (previously ~3 fork/exec per directory).
    src_dir=$(cd "$src_dir" && pwd)

    # Create a task directory with unique task files
    rm -rf "$task_dir"
    mkdir -p "$task_dir"

    # Add source directory itself as a task (for files directly in source)
    local task_file="${task_dir}/task_$(printf '%06d' 0)"
    echo "0|$src_dir|$dest_dir|$rsync_opts|" > "$task_file"
    local task_id=1

    # OPTIMIZED: Use fd to get all directories at once, calculate depths using sed/awk
    # instead of bash string manipulation in a loop
    local src_len=${#src_dir}

    # Get all directories with their depth in one fd pass
    local max_depth=$((depth + 1))
    local SRCFILTER
    SRCFILTER=$(get_filter)

    # Anchor the grep filter to directory boundaries (^ or / prefix, / or $ suffix)
    # so that partial matches (e.g. "myclimlab_scratch_foo") are not excluded
    local filter_pattern="(^|/)$SRCFILTER(/|$)"

    while IFS= read -r dir; do
        # Calculate depth by counting slashes after removing src_dir prefix
        local rel_path="${dir#$src_dir}"
        rel_path="${rel_path#/}"
        # Strip trailing slash if present
        rel_path="${rel_path%/}"

        # Use parameter expansion to count slashes (faster than tr | wc)
        local rel_depth="${rel_path//[^\/]/}"
        rel_depth=${#rel_depth}

        # Only include directories up to and including the specified depth
        if [[ $rel_depth -le $depth ]]; then
            # Ensure dest_path has proper path separator
            local dest_path
            if [[ "$rel_path" == "" ]]; then
                dest_path="$dest_dir"
            else
                dest_path="$dest_dir/$rel_path"
            fi
            # Source path is already absolute: fd was started with an absolute
            # src_dir, so no per-directory cd/pwd/dirname/basename is needed.
            local abs_src_dir
            abs_src_dir="$dir"
            task_file="${task_dir}/task_$(printf '%06d' $task_id)"
            echo "$rel_depth|$abs_src_dir|$dest_path|$rsync_opts|" > "$task_file"
            ((task_id++)) || true
        fi
    done < <(fd -u --type directory --min-depth 1 --max-depth "$max_depth" . "$src_dir" 2>/dev/null | sort | grep -vE "$filter_pattern" || true)

    # Post-process: split any tasks whose content exceeds TASK_SIZEGB
    if [[ "$task_size_gb" -gt 0 ]]; then
        local max_bytes=$((task_size_gb * 1073741824))
        while IFS= read -r task_file; do
            [[ -f "$task_file" ]] || continue
            local task_line
            task_line=$(cat "$task_file")
            local t_src t_dest t_level
            IFS='|' read -r t_level t_src t_dest _ <<< "$task_line"

            # Calculate total size of content in this task's subtree
            local total_content=0
            if [[ -d "$t_src" ]]; then
                total_content=$(find "$t_src" -maxdepth 1 -type f -exec stat -c%s {} + 2>/dev/null | awk '{s+=$1} END {print s+0}')
            fi

            if [[ $total_content -le $max_bytes ]]; then
                continue  # no splitting needed for this task
            fi

            # Get include/exclude filter lines from chunk_subtree; capture split count on stderr
            local chunk_lines num_chunks
            local tmp_split_count
            tmp_split_count=$(mktemp)
            chunk_lines=$(chunk_subtree "$t_src" "$max_bytes" 2>"$tmp_split_count") || true
            num_chunks=$(grep -oP '__split__:\K[0-9]+' "$tmp_split_count" 2>/dev/null || echo 0)
            rm -f "$tmp_split_count"
            if [[ $num_chunks -le 1 ]]; then
                continue  # nothing to split into
            fi

            # Remove original task and create split tasks with include/exclude filters
            rm -f "$task_file"
            local chunk_idx=0
            while IFS= read -r filter_line; do
                [[ -z "$filter_line" ]] && continue
                ((chunk_idx++)) || true
                local split_task="${task_dir}/task_$(printf '%06d' $task_id)"
                task_id=$((task_id + 1))
                # Write: level|src|dest|rsync_opts_with_filter|GB (marked as split by GB)
                echo "${t_level}|${t_src}|${t_dest}|${rsync_opts} ${filter_line}|GB" > "$split_task"
            done <<< "$chunk_lines"
        done < <(find "$task_dir" -name "task_*" -type f 2>/dev/null | sort)
    fi

    # Post-process: split any tasks with too many files (by file count threshold)
    if [[ "$task_size_nf" -gt 0 ]]; then
        while IFS= read -r task_file; do
            [[ -f "$task_file" ]] || continue
            local task_line
            task_line=$(cat "$task_file")
            local t_src t_dest t_level
            IFS='|' read -r t_level t_src t_dest _ <<< "$task_line"

            # Count files in this task's subtree (immediate children only)
            local total_files=0
            if [[ -d "$t_src" ]]; then
                total_files=$(find "$t_src" -maxdepth 1 \( -type f -o -type d \) | wc -l)
            fi

            if [[ $total_files -le $task_size_nf ]]; then
                continue  # no splitting needed for this task
            fi

            # Get include/exclude filter lines from chunk_by_files; capture split count on stderr
            local chunk_lines num_chunks
            local tmp_split_count
            tmp_split_count=$(mktemp)
            chunk_lines=$(chunk_by_files "$t_src" "$task_size_nf" 2>"$tmp_split_count") || true
            num_chunks=$(grep -oP '__split__:\K[0-9]+' "$tmp_split_count" 2>/dev/null || echo 0)
            rm -f "$tmp_split_count"
            if [[ $num_chunks -le 1 ]]; then
                continue  # nothing to split into
            fi

            # Remove original task and create split tasks with include/exclude filters
            rm -f "$task_file"
            local chunk_idx=0
            while IFS= read -r filter_line; do
                [[ -z "$filter_line" ]] && continue
                ((chunk_idx++)) || true
                local split_task="${task_dir}/task_$(printf '%06d' $task_id)"
                task_id=$((task_id + 1))
                # Write: level|src|dest|rsync_opts_with_filter|NF (marked as split by NF)
                echo "${t_level}|${t_src}|${t_dest}|${rsync_opts} ${filter_line}|NF" > "$split_task"
            done <<< "$chunk_lines"
        done < <(find "$task_dir" -name "task_*" -type f 2>/dev/null | sort)
    fi
}

# ====== Phase 2: Pool - Worker Pool Management =====

# chunk_subtree -- split a directory's content by total size threshold
# Walks all files in a source tree, groups immediate children into chunks
# so each chunk transfers at most max_bytes worth of data.
# Returns the number of new task lines written to stdout (each line is an
# rsync include/exclude filter list separated by "|").
chunk_subtree() {
    local src_dir="$1"
    local max_bytes="$2"

    # Collect total size for each immediate child directory or file
    local tmp_entries
    tmp_entries=$(mktemp)

    local is_file_root=0
    local children
    children=$(find "$src_dir" -maxdepth 1 -not -path "$src_dir" \( -type f -o -type d \) -print0 2>/dev/null)
    if [[ -z "$children" ]]; then
        rm -f "$tmp_entries"
        return 0
    fi

    # Check if this is a root-level task (immediate files present = --dirs mode)
    while IFS= read -r -d '' child; do
        if [[ -f "$child" ]]; then
            is_file_root=1
            break
        fi
    done <<< "$children"

    # Build array of "name\tsize" per immediate child (use stat for real sizes)
    local tmp_sizes
    tmp_sizes=$(mktemp)
    while IFS= read -r -d '' child; do
        [[ "$child" == "$src_dir" ]] && continue
        local csize=0
        if [[ -f "$child" ]]; then
            csize=$(stat -c%s "$child" 2>/dev/null || echo 0)
        elif [[ -d "$child" ]]; then
            # Sum all files in subtree
            csize=$(find "$child" -type f -exec stat -c%s {} + 2>/dev/null | awk '{s+=$1} END {print s+0}')
        fi
        printf '%s\t%s\n' "$(basename "$child")" "$csize" >> "$tmp_sizes"
    done < <(find "$src_dir" -maxdepth 1 -not -path "$src_dir" \( -type f -o -type d \) -print0 2>/dev/null)

    local total_bytes=0
    while IFS=$'\t' read -r _name sz; do
        total_bytes=$((total_bytes + sz))
    done < "$tmp_sizes"

    if [[ $total_bytes -le $max_bytes ]]; then
        rm -f "$tmp_entries" "$tmp_sizes"
        return 0  # no splitting needed
    fi

    local num_chunks=$(( (total_bytes + max_bytes - 1) / max_bytes ))

    # Group child names into chunks via cumulative size accumulation
    local tmp_chunks
    tmp_chunks=$(mktemp)
    for ((c=0; c<num_chunks; c++)); do
        echo "" >> "$tmp_chunks"
    done

    # Assign each child to a chunk: fits in current, or overflows to next
    local acc=0 chunk_idx=0
    while IFS=$'\t' read -r name sz; do
        if [[ $acc -eq 0 ]]; then
            acc=$sz
        elif [[ $((acc + sz)) -le $max_bytes ]]; then
            acc=$((acc + sz))
        else
            ((chunk_idx++)) || true
            acc=$sz
        fi
        echo "$src_dir/$name" >> "${tmp_chunks}.${chunk_idx}"
    done < "$tmp_sizes"

    rm -f "$tmp_entries" "$tmp_sizes"

    # Output one rsync filter line per chunk, then return number of new tasks (num_chunks-1)
    for ((c=0; c<num_chunks; c++)); do
        local chunk_file="${tmp_chunks}.${c}"
        [[ -f "$chunk_file" ]] || continue

        local include_list=""
        local entries
        entries=$(cat "$chunk_file")
        while IFS= read -r entry; do
            [[ -z "$entry" ]] && continue
            local base
            base=$(basename "$entry")
            local parent_dir
            parent_dir=$(dirname "$entry" | sed "s|^${src_dir}/\?.*|.|")

            # Ensure "." is always first include for traversal
            if [[ $c -eq 0 ]]; then
                include_list="./"
            fi

            if [[ "$parent_dir" == "." ]]; then
                include_list="${include_list} --include='${base}'"
            else
                # Need parent path components so rsync can descend
                include_list="${include_list} --include='${parent_dir}' --include='${parent_dir}/${base}/'"
            fi

            if [[ -d "$entry" ]]; then
                include_list="${include_list} --exclude='*'"
            fi
        done <<< "$entries"

        echo " ${include_list}"
    done

    rm -f "${tmp_chunks}" "${tmp_chunks}".*
    echo "__split__:${num_chunks}" >&2
    return $((num_chunks - 1))
}

# chunk_by_files -- split a directory's content by maximum number of files per chunk
# Walks all immediate children in a source tree, groups them into chunks
# so each chunk transfers at most max_files worth of data.
# Returns the number of new task lines written to stdout (each line is an
# rsync include/exclude filter list separated by "|").
chunk_by_files() {
    local src_dir="$1"
    local max_files="$2"

    # Collect total size for each immediate child directory or file
    local tmp_sizes
    tmp_sizes=$(mktemp)

    local children
    children=$(find "$src_dir" -maxdepth 1 -not -path "$src_dir" \( -type f -o -type d \) -print0 2>/dev/null)
    if [[ -z "$children" ]]; then
        rm -f "$tmp_sizes"
        return 0
    fi

    # Build array of "name|file_count" per immediate child
    while IFS= read -r -d '' child; do
        [[ "$child" == "$src_dir" ]] && continue
        local fcount=0
        if [[ -f "$child" ]]; then
            fcount=1
        elif [[ -d "$child" ]]; then
            # Count all files in subtree (not limited to maxdepth 1)
            fcount=$(find "$child" -type f 2>/dev/null | wc -l)
        fi
        printf '%s\t%s\n' "$(basename "$child")" "$fcount" >> "$tmp_sizes"
    done < <(find "$src_dir" -maxdepth 1 -not -path "$src_dir" \( -type f -o -type d \) -print0 2>/dev/null)

    local total_files=0
    while IFS=$'\t' read -r _name sz; do
        total_files=$((total_files + sz))
    done < "$tmp_sizes"

    if [[ $total_files -le $max_files ]]; then
        rm -f "$tmp_sizes"
        return 0  # no splitting needed
    fi

    local num_chunks=$(( (total_files + max_files - 1) / max_files ))

    # Group child names into chunks via cumulative file count accumulation
    local tmp_chunks
    tmp_chunks=$(mktemp)
    for ((c=0; c<num_chunks; c++)); do
        echo "" >> "$tmp_chunks"
    done

    # Assign each child to a chunk: fits in current, or overflows to next
    local acc=0 chunk_idx=0
    while IFS=$'\t' read -r name fcount; do
        if [[ $acc -eq 0 ]]; then
            acc=$fcount
        elif [[ $((acc + fcount)) -le $max_files ]]; then
            acc=$((acc + fcount))
        else
            ((chunk_idx++)) || true
            acc=$fcount
        fi
        echo "$src_dir/$name" >> "${tmp_chunks}.${chunk_idx}"
    done < "$tmp_sizes"

    rm -f "$tmp_sizes"

    # Output one rsync filter line per chunk, then return number of new tasks (num_chunks-1)
    for ((c=0; c<num_chunks; c++)); do
        local chunk_file="${tmp_chunks}.${c}"
        [[ -f "$chunk_file" ]] || continue

        local include_list=""
        local entries
        entries=$(cat "$chunk_file")
        while IFS= read -r entry; do
            [[ -z "$entry" ]] && continue
            local base
            base=$(basename "$entry")
            local parent_dir
            parent_dir=$(dirname "$entry" | sed "s|^${src_dir}/\?.*|.|")

            # Ensure "." is always first include for traversal
            if [[ $c -eq 0 ]]; then
                include_list="./"
            fi

            if [[ "$parent_dir" == "." ]]; then
                include_list="${include_list} --include='${base}'"
            else
                # Need parent path components so rsync can descend
                include_list="${include_list} --include='${parent_dir}' --include='${parent_dir}/${base}/'"
            fi

            if [[ -d "$entry" ]]; then
                include_list="${include_list} --exclude='*'"
            fi
        done <<< "$entries"

        echo " ${include_list}"
    done

    rm -f "${tmp_chunks}" "${tmp_chunks}".*
    echo "__split__:${num_chunks}" >&2
    return $((num_chunks - 1))
}
FAILED_TASKS=""
ERROR_COUNT=0

process_task() {
    local task_file="$1"
    local log_dir="$2"
    local max_depth="$3"

    local task
    task=$(cat "$task_file")
    # Don't delete the .processing file here — the task's content is persisted to
    # $TMPDIR/taskcontent at claim time for the retry pass; the .processing file
    # itself is cleaned up at final exit.

    local level src dest rsync_opts task_size_gb
    IFS='|' read -r level src dest rsync_opts task_size_gb <<< "$task"
    task_size_gb="${task_size_gb:-0}"

    # Use worker_id based on task file number for consistent logging
    local task_basename="${task_file##*/}"
    # Handle both task_XXX and task_XXX.processing naming
    local worker_id="${task_basename%.processing}"
    worker_id="${worker_id#task_}"
    # Clean task filename (e.g. task_000042) used for log naming
    local task_filename="${task_basename%.processing}"

    # Initial log file used during rsync execution (renamed after transfer size is known)
    local tmp_log="$log_dir/${task_filename}.tmp.log"

    # Parse destination once and cache the result
    local remote_host="" remote_path="" is_remote=0
    if [[ "$dest" =~ ^([^:]+):(.+)$ ]]; then
        remote_host="${BASH_REMATCH[1]}"
        remote_path="${BASH_REMATCH[2]}"
        is_remote=1
    fi

    # Handle the root task (level 0) specially - non-recursive using --dirs
    # This backs up files and immediate subdirectories of the source folder (depth 1 only)
    # For subdirectories: -r for shallower (to include full subtree), -r for max depth
    if [[ "$level" -lt "$max_depth" ]]; then
        rsync_opts="$rsync_opts --dirs"
    else
        rsync_opts="$rsync_opts -r"
    fi

    # Log chunk info when this is a split subtask (GB or NF marker)
    if [[ "$task_size_gb" == "GB" || "$task_size_gb" == "NF" ]]; then
        local splitting_type="UNKNOWN"
        if [[ "$task_size_gb" == "GB" ]]; then
            splitting_type="TASK_SIZEGB"
        else
            splitting_type="TASK_SIZENF"
        fi
        log_info "Task $worker_id: CHUNKED subtask (content pre-split by $splitting_type)"
    fi

    # Build rsync options as string
    local rsync_opts_str="$rsync_opts"

    # Log the command (with rsync-path for remote)
    if [[ $is_remote -eq 1 ]]; then
        log_info "Task $worker_id: rsync $rsync_opts_str '$src/' '$dest'"
        local escaped_path
        escaped_path=$(escape_single_quotes "$remote_path")
        echo "Running: ssh -n $remote_host \"mkdir -p '$escaped_path' \" " >> "$tmp_log"
        echo "Running: rsync $rsync_opts_str '$src/' '$dest'" >> "$tmp_log"
    else
        log_info "Task $worker_id: rsync $rsync_opts_str '$src/' '$dest'"
        echo "Running: rsync $rsync_opts_str '$src/' '$dest'" >> "$tmp_log"
    fi
    echo "DEBUG: remote_path='$remote_path', is_remote=$is_remote" >> "$tmp_log"

    # Execute rsync with proper quoting of options array
    local rsync_args
    eval "rsync_args=($rsync_opts_str)"

    local result=0
    if [[ $is_remote -eq 1 ]]; then
        # Remote destination - create directory first via SSH, then rsync
        local escaped_path
        escaped_path=$(escape_single_quotes "$remote_path")
        ssh -n "$remote_host" "mkdir -p '$escaped_path'" 2>/dev/null || true
        rsync "${rsync_args[@]}" "$src/" "$dest/" >> "$tmp_log" 2>&1 || result=$?
    else
        # Local destination - create directory
        mkdir -p "$dest"
        rsync "${rsync_args[@]}" "$src/" "$dest/" >> "$tmp_log" 2>&1 || result=$?
    fi

    echo "Exit status: $result" >> "$tmp_log"

    # Extract total bytes from rsync output ("total size is N" or "total size is X[K|M|G|T]").
    # Handle both plain numbers and human-readable suffixes (rsync -h).
    local raw_total=""
    raw_total=$(grep -oE 'total size is [0-9]+\.?[0-9]*[KMGTP]?%'? "$tmp_log" | tail -1 | grep -oE '[0-9]+\.?[0-9]*[KMGTP]?' || true)

    local bytes_transferred=0
    if [[ -n "$raw_total" ]]; then
        # Parse number and optional suffix
        local num="${raw_total%%[KkMmGgTtPp]*}"
        local suffix="${raw_total##*[0-9.]}"
        case "${suffix^^}" in
            K) bytes_transferred=$(awk "BEGIN {printf \"%d\", $num * 1024}") ;;
            M) bytes_transferred=$(awk "BEGIN {printf \"%d\", $num * 1048576}") ;;
            G) bytes_transferred=$(awk "BEGIN {printf \"%d\", $num * 1073741824}") ;;
            T) bytes_transferred=$(awk "BEGIN {printf \"%d\", $num * 1099511627776}") ;;
            *) bytes_transferred="$(( num ))" ;;
        esac
    fi

    # Convert bytes to GB rounded to nearest integer
    local ts_gb=""
    if [[ $bytes_transferred -gt 0 ]]; then
        ts_gb=$(awk "BEGIN {printf \"%d\", int($bytes_transferred / 1073741824 + 0.5)}")
    else
        ts_gb="0"
    fi

    # Final log filename: taskfilename_TSgb.log (e.g. task_000042_5gb.log)
    local final_log="$log_dir/${task_filename}_${ts_gb}gb.log"

    # If tmp_log exists, rename it to the final name; otherwise create empty log
    if [[ -s "$tmp_log" ]]; then
        mv "$tmp_log" "$final_log"
    else
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] ${task_filename}_${ts_gb}gb  bytes_transferred=$bytes_transferred ($ts_gb GB)" > "$final_log"
    fi

    # Propagate exit code so caller's wait() picks it up
    return $result
}

run_worker_pool() {
    local task_dir="$1"
    local jobs="$2"
    local log_dir="$3"
    local max_depth="$4"
    local rsync_opts="$5"
    local mtime_days="${6:-0}"
    local failed_list_file="${7:-}"  # optional: write failed task names to this file

    # Compute mtime cutoff epoch if requested (only subdirs at depth > 0 are filtered)
    local mtime_cutoff=""
    if [[ "$mtime_days" -gt 0 ]]; then
        local now_s
        now_s=$(date +%s)
        mtime_cutoff=$((now_s - mtime_days * 86400))
    fi

    # Track failed tasks for the caller
    local -a failed_tasks=()

    # Store running PIDs
    local -a running_pids=()
    local -a running_task_files=()
    local task_count=0
    local total_tasks=0

    # Count total tasks first
    total_tasks=$(find "$task_dir" -name "task_*" -type f 2>/dev/null | wc -l)

    # Exit early if no tasks
    if [[ $total_tasks -eq 0 ]]; then
        log_info "run_worker_pool: total_tasks=$total_tasks, return 0"
        return 0
    fi

    # Pre-load the queue into an array ONCE. The main loop then advances a
    # pointer instead of re-running `find|head` over the directory for every
    # task (that was O(N^2); this is O(N)).
    local -a task_list=()
    local task_idx=0
    while IFS= read -r t; do
        [[ -n "$t" ]] && task_list+=("$t") || true
    done < <(find "$task_dir" -name "task_*" -type f ! -name "*.processing" 2>/dev/null | sort)

    while true; do
        # Get the next available task from the pre-loaded queue (an O(1) pointer
        # advance, instead of a per-task `find|head` directory scan).
        local task_file=""
        if [[ ${#running_pids[@]} -lt $jobs ]]; then
            while [[ $task_idx -lt ${#task_list[@]} ]]; do
                local candidate="${task_list[$task_idx]}"
                task_idx=$((task_idx + 1))
                if [[ -f "$candidate" ]]; then
                    task_file="$candidate"
                    break
                fi
            done
        fi

        if [[ -z "$task_file" ]] || [[ ! -f "$task_file" ]]; then
            # No more tasks to claim — done once the pre-loaded queue is exhausted
            if [[ $task_idx -ge ${#task_list[@]} ]]; then
                break
            fi
            # Wait for a worker to complete before trying again
            if [[ ${#running_pids[@]} -gt 0 ]]; then
                # Busy-wait with sleep for job completion
                local new_pids=()
                local new_task_files=()
                local i=0
                for pid in "${running_pids[@]}"; do
                    if ! kill -0 "$pid" 2>/dev/null; then
                        if ! wait "$pid" 2>/dev/null; then
                            # Track which task failed
                            failed_tasks+=("${running_task_files[$i]}")
                        fi
                    else
                        new_pids+=("$pid")
                        new_task_files+=("${running_task_files[$i]}")
                    fi
                    ((i++)) || true
                done
                running_pids=("${new_pids[@]+"${new_pids[@]}"}")
                running_task_files=("${new_task_files[@]+"${new_task_files[@]}"}")
                # Sleep briefly before checking for more tasks
                sleep 0.05
            else
                break
            fi
            continue
        fi

        # Claim the task. Claims are driven only by this single (serial) loop —
        # the workers never claim — so a plain atomic rename is sufficient and
        # the ln-based EEXIST handshake was redundant overhead.
        if mv "$task_file" "${task_file}.processing" 2>/dev/null; then
            task_file="${task_file}.processing"
        else
            # Already moved / gone (defensive); skip to the next task
            continue
        fi

        # Persist this task's content (fork-free) so the post-run retry can requeue
        # it by name — the per-job task_queue is deleted before that retry, so its
        # .processing files can no longer be read back.
        local tc_name="${task_file##*/}"
        tc_name="${tc_name%.processing}"
        local tc_content=""
        IFS= read -r tc_content < "$task_file" || true
        printf '%s\n' "$tc_content" > "$TMPDIR/taskcontent/$tc_name" 2>/dev/null || true

        # Mtime filter: skip dirs older than cutoff (depth > 0, NOT at max_depth)
        if [[ -n "$mtime_cutoff" ]]; then
            # The original task file no longer exists (it was renamed to
            # .processing on the claim above), so read the content from that.
            local task_content
            task_content=$(cat "$task_file" 2>/dev/null)
            local task_level task_src
            IFS='|' read -r task_level task_src _ <<< "$task_content"
            if [[ -n "$task_src" ]] && [[ $task_level -gt 0 ]] && [[ "$task_level" != "$max_depth" ]]; then
                local dir_mtime
                dir_mtime=$(stat -c%Y "$task_src" 2>/dev/null) || dir_mtime=0
                if [[ -z "$dir_mtime" ]]; then dir_mtime=0; fi
                local log_name
                log_name=$(basename "$task_src")
                [[ -z "$log_name" ]] && log_name="$task_src"
                if [[ $dir_mtime -lt $mtime_cutoff ]]; then
                    log_info "Skipping '$log_name': mtime $(date -d @$dir_mtime '+%Y-%m-%d %H:%M:%S') older than cutoff (mtime_days=$mtime_days)"
                    rm -f "$task_file" 2>/dev/null || true
                    continue
                fi
            fi
        fi

        # Start task in background
        ( process_task "$task_file" "$log_dir" "$max_depth" ) &
        local pid=$!
        running_pids+=($pid)
        running_task_files+=("$task_file")
        ((task_count++)) || true

        # If we've hit the job limit, wait for at least one to complete
        if [[ ${#running_pids[@]} -ge $jobs ]]; then
            # Wait for any one job to complete
            local new_pids=()
            local new_task_files=()
            local i=0
            for pid in "${running_pids[@]}"; do
                if ! kill -0 "$pid" 2>/dev/null; then
                    if ! wait "$pid" 2>/dev/null; then
                        failed_tasks+=("${running_task_files[$i]}")
                    fi
                else
                    new_pids+=("$pid")
                    new_task_files+=("${running_task_files[$i]}")
                fi
                ((i++)) || true
            done
            running_pids=("${new_pids[@]+"${new_pids[@]}"}")
            running_task_files=("${new_task_files[@]+"${new_task_files[@]}"}")
        fi
    done

    # Wait for all remaining jobs to complete
    local had_errors=0
    for pid in "${running_pids[@]}"; do
        if ! wait "$pid" 2>/dev/null; then
            had_errors=1
        fi
    done

    # Write failed tasks to caller output file (if requested)
    if [[ -n "${7:-}" ]] && { [[ $had_errors -eq 1 ]] || [[ ${#failed_tasks[@]} -gt 0 ]]; }; then
        for ft in "${failed_tasks[@]}"; do
            echo "$ft" >> "$7"
        done
        # Also add any .processing files still in the queue dir (claimed but never started)
        find "$(dirname "$ft")" -name "*.processing" -type f 2>/dev/null | while read -r p; do
            [[ ! -f "${p%.processing}" ]] && echo "$p" >> "$7"
        done
    fi

    # Report failed tasks to the caller
    if [[ $had_errors -eq 1 ]] || [[ ${#failed_tasks[@]} -gt 0 ]]; then
        for ft in "${failed_tasks[@]}"; do
            log_error "Task failed: $ft"
        done
        return 1
    fi

    return 0
}

# ====== Phase 3: Analyse - Scan Logs for Errors =====

analyse_logs() {
    local log_dir="$1"
    local error_count=0
    # Optional: write errored task basenames (task_XXXX) to this file (passed via $2)
    local err_task_file="${2:-}"

    log_info "Scanning logs for errors..."

    # Collect all log files once (serial — fast metadata op)
    local log_files=()
    for f in "$log_dir"/*_*.log; do
        [[ -f "$f" ]] && log_files+=("$f")
    done

    if [[ ${#log_files[@]} -eq 0 ]]; then
        log_info "No log files found to scan"
        return 0
    fi

    # Prepare errored-task list file (caller decides path, or skip)
    if [[ -n "$err_task_file" ]]; then
        : > "$err_task_file"
    fi

    # Compute concurrency: 80% of available cores (min 1)
    local cores
    cores=$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1)
    local workers=$(( cores * 80 / 100 ))
    [[ $workers -lt 1 ]] && workers=1

    local tmpdir
    tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/analyse_XXXXXX" 2>/dev/null || mktemp -d)

    # Parallel pass: compute each log's error count ONCE and store it.
    # (Previously the identical grep ran 3x per log: in the parallel scan, the
    #  errored-task pass, and the clean-log deletion loop.) Each chunk worker
    #  writes "count<TAB>path" lines to its own result file, so paths with
    #  spaces stay intact (tab-delimited) and no count is recomputed.
    local step=$(( (${#log_files[@]} + workers - 1) / workers ))
    [[ $step -lt 1 ]] && step=1
    local pids=()
    local chunk_idx
    for (( chunk_idx = 0; chunk_idx < ${#log_files[@]}; chunk_idx += step )); do
        local end=$(( chunk_idx + step ))
        [[ $end -gt ${#log_files[@]} ]] && end=${#log_files[@]}
        (
            res="$tmpdir/res_${chunk_idx}"
            : > "$res"
            for (( idx = chunk_idx; idx < end; idx++ )); do
                f="${log_files[$idx]}"
                c=$(grep -ciE "rsync error:|error:" "$f" 2>/dev/null) || c=0
                printf '%s\t%s\n' "${c:-0}" "$f" >> "$res"
            done
        ) &
        pids+=($!)
    done
    for pid in "${pids[@]}"; do
        wait "$pid" || true
    done

    # Aggregate the single-pass results (no re-grep)
    local -a err_paths=() clean_paths=()
    local count path
    while IFS=$'\t' read -r count path; do
        [[ -z "$path" ]] && continue
        count=${count:-0}
        error_count=$((error_count + count))
        if [[ "$count" -gt 0 ]]; then
            err_paths+=("$path")
        else
            clean_paths+=("$path")
        fi
    done < <(cat "$tmpdir"/res_* 2>/dev/null)

    # Write errored task names. Log format: task_XXXXX_NNNgb.log -> task_XXXXX
    # (the previous ${base%%_*} stripped from the FIRST underscore, yielding just "task")
    if [[ $error_count -gt 0 ]] && [[ -n "$err_task_file" ]]; then
        for path in "${err_paths[@]}"; do
            local base
            base=$(basename "$path")
            local task_name=""
            if [[ "$base" =~ ^(task_[0-9]{6})_[0-9]+gb\.log$ ]]; then
                task_name="${BASH_REMATCH[1]}"
            fi
            [[ -z "$task_name" ]] && continue
            if ! grep -qxF "${task_name}.processing" "$err_task_file" 2>/dev/null; then
                echo "${task_name}.processing" >> "$err_task_file"
            fi
        done
    fi

    rm -rf "$tmpdir"

    log_info "Found $error_count error(s) across ${#log_files[@]} log files"
    if [[ $error_count -gt 0 ]]; then
        log_error "Found $error_count error(s) in backup logs"
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [ERROR] Error Summary: $error_count error(s) found in backup logs" >> "$GLOBAL_LOG"
    else
        log_info "No errors found in backup logs"
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] Error Summary: No errors found" >> "$GLOBAL_LOG"
    fi

    # Delete clean (zero-error) logs; keep errored ones for debugging & retry
    local clean_count=0
    for path in "${clean_paths[@]}"; do
        rm -f "$path" 2>/dev/null && ((clean_count++)) || true
    done
    local kept_count=${#err_paths[@]}
    log_info "Log scan: kept $kept_count error logs (preserved for debugging), removed $clean_count clean logs"

    return $error_count
}

# ====== Signal Handling =====

# Forward signals to child processes and clean up
SIGNAL_RECEIVED=0
handle_signal() {
    SIGNAL_RECEIVED=1
    log_info "Received signal, cleaning up..."
    # Kill all remaining child processes
    local pids
    pids=$(jobs -p 2>/dev/null || true)
    if [[ -n "$pids" ]]; then
        kill $pids 2>/dev/null || true
        wait 2>/dev/null || true
    fi
    release_lock
    exit 1
}

trap handle_signal INT TERM

# ====== Help and Usage =====

usage() {
    cat <<EOF
Usage: $0 [--dry-run] [--jobs N] [--depth N] [--task-sizegb N] [--task-sizenf N] [--mtime N]

Options:
    --dry-run         Show what would be done without making changes
    --jobs N          Number of parallel workers (default: $MAX_JOBS)
    --depth N         Maximum directory depth to process (default: calculated from source)
    --task-sizegb N   Split large tasks into chunks of at most N GB (default: no splitting)
    --task-sizenf N   Split large tasks into chunks of at most N files (default: no splitting)
    --mtime N         Skip directories with mtime older than N days (0 = disabled, default)
    --help            Show this help message

Configuration (environment variables):
    BACKUP_JOBS       Array of "source;destination" pairs
    RSYNC_OPTS        rsync flags (default: $RSYNC_OPTS)
    LOG_DIR           Per-task logs directory (default: $LOG_DIR)
EOF
}

# Check if path is on Lustre filesystem with lustre.lov xattr
check_lustre_xattr() {
    local path="$1"
    local result="no"

    # Get the mount point for the path
    local mount_point
    mount_point=$(df "$path" 2>/dev/null | tail -1 | awk '{print $6}')

    # Check if it's a Lustre filesystem
    if mount | grep -q " lustre " && mount | grep "$mount_point" | grep -q " lustre "; then
        result="yes"
    fi
    log_info "Lustre lustre.lov xattr check for $path, result= $result"
    echo "$result"
}

# Build rsync options based on destination capabilities
# Arguments: dest, lustre_check_at_source (optional)
build_rsync_options() {
    local dest="$1"
    local lustre_at_src="${2:-no}"
    local opts="$RSYNC_OPTS"

    # Check if destination supports -X (extended attributes) - result is cached
    local xattr_support
    xattr_support=$(check_rsync_xattr_support "$dest")
    if [[ "$xattr_support" == "yes" ]] && [[ "$lustre_at_src" == "no" ]]; then
        opts="$opts -X"
        log_info "Applying -X for extended attributes preservation"
    else
        log_info "Skipping -X (lustre at source: $lustre_at_src, xattr_support: $xattr_support)"
    fi

    log_info "build_rsync_options:: Opts= $opts"
    echo "$opts"
}

# ====== Main =====

main() {
    # Check dependencies
    check_fd_dependencies

    local dry_run="false"
    local jobs="$MAX_JOBS"
    local depth=""
    local depth_specified="false"
    local task_size_gb="$TASK_SIZEGB"
    local task_size_nf="$TASK_SIZENF"
    local mtime_days=0
    local cmd_args="$*"

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run)
                dry_run="true"
                shift
                ;;
            --jobs)
                local specified_jobs="$2"
                if [[ $specified_jobs -gt $MAX_JOBS ]]; then
                    jobs="$MAX_JOBS"
                else
                    jobs="$specified_jobs"
                fi
                shift 2
                ;;
            --depth)
                depth="$2"
                depth_specified="true"
                shift 2
                ;;
            --task-sizegb)
                task_size_gb="$2"
                if [[ $task_size_gb -le 0 ]]; then
                    log_error "Task size must be a positive integer (GB)"
                    exit 1
                fi
                shift 2
                ;;
            --task-sizenf)
                task_size_nf="$2"
                if [[ $task_size_nf -le 0 ]]; then
                    log_error "Task size by file count must be a positive integer"
                    exit 1
                fi
                shift 2
                ;;
            --mtime)
                mtime_days="$2"
                if [[ $mtime_days -lt 0 ]]; then
                    log_error "Mtime must be a non-negative integer (days, 0 = disabled)"
                    exit 1
                fi
                shift 2
                ;;
            --help)
                usage
                exit 0
                ;;
            *)
                log_error "Unknown option: $1"
                usage
                exit 1
                ;;
        esac
    done


    # Acquire lock
    acquire_lock

    # Create log directory (keep previous global logs from other jobs)
    mkdir -p "${LOG_DIR}"
    # Unique TMPDIR per run — timestamped name for predictability (lock prevents concurrent runs)
    export TMPDIR="${LOG_DIR}/tmp-$(date +%s)"
    mkdir -p "$TMPDIR"
    mkdir -p "$TMPDIR/tlogs"
    # Per-task content store so failed tasks can be requeued on retry (the
    # per-job task_queue dirs are deleted before the retry runs).
    mkdir -p "$TMPDIR/taskcontent"
    #
    # Clean task logs only; do not use rm to avoid /bin/rm: Argument list too long error
    find "$TMPDIR/tlogs" -maxdepth 1 -type f -name "*.log" -delete

    touch "$GLOBAL_LOG"

    # Log job start time and configuration
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] Job started at $(date)" >> "$GLOBAL_LOG"
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] BACKUP_JOBS=(${BACKUP_JOBS[*]})" >> "$GLOBAL_LOG"
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] MAX_JOBS=$MAX_JOBS" >> "$GLOBAL_LOG"
    if [[ $task_size_gb -gt 0 ]]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] TASK_SIZEGB=$task_size_gb (tasks will be split into chunks)" >> "$GLOBAL_LOG"
    fi
    if [[ $task_size_nf -gt 0 ]]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] TASK_SIZENF=$task_size_nf (tasks will be split by file count)" >> "$GLOBAL_LOG"
    fi
    if [[ $mtime_days -gt 0 ]]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] MTIME=$mtime_days (skip directories older than $mtime_days days)" >> "$GLOBAL_LOG"
    fi
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] Command: $0 $cmd_args" >> "$GLOBAL_LOG"
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] --------------------------" >> "$GLOBAL_LOG"

    # Check that source directories have README files
    for job in "${BACKUP_JOBS[@]}"; do
        IFS='|' read -r src dest <<< "$job"
        if [[ -d "$src" ]] && [[ ! -f "$src/README" ]]; then
            log_error "Source directory '$src' must contain a README file"
            exit 1
        fi
    done

    # If depth not specified, calculate from source directory structure
    if [[ "$depth_specified" != "true" ]]; then
        for job in "${BACKUP_JOBS[@]}"; do
            IFS='|' read -r src dest <<< "$job"
            if [[ -d "$src" ]]; then
                local calculated_depth
                calculated_depth=$(calculate_depth "$src")
                log_info "Calculated depth for $src: $calculated_depth"
                if [[ -z "$depth" ]] || [[ $calculated_depth -gt $depth ]]; then
                    depth=$calculated_depth
                fi
            fi
        done
        # Fallback to default if still not set
        if [[ -z "$depth" ]]; then
            depth=1
        fi
    fi

    local had_pool_errors=0 retry_iteration=0 error_count=0

    log_info "Starting backup with $jobs workers, depth=$depth"
    while true; do
        ((retry_iteration++)) || true

        if [[ $had_pool_errors -eq 1 ]]; then
            log_info "=== Retry iteration $retry_iteration (only errored tasks) ==="
        fi

        # Clean old task logs so analyse_logs only sees this pass's results
        find "$TMPDIR/tlogs" -maxdepth 1 -type f -name "*.log" -delete 2>/dev/null || true

        local had_errors=0
        # Process each backup job (per-job errors accumulate into had_pool_errors)
        for job in "${BACKUP_JOBS[@]}"; do
            IFS='|' read -r src dest <<< "$job"

            if [[ ! -d "$src" ]]; then
                log_error "Source directory does not exist: $src"
                continue
            fi

            log_info "Processing: $src -> $dest"
            # Check if lustre is detected at source
            local lustre_check
            lustre_check=$(check_lustre_xattr "$src")
            log_info "Lustre check for source $src: $lustre_check"

            # Build rsync options for this destination
            local rsync_opts
            rsync_opts=$(build_rsync_options "$dest" "$lustre_check")
            log_info "Using rsync options: $rsync_opts"

            # Add --dry-run to rsync options if in dry run mode
            if [[ "$dry_run" == "true" ]]; then
                rsync_opts="$rsync_opts --dry-run"
                log_info "Added --dry-run to rsync options"
            fi

            # Build task queue (pass task_size_gb and task_size_nf for splitting)
            local task_queue
            task_queue=$(mktemp -d)
            build_task_queue "$src" "$dest" "$depth" "$task_queue" "$rsync_opts" "$task_size_gb" "$task_size_nf"

            local task_count
            task_count=$(find "$task_queue" -name "task_*" -type f 2>/dev/null | wc -l)
            log_info "Built task queue with $task_count tasks"

            # Run worker pool (don't collect failed_list_file — we rely on error logs for retry decisions)
            if ! run_worker_pool "$task_queue" "$jobs" "$TMPDIR/tlogs" "$depth" "$rsync_opts" "$mtime_days" ""; then
                had_errors=1
            fi

            # Clean up task queue directory (owned by this function call)
            rm -rf "$task_queue" 2>/dev/null || true
        done

        if [[ $had_errors -eq 0 ]]; then
            log_info "All tasks completed without errors."
            had_pool_errors=0
            break
        fi

        # Analyse logs for errors — writes errored task basenames to error_tasks.list
        local error_count
        analyse_logs "$TMPDIR/tlogs" "$TMPDIR/error_tasks.list" && error_count=0 || error_count=$?
        if [[ $error_count -eq 0 ]]; then
            log_info "No errors found in backup logs."
            had_pool_errors=0
            break
        fi

        # Single retry pass: requeue only the tasks whose logs contain errors
        if [[ -s "$TMPDIR/error_tasks.list" ]]; then
            local retry_queue
            retry_queue=$(mktemp -d)
            local next_id=0
            while IFS= read -r ft_path; do
                local base
                base=$(basename "$ft_path")
                [[ "$base" != *.processing ]] && continue
                local tname="${base%.processing}"

                # Read the persisted task content (captured at claim time); the
                # original .processing file lived in a per-job task_queue that is
                # deleted before this retry runs.
                local src_content="$TMPDIR/taskcontent/$tname"
                if [[ -f "$src_content" ]]; then
                    local task_content
                    task_content=$(cat "$src_content" 2>/dev/null) || true
                    if [[ -n "$task_content" ]]; then
                        ((next_id++)) || true
                        echo "$task_content" > "${retry_queue}/task_$(printf '%06d' $next_id)"
                        log_info "Requeued: $tname (level=$(echo "$task_content" | cut -d'|' -f1))"
                    fi
                fi
            done < "$TMPDIR/error_tasks.list"

            if [[ $next_id -gt 0 ]]; then
                had_pool_errors=0
                run_worker_pool "$retry_queue" "$jobs" "$TMPDIR/tlogs" "$depth" "$rsync_opts" "$mtime_days" "" && : || had_pool_errors=1
                rm -rf "$retry_queue" 2>/dev/null || true
            fi
        fi
        break  # single retry pass max
    done

    # Clean up any leftover .tasks directories from failed runs
    rm -rf /tmp/*.tasks 2>/dev/null || true
    rm -rf /tmp/tmp.*.tasks 2>/dev/null || true

    # Clean up any leftover .processing files and tmp logs from this run's tlogs
    rm -f "$TMPDIR/tlogs"/*.processing 2>/dev/null || true
    rm -f "$TMPDIR/tlogs"/task_*.log.processing 2>/dev/null || true
    rm -f "$TMPDIR/tlogs"/*.tmp.log 2>/dev/null || true

    # Analyse FINAL logs for errors (ignore errors to allow script to complete)
    local final_error_count=0
    if [[ $had_pool_errors -eq 1 ]] || [[ $error_count -ne 0 ]]; then
        log_info "Performing final error analysis..."
        analyse_logs "$TMPDIR/tlogs" /dev/null || final_error_count=$?
    fi

    # Log job end time
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] --------------------------" >> "$GLOBAL_LOG"
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] Job ended at $(date)" >> "$GLOBAL_LOG"

    # Copy the global log (sum file) to lastlog.sum in LOG_DIR, then gzip it
    if [[ -f "$GLOBAL_LOG" ]]; then
        cp "$GLOBAL_LOG" "${LOG_DIR}/lastlog.sum" 2>/dev/null || true
        gzip "$GLOBAL_LOG" 2>/dev/null || true
    fi

    # Exit with error if any pool-level failures occurred OR final analysis still has errors
    if [[ $had_pool_errors -eq 1 ]] || [[ $final_error_count -ne 0 ]]; then
        return 1
    fi
}

main "$@"
