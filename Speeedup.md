# Speed-up recommendations — `ai-backup.sh`

Analysis of orchestration-overhead hot spots. **What these speed up is the bash
orchestration** (tree expansion, task claiming, log analysis) — **not** the rsync
transfers themselves, which are I/O / network bound.

**Scale dependence.** Gains are largest with **many directories / many small tasks**
or a **huge tree**, and smallest when a run is a handful of large transfers. This is
an **HPC / NFS / Lustre** environment, where `stat`/`readdir`/`cd` are slower than
local disk — which **amplifies** every item below that removes repeated `find` /
`stat` / subshells.

Estimates assume a representative **~10,000-directory / ~10,000-task** tree; scale
to your real size. "Forks removed" = `fork`/`exec` avoided.

Status legend: ✅ **implemented & validated** · ◻ not yet done.

---

## Tier 1 — high impact, always-on

### 1. ✅ `build_task_queue`: drop the per-directory `cd`/`pwd`/`dirname`/`basename`
- **Was:** `abs_src_dir=$(cd "$(dirname "$dir")" && pwd)/$(basename "$dir")` — **~3 fork/exec per directory**, purely to make the path absolute.
- **Fix (done):** canonicalize the source **once** up front (`src_dir=$(cd "$src_dir" && pwd)`); `fd` then emits absolute paths, so `abs_src_dir="$dir"` with **zero forks**.
- **Estimate:** removes ~30k forks on a 10k-dir tree → tens of seconds on local disk, up to ~1–3 min on NFS/Lustre. Often the single biggest Expand-phase cost.

### 2. ✅ `run_worker_pool`: claim tasks from a pre-loaded array instead of `find|head` per task
- **Was:** `task_file=$(find "$task_dir" -name "task_*" … | head -n 1)` **once per task claimed**, each `find` re-scanning the queue dir → **O(N²)** directory entries visited.
- **Fix (done):** load the queue into an array once, advance a pointer (O(1) per task). Also removed the redundant `ln`-based claim (item 5) — claims are driven only by this serial loop, so a plain atomic `mv` suffices.
- **Estimate:** O(N²)→O(N). For 10k tasks removes ~10k `find` invocations → plausibly **several minutes on Lustre**; the largest single win when task count is high.

### 3. ✅ `analyse_logs`: compute each log's error count **once** (was 3×)
- **Was:** the same `grep -ciE "rsync error:|error:" "$f"` ran in the parallel scan, the errored-task pass, and the clean-log deletion loop → **3 forks per log file**.
- **Fix (done):** one parallel pass writes `count<TAB>path` per chunk; all later logic (total count, errored-task names, clean-log deletion) reuses the stored counts. Tab-delimited so **paths with spaces stay intact**.
- **Estimate:** saves 2/3 of Phase-3 grep forks → ~10–60s for thousands of logs. Zero output change.

---

## Tier 2 — medium impact

