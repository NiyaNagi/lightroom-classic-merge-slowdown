# Data

All times are local time on 6 December 2026. User names, computer names and folder paths have been removed.

## `merge-times.csv`

One row per merged DNG written that day: finish time, file name, kind, pixel width and height, megapixels, file size and the gap since the previous merged file. Produced by `scripts/merge-times.ps1`.

Which Lightroom process wrote which rows:

| Rows (finish time) | Lightroom process | Heap |
| --- | --- | --- |
| 01:30 to 08:27 | Old session, closed at about 11:25 | NT heap (default) |
| 11:41 to 12:09 | Run 1, started 11:31:58, closed 12:51 | Segment Heap |
| 13:02 to 15:11 | Run 2, started 12:55:08 | Segment Heap |

A gap is an upper bound on the merge time. It equals the merge time only if the queue was not empty.

## `old-session-nt-heap/`

The slow state, sampled at about 10:50 to 10:56 when the process was about 12 hours old.

- `cpu-timeline.txt`: cores used, running and ready threads, memory and disk I/O, one row per 10 seconds.
- `stack-sample-summary.txt`: 320 stack samples of the eight busiest threads. 200 of them are on Camera Raw worker threads (module chains containing `ucrtbase.dll < CameraRaw.dll`), and all 200 are inside `malloc_base` or `free_base`. Symbol names are the nearest exported symbols, so some `ntdll` frames carry approximate names.
- `memory-layout.txt`: private memory regions by size. The 16,192 KB rows are NT heap segments.

## `run1-segment-heap/` and `run2-segment-heap/`

- `timeline.csv`: one row about every 10 seconds. Columns: time, process uptime in minutes, CPU cores used, threads running, threads ready, thread count, handle count, working set (GB), private bytes (GB), read MB/s, write MB/s.
- `snapshots.log`: periodic snapshots. Each has thread states, a stack sample summary, an `ALLOC_SUMMARY` line (share of worker samples waiting in or running in the allocator) and the memory layout.
- `stacks/stacks-<time>.txt`: the raw stack samples behind each snapshot, one line per sample: thread id, then frames from top to bottom.
- `etw-heap-totals-<time>.txt`: `xperf -a heap` totals from the ETW captures. Heap handle `0x180000` is the default process heap.
- `etw-summary.txt` / `etw-cpu-and-lock-summary.txt`: CPU sampling by module and context-switch stack summaries from the ETW captures.

Run 1 only:

- `stacks/stall-allthreads-<time>.txt`: stacks of every Lightroom thread while the merge task was stalled.
- `stall-waiting-threads.txt`: threads waiting inside `CameraRaw.dll` during the stall, from a non-invasive debugger attach.

## Known quirks in these files

- **Timeline rows right after a snapshot.** The monitor pauses for about 20 to 40 seconds while it takes a snapshot. The first row after the pause divides the work of that longer interval by the normal 10 seconds, so its `cores`, `read_mbps` and `write_mbps` are too high. Ignore rows that show more than 32 cores.
- **Bucket label in the memory layout.** The 16,192 KB NT heap segments are 15.8 MB, so they are counted in the `2-16MB` bucket, not in the bucket labelled `16-17MB (heap segment size)`. The list of exact sizes below the buckets shows them correctly.
- **Symbol names.** Only exported symbols were available for the first stack samples, so some `ntdll` frames carry the name of the nearest export.
- **ETW capture length.** Each capture ran the kernel trace for 15 seconds. The heap trace inside it ran for about 6 to 10 seconds; the exact length was not recorded, so allocation rates per second are approximate.

## Figures in the report with no file here

These were read live during the session: the scratch file sizes and the 870 GB of orphaned files in `%TEMP%`, the antivirus CPU share, the per-process CPU of other jobs, the heap signatures (35 of 36 heaps), Lightroom's total bytes written, and the values from Lightroom's Help > System Info.

## Not included

The raw ETW traces (four files, 13 GB) and the process dump from the stall are not in the repository. They are large and contain file names from the whole machine.