### 4. ✅ Splitting re-walks each child's *full subtree* (feature-gated)
- **Was:** `chunk_subtree` / `chunk_by_files` called `find "$child" …` once **per immediate child** (50 deep children = 50 full-subtree walks), listed the `-maxdepth 1` children **twice**, and forked `basename`/`dirname`/`sed` **per child** when emitting filter lines.
- **Fix (done):** children listed once (`find -print0`); size/count attributed per child in **one** `find -printf` + `awk` pass (was `find`+`stat` per child); emission uses `${entry##*/}` with **zero per-child forks**; `FNR==NR` join (POSIX, not gawk-only `ARGIND`); trailing-slash normalization (fd emits dir paths with `/`).
- **Correctness bugs found & fixed in the same code** (all verified empirically against rsync 3.x):
  1. chunk-0 loop re-ran `include_list="./"` on **every** iteration, clobbering previously appended entries — chunk 0 transferred only its *last* child (silent data loss).
  2. filter order: a dir's `--exclude='*'` came *before* later `--include` lines; first-match-wins dropped **every entry listed after the first dir**. Now: all `--include`s, then one trailing `--exclude='*'`.
  3. file-only chunks emitted **no** `--exclude='*'` at all — include rules alone don't exclude, so such a chunk transferred the **whole tree**. Now every chunk ends with `--exclude='*'`.
  4. chunk filters are now level-aware: tasks that run `-r` (level ≥ max_depth) get `--include='d/' --include='d/**'` for dir children (the chunk owns the subtree); `--dirs` tasks get `--include='d/'` (entry only — content is a deeper task's job).
  5. child names with single quotes emitted unescaped `--include='it's'` lines that broke word-splitting when `eval`'d; names are now quote-escaped at emission.
- **Estimate:** only when `--task-sizegb` / `--task-sizenf` is on; removed ~3 forks/child in size accounting + ~3 forks/child in emission; correctness fixes are the main win.

### 5. ✅ (folded into #2) `ln` claim step removed
- Claims are serial (workers never claim), so `ln`→`rm`→`mv` (3 forks) + its `sleep 0.05` race branches were pure overhead.
- **Estimate:** 1 fork + a few dead `sleep`s removed per task; small but free; closes a (harmless) race window.

### 6. ✅ `process_task` per-task plumbing forks
- **Was:** `cat` to read the task, `escape_single_quotes()` (fork) per remote task, `grep|tail|grep` for the "total size" line, up to 2 `awk` byte-conversions.
- **Fix (done):** `task=$(<"$task_file")` (builtin); inline `${var//\'/...}` escaping (function removed); **one** `awk` pass extracts the last `total size is N[KMGTP]`; **one** `awk` pass computes bytes + rounded GB (with sane 0/0 fallback); output validated against the old chain on 11 log shapes (plain bytes, K/M/G/T, decimals, multi-line, empty — all identical).
- **`eval` intentionally kept** for building `rsync_args`: split subtasks carry single-quoted patterns like `--include='name with spaces'` that must collapse to single argv words — `read -ra` would keep the quote characters *literal* and silently break the include filters. `eval` is a bash builtin (0 forks), and with names now quote-escaped at split time (item 4) its input is well-formed.
- **Estimate:** ~3–4 forks removed per task (5k–10k tasks → tens of thousands of forks), no `eval` removed (see above).

---

## Tier 3 — lower impact / optional

| # | ◻ Change | Where | Est. gain |
|---|---------|-------|-----------|
| 7 | `calculate_depth` full-tree fd walk, then `build_task_queue` walks again — merge into one fd pass | `calculate_depth` | removes one full-tree walk (seconds–minutes on a huge tree); only when `--depth` is auto |
| 8 | `check_rsync_xattr_support` opens **4 SSH sessions** per remote dest — batch into 1–2 | `check_rsync_xattr_support` | ~2–3 handshakes per remote dest (≈0.5–2s each), once/run (cached) |
| 9 | `check_lustre_xattr` runs `mount` twice — capture once | `check_lustre_xattr` | 2 forks/source; trivial (few sources) |
| 10 | `grep -oP` (PCRE) on the split-count temp files | GB/NF split | feature-gated; minor |
| 11 | **Optional, changes log detail:** `-v` drives per-file output → big log volume. Swap to `--stats` (keeps the "total size" line) to shrink rsync output & log I/O on huge file counts | `RSYNC_OPTS` | real on huge trees, but **alters log content** — needs sign-off |

---

## Validation performed (for #1, #2, #3)
- `bash -n` passes.
- `--dry-run` on a copy (per dev rule: copy with `BACKUP_JOBS` redefined inline, not via env/CLI) against a 6-dir test tree:
  - #1 — all task source paths absolute, 7 tasks built, no per-dir subshells.
  - #2 — all 7 tasks claimed & run, 4-job limit respected, none lost/duplicated.
- Isolated `analyse_logs()` test (real function extracted) with clean + errored logs:
  - #3 — returns 3 (1+2 error lines), kept the 2 errored logs, deleted the 2 clean logs, exactly one `grep -c` in the function.

## Validation performed (for #4, #6)
- `bash -n` passes.
- Isolated `chunk_subtree` / `chunk_by_files` (extracted from the live script) on a synthetic tree with `sp ace` and `it's` names, thresholds forcing 3 chunks, both `recursive=0` and `recursive=1`:
  - every emitted filter line `eval`'d exactly as `process_task` does, then `rsync -n`'d: **union of chunks == exact coverage, zero overlap** in all 8 cases (GB/NF × dirs/-r).
  - filter semantics proven against real rsync 3.x first: first-match-wins ordering, `d/**`-alone-matches-nothing, `d/`+`d/**` idiom, include-only-does-not-exclude, and `--delete-after` + chunk filters (excluded files are *not* deletion candidates — safe).
- New-vs-old "total size is" parse chains compared on 11 log shapes: identical results.
- End-to-end (copy with inline `BACKUP_JOBS`):
  - GB split `--dry-run --depth 2 --task-sizegb 1`: 10 tasks (root→4 chunks + 1.2 GB `a/sub`→own chunk), `1gb`/`0gb` log names correct, exit 0.
  - NF split real run `--task-sizenf 3`: `diff -r` of destination vs source — **exact match** (spaces/quotes intact).
  - Error/retry: unreadable file → rsync code 23 → `Requeued: task_000000` → re-attempted → non-zero exit.

## How to measure on your data
`--dry-run` runs the full orchestration but does no writes, so it measures overhead cleanly:
```bash
time ./ai-backup.sh --dry-run --depth <your-depth>
```
Compare before/after per item (they're independent). On a wide/deep tree, #2 and #1 will dominate.

---

## Pre-existing issues observed while editing nearby code

1. **`--mtime` filter dropped every intermediate task** — **FIXED in this change.**
   `run_worker_pool()` ran the mtime check *after* renaming the task file to
   `.processing`, then tested the now-gone original path, so `[[ -f "$task_line" ]] || continue`
   always skipped the task. With `--mtime N` set, every grandchild-and-deeper dir was silently
   dropped. Now the content is read from the `.processing` file and only genuinely-old dirs are
   skipped. Verified: old-mtime grandchild skipped, recent-mtime grandchild processed.
   (Note the level semantics: level 0 = immediate children of the source, so the mtime filter
   only applies to level ≥ 1 by design.)
3. **`process_task`'s recursive (`-r`) branch is currently unreachable** — *observed, deliberately not changed.*
   Task level is the **slash count** below the source (`rel_depth="${rel_path//[^\/]/}"`), so a
   directory *D* levels deep gets level *D−1*, while `fd` only emits directories at depth ≤
   `--depth`. No generated task can ever reach `level == max_depth`, so every chunk/backup
   transfer runs with `--dirs` (non-recursive). The new level-aware chunk filters
   (item 4) key off the *actual* execution mode (`level ≥ max_depth` ⟺ `-r`), so they stay
   correct either way. Not "fixed" because the documented mtime-filter semantics
   ("level 0 = immediate children") depend on this exact off-by-one.
2. **Retry list recorded the wrong name and couldn't be resolved** — **FIXED in this change.**
   Two coupled bugs: `analyse_logs()` used `task_name="${base%%_*}"` (strips from the *first*
   underscore, so `task_000002_1gb.log` → `task`), and the retry loop then looked up a bare basename
   in a per-job `task_queue` that was already deleted. Now the exact `task_XXXXX` is extracted from the
   log name via regex, and each task's content is persisted to `$TMPDIR/taskcontent` at claim time
   (fork-free) so the retry requeues and re-runs only the failed tasks. Verified end-to-end: a failing
   task was requeued (`Requeued: task_000001`) and re-attempted, clean tasks were not, and the
   persistent failure still returned a non-zero exit.
