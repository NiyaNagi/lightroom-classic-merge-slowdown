# Lightroom Classic panorama merges slow to one core on Windows: root cause, workaround and requests for Adobe

Measured 6 December 2026 on Lightroom Classic 16.1 Prerelease, Windows 10 22H2.

A note on how this was made: I did this investigation together with Claude, Anthropic's AI assistant. Claude ran the measurements on my machine, analysed the traces and wrote this report with me. The data and scripts are linked at the end so anyone can check the work.

## Summary

Long batches of panorama and HDR merges in Lightroom Classic on Windows slow down until Lightroom uses about one CPU core, because Camera Raw's worker threads queue on the lock of the Windows process heap. Switching `Lightroom.exe` to the Windows Segment Heap with one registry value removed that contention on my machine.

- **Symptom.** In one session, merge throughput fell from 32 megapixels per minute to 7.6, and then no merge finished for about three hours. Lightroom used 1.1 to 1.7 of 32 logical cores while CPU, disk and GPU were otherwise free.
- **Cause.** In the slow state, 100% of sampled Camera Raw worker stacks were inside `malloc` or `free`. 83% were waiting for the heap lock and none were doing image work. Camera Raw makes roughly 100,000 or more heap allocations per second, almost all on the default process heap, and Lightroom's private memory had grown to 106.8 GB.
- **Workaround.** Set `FrontEndHeapDebugOptions` to `8` under `Image File Execution Options\Lightroom.exe` and restart Lightroom. Exact commands are below.
- **Result.** Merges ran at 47 to 64 megapixels per minute and held that rate for a 2.3-hour run. Allocator time dropped to 0% to 2% of worker stack samples. A 12-hour run is still to be done.
- **Main request to Adobe.** Opt `Lightroom.exe` into the Segment Heap in its application manifest, or give Camera Raw a scalable allocator, so users do not need a registry edit.
- **Also found.** Lightroom left 870 GB of orphaned scratch files in `%TEMP%`, Camera Raw caps its tile memory at 50% of RAM and its thread count at 5 on a 32-thread CPU, with no setting to change either, and a stalled merge task can block the whole queue.

## Test system and workload

All measurements come from one Windows workstation on 6 December 2026.

| Item | Value |
| --- | --- |
| Lightroom | Lightroom Classic 16.1 Prerelease, build 202611251630-07977804, Camera Raw 19.1 \[2822\] |
| Operating system | Windows 10 Pro for Workstations 22H2 (build 19045) |
| CPU | AMD Ryzen 9 7950X3D, 16 cores / 32 threads |
| Memory | 192 GB DDR5 (4 x 48 GB), 191 GB usable |
| GPU | AMD Radeon RX 7900 XTX |
| System and temp drive | SSD RAID array, 29 TB |
| Source files | Sony ILCE-1M2 (50 MP) ARW raw files |
| Workload | Queued Photo Merge jobs: 40 HDR panoramas (115 to 524 MP each, including stacks of 24 and 45 frames) and 3 plain HDR merges (50 MP each) |

Low CPU use in Lightroom Classic on Windows was already reported on version 13.5 in 2024, in the forum thread [PC Lightroom Classic 13.5 CPU and GPU low utilization issue](https://community.adobe.com/questions-675/pc-lightroom-classic-13-5-cpu-and-gpu-low-utilization-issue-978132?postid=4008797#post4008797). It is not new in 16.1.

## Symptom: merge throughput falls to zero while the machine sits idle

With the default Windows heap, merge throughput fell from 32 megapixels of output per minute to nothing over about seven hours, in one Lightroom session.

The table uses the finish times and pixel sizes of the merged DNG files. All merges are HDR panoramas or plain HDR merges from Sony ILCE-1M2 (50 MP) raw files.

| Window (same Lightroom process) | Merges finished | Output | Rate |
| --- | --- | --- | --- |
| 04:38 to 05:27 | 9 | 1,547 MP | 32 MP/min |
| 05:27 to 06:27 | 3 | 967 MP | 16 MP/min |
| 06:27 to 08:27 | 2 | 908 MP | 7.6 MP/min |
| 08:27 to about 11:25 | 0 | 0 | 0 |

In the last window the queue was not empty. Merges were running the whole time, and none finished in about three hours.

A five-minute sample at 10:50 to 10:55, when the process was about 12 hours old and had used 27 CPU core-hours, showed:

- Lightroom used 1.1 to 1.7 of 32 logical cores.
- About 1.2 Lightroom threads were running at any instant, and about 0.1 was waiting for a CPU.
- Lightroom did no disk I/O and used no GPU, and spent almost no time in the kernel.
- Lightroom's private memory was 106.8 GB of 191 GB.

Nothing external was holding Lightroom back: no CPU shortage, no disk, no paging. Restarting Lightroom is the workaround users report on the forum.

The rates assume the queue was never empty in the earlier windows. The process had finished three earlier merges before 04:38; they are left out because the queue state then is unknown.

## Root cause: Camera Raw worker threads queue on the process heap lock

In the slow state, every sampled Camera Raw worker thread was inside `malloc` or `free`, and four out of five were waiting for the lock of the default process heap.

I sampled the call stacks of Lightroom's eight busiest threads without suspending the process. Of the 200 samples that landed on Camera Raw worker threads:

| Where the thread was | Share |
| --- | --- |
| Waiting for the heap lock (`RtlEnterCriticalSection` under `RtlAllocateHeap` / `RtlFreeHeap`) | 83% |
| Running inside the heap manager | 17% |
| Doing image work | 0% |

A typical waiting stack, top frame first:

```
ntdll!NtWaitForAlertByThreadId
ntdll!RtlWaitOnAddress
ntdll!RtlEnterCriticalSection
ntdll!RtlAllocateHeap          (or RtlFreeHeap)
ucrtbase!malloc_base           (or free_base)
CameraRaw.dll  ...             (thread-pool work callback)
```

Three more facts explain why this lock becomes the bottleneck:

- **Camera Raw allocates through the C runtime on the default process heap.** No custom allocator is loaded. In four ETW heap traces, taken after the change described below, 87% to 94% of Lightroom's allocations went to that one heap.
- **The allocation rate is very high.** Each trace recorded 0.9 to 2.7 million allocations, totalling 6 to 20 GB, in a window of about 6 to 10 seconds. The average size was 5.6 to 9.1 KB.
- **The heap becomes very large.** Of Lightroom's 106.8 GB of private memory, about 105 GB sat in 7,173 NT heap segments of 16,192 KB, with about 32,000 separate committed ranges. I did not map each segment to a specific heap.

The classic Windows heap (the "NT heap") guards its back end with one lock per heap. My reading is that each heap operation gets slower as the heap grows and fragments, so the lock is held longer and longer. With roughly 100,000 or more allocations per second arriving from many threads, the threads end up running one at a time. The stack samples prove the lock contention; the link to heap size and fragmentation is my inference.

## Workaround: switch Lightroom to the Windows Segment Heap

One registry value makes Windows give `Lightroom.exe` the newer Segment Heap instead of the NT heap. It removed the lock contention in my tests.

**To apply.** Close Lightroom. Run this in a Command Prompt opened as administrator, then start Lightroom:

```
reg add "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\Lightroom.exe" /v FrontEndHeapDebugOptions /t REG_DWORD /d 8 /f
```

**To undo.** Close Lightroom and run:

```
reg delete "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\Lightroom.exe" /v FrontEndHeapDebugOptions /f
```

**To verify.** After the change, Lightroom's memory is no longer held in 16,192 KB heap segments. A memory map (for example Sysinternals VMMap) shows tens of thousands of 2,048 KB private regions instead. In a debugger, each heap carries the signature `0xDDEEDDEE` at offset `0x10` in place of `0xFFEEFFEE`; 35 of Lightroom's 36 heaps were Segment Heaps in my test.

Points to know before trying it:

- The value applies to every program named `Lightroom.exe`, so it also covers the cloud-based Lightroom desktop app.
- It takes effect at the next launch and needs no reboot.
- It changes no Lightroom file and survives Lightroom updates.
- It is a Windows switch, not an Adobe setting. Adobe has not tested Lightroom with it, and I tested it on Windows 10 22H2 only.
- The supported way to get the same result is for Adobe to opt in through the application manifest. See the requests below.

## Results with the Segment Heap

With the Segment Heap, the same kind of merges ran at 47 to 64 MP/min, and the rate did not fall during a run of more than two hours.

| Run | Heap | Merges | Output | Time | Rate |
| --- | --- | --- | --- | --- | --- |
| Old session, best window (04:38 to 05:27) | NT heap | 9 | 1,547 MP | 49 min | 32 MP/min |
| Old session, 06:27 to 08:27 | NT heap | 2 | 908 MP | 120 min | 7.6 MP/min |
| Old session, 08:27 to about 11:25 | NT heap | 0 | 0 | about 180 min | 0 |
| Run 1, fresh process (11:41 to 12:10) | Segment Heap | 6 | 1,820 MP | 28 min | 64 MP/min |
| Run 2, fresh process (13:03 to 15:11) | Segment Heap | 17 | 6,030 MP | 128 min | 47 MP/min |

Run 2 held its speed: 47.8 MP/min in its first half and 46.2 MP/min in its second half.

The thread-level picture changed in the same way. Both columns are at the same memory level, about 106 GB:

| Measure | NT heap, slow state | Segment Heap, run 2 |
| --- | --- | --- |
| Worker stack samples inside the allocator | 100% | 0% to 2% in each of 21 snapshots |
| Cores used by Lightroom | 1.1 to 1.7 | 6.0 average, 5.0 median while merges ran |

Limits of this evidence:

- **Short runs.** The longest Segment Heap run lasted 2.3 hours and 11.9 core-hours. The NT heap collapse was measured at about 12 hours and 27 core-hours. A run of that length on the Segment Heap is still to be done.
- **No same-day control.** I did not run the same merges in a fresh process on the NT heap. The 04:38 window of the old session is the closest comparison, and that process was already about six hours old.
- **Merges differ.** The panoramas have different frame counts and sizes. Output megapixels is a rough measure of work.
- **Other load.** Other CPU-heavy jobs ran on the machine during parts of every run.
- **Run 1 ended early.** It stopped after 38 minutes because of a stalled merge task, described below. The cause of that stall is unknown.

## Other findings

The tracing also showed six things that are separate from the heap lock.

**1. Camera Raw caps its tile memory at 50% of RAM.** Lightroom's Help > System Info reports `Camera Raw virtual memory: 1194MB / 97860MB`. That limit is exactly half of the 195,720 MB of installed memory. Lightroom's private memory sat at a median of 106 to 107 GB once merges were under way, which is that limit plus about 10 GB for the rest of Lightroom. Short peaks reached 112 GB in run 1 and 122 GB in run 2. Windows was not the limit: the commit limit was 472 GB. `CameraRaw.dll` contains the strings "VM limit" and "Scratch hard budget", but I found no preference, config key or registry value that changes the limit.

**2. Past that cap, Camera Raw pages image tiles to scratch files.** They are named `cr_sdk_<number>_g<number>.tmp`, 2 GB each, in `%TEMP%`. Run 2 wrote 506 GB to disk in its first 139 minutes, with bursts above 1 GB/s. The largest amount of scratch I saw on disk at one time was 133 GB. In these runs the paging did not lower CPU use, so it was not the bottleneck on a fast SSD array. It would be on a slow or full temp drive.

**3. Lightroom leaves scratch files behind.** `%TEMP%` held 28 orphaned `cr_sdk_*.tmp` files dated June 2024 to November 2026, totalling 870.6 GB. The two largest were 336 GB and 327 GB. No process had them open. About 490 numbered `.dng` files (19 GB) from 2024 and 2025 were orphaned in the same folder. They are probably left when Lightroom crashes or is closed during a merge. Nothing removes them later.

**4. Camera Raw limits itself to 5 threads on a 32-thread CPU.** System Info reports `Maximum thread count used by Camera Raw: 5` on this machine, which has 16 cores and 32 logical processors. The 2024 forum thread linked above shows the same value on another 16-core CPU. The measurements match. With the heap lock gone, merges alternate between a phase with about 5 busy threads (one at 97% and three or four at about 58%) and a phase with about 10 threads at 96% to 99%, while the rest of the thread pool waits for work. Use of all 32 logical cores appears only in short bursts. In run 1, a critical section inside `CameraRaw.dll` accounted for 35% of Lightroom's context switches and 52% of its blocking waits in a 15-second trace (about 2,000 contended waits per second).

**5. A merge task can stall and block the queue.** In run 1 the task "Creating HDR Panorama - Performing Merge" stopped using CPU after 38 minutes. No thread was inside a merge and no critical section was held. Exports kept working, but every queued merge waited behind the stalled task. Cancelling the task greyed it out without clearing it; only a restart cleared it. It did not recur in run 2. I have a process dump from the stalled state.

**6. Lightroom keeps the memory after the merges end.** Twenty-five minutes after the last merge, System Info showed Camera Raw using 1.2 GB of its tile memory. Lightroom still held 94 GB of RAM and 108 GB of committed memory while idle. This was measured with the Segment Heap.

CPU profile during merging with the Segment Heap, from ETW sampling at 97 minutes into run 2:

| Module | Share of Lightroom CPU time |
| --- | --- |
| `CameraRaw.dll` | 71% |
| `vcruntime140.dll` (memory copies) | 14% |
| Windows kernel | 8% |
| `ucrtbase.dll` | 3% |
| `ntdll.dll` (includes the heap) | 2% |

Hard page faults in Lightroom were negligible in every trace.

## Requests for the Lightroom and Camera Raw teams

The first request is a one-line change that would give every Windows user the fix described above.

| # | Request | Why | Effort |
| --- | --- | --- | --- |
| 1 | Opt `Lightroom.exe` into the Segment Heap in its application manifest | Removes the heap lock collapse without users editing the registry | Very low |
| 2 | Cut allocation churn in Camera Raw's merge and render paths | Roughly 100,000 or more `malloc`/`free` calls per second is a load no general-purpose heap handles well | Medium |
| 3 | Delete orphaned scratch and temp files at startup | 870 GB of dead `cr_sdk_*.tmp` files built up silently over 30 months | Low |
| 4 | Add memory and scratch-location preferences | The 50% memory cap and the `%TEMP%` scratch location cannot be changed today | Medium |
| 5 | Fix the stalled merge task that blocks the queue and cannot be cancelled | One stuck task stops all queued merges until restart | Unknown |
| 6 | Raise parallelism in the merge stages | Camera Raw reports a maximum of 5 threads on a 32-thread CPU, and merges use 5 to 10 cores even with the heap lock gone | High |
| 7 | Log allocator and tile-memory statistics | Lets support confirm this failure from a user's log | Low |

**Request 1 in detail.** Add this to the manifest of `Lightroom.exe`. Windows 10 version 2004 and later honour it, and older versions ignore it ([Microsoft documentation](https://learn.microsoft.com/en-us/windows/win32/SbsCs/application-manifests)):

```xml
<application xmlns="urn:schemas-microsoft-com:asm.v3">
  <windowsSettings>
    <heapType xmlns="http://schemas.microsoft.com/SMI/2020/WindowsSettings">SegmentHeap</heapType>
  </windowsSettings>
</application>
```

Please test it against a long batch of large merges, since that is the case the NT heap fails. A stronger fix is to give Camera Raw its own scalable allocator (for example mimalloc or Intel TBB's allocator), or pooled, per-thread buffers for its hot paths, so the result does not depend on the Windows heap at all.

**Request 2 in detail.** The ETW heap traces show 0.9 to 2.7 million allocations in under 10 seconds, with an average size of 5.6 to 9.1 KB. Reusing per-thread or per-tile buffers would remove most of this load on any allocator.

**Request 3 in detail.** `CameraRaw.dll` already contains a cleanup routine for one kind of leftover (`DeleteOldC2paScratchDirs`). The same idea applied to `cr_sdk_*.tmp` and the numbered `.dng` files in `%TEMP%`, or opening scratch files with delete-on-close, would stop the build-up.

**Request 5 in detail.** I can supply a process dump taken while the task was stalled, plus all-thread stack listings.

**How to reproduce the slowdown.** Use a Windows machine with many cores and a large amount of RAM; mine has 32 logical cores and 192 GB. Queue several dozen large HDR panorama merges (dozens of 50 MP raw frames each) in one Lightroom session and let them run for 8 to 12 hours. Watch merged megapixels per hour and Lightroom's CPU use. When CPU use falls to one or two cores, sample the stacks of the Camera Raw worker threads.

## Other local optimizations

Only the first two rows are backed by measurements; the rest are ranked by how plausible they are from the data.

| Action | Evidence | Status |
| --- | --- | --- |
| Apply the Segment Heap registry value | Throughput and stack samples above | Tested, 2.3 hours |
| Restart Lightroom before and during long merge batches | The slowdown grows with process lifetime; a fresh process starts fast | Known workaround; not needed in my Segment Heap runs so far |
| Delete orphaned `cr_sdk_*.tmp` and numbered `.dng` files from `%TEMP%` while Lightroom is closed | 870 GB recovered on my machine | Done; frees space, does not change speed |
| Keep `%TEMP%` on a fast SSD with a few hundred GB free | Scratch reached 133 GB in these runs and 336 GB in an older session | Not tested on a slow drive |
| Pause other heavy jobs during merges | Other jobs used 10 or more cores during run 2, on a 16-core CPU | Cost not measured |
| Run memory at its rated speed | 12% to 14% of merge CPU time is in the C runtime's memory-copy routines; my 5200 MT/s kit runs at 3600 | Not tested |
| Install more RAM | Raises the tile-memory cap, which is 50% of RAM | Not tested |

Things I checked that need no change on this machine: the power plan was High performance, no cores were parked, all cores ran at full frequency, and Lightroom's affinity covered all 32 logical cores.

Things I would not do:

- **A RAM disk for `%TEMP%`.** Scratch can exceed any practical RAM disk, and Windows already uses spare RAM as file cache.
- **Excluding the scratch files from antivirus.** Microsoft Defender used 0.3 to 0.5 cores during merges. The gain is too small for the security cost.
- **Patching `CameraRaw.dll`.** The remaining limits are in how the merge code is structured, not in a constant.

## How to check this on your own machine

Anyone can confirm the slow state in a few minutes with free tools, without stopping a merge.

**Quick check with Process Explorer.**

1. Wait until merges are slow and Lightroom uses only one or two cores.
2. Open Sysinternals Process Explorer as administrator and open the properties of `Lightroom.exe`.
3. On the Threads tab, sort by CPU and open the stack of each of the top threads several times.
4. If most stacks show `ucrtbase!malloc` or `free`, then `ntdll!RtlAllocateHeap` or `RtlFreeHeap`, then `RtlEnterCriticalSection`, you have the same problem.

**Full method used for this report.** Everything was read-only and never suspended Lightroom.

- **Thread states.** `NtQuerySystemInformation(SystemProcessInformation)` sampled about 30 times per second gives each thread's state and wait reason. This is how I counted running and waiting threads.
- **Stack samples.** `GetThreadContext` plus `StackWalk64` from `dbghelp.dll`, on the eight to ten busiest threads, without suspending them. Microsoft's public symbols resolve the `ntdll` and `ucrtbase` frames.
- **Memory layout.** `VirtualQueryEx` over the whole address space gives region sizes and commit counts.
- **ETW traces.** Windows Performance Toolkit `xperf`, 15 seconds each: CPU sampling, context switches with stacks, and virtual memory events, plus heap tracing of Lightroom for the first seconds.
- **Merge throughput.** Finish time and pixel dimensions of each merged DNG, read from the files.

The ETW capture used these commands, run as administrator:

```
xperf -on PROC_THREAD+LOADER+PROFILE+CSWITCH+DISPATCHER+VIRT_ALLOC+HARD_FAULTS+FILENAME+FILE_IO+FILE_IO_INIT -stackwalk Profile+CSwitch+ReadyThread+VirtualAlloc+VirtualFree+HardFault -BufferSize 1024 -MinBuffers 512 -MaxBuffers 2048 -f kernel.etl
xperf -start LrHeap -heap -Pids <Lightroom pid> -BufferSize 1024 -MinBuffers 256 -MaxBuffers 1024 -stackwalk HeapAlloc+HeapRealloc+HeapFree -f heap.etl
(wait 6 seconds)
xperf -stop LrHeap
(wait 9 seconds)
xperf -stop
xperf -merge kernel.etl heap.etl merged.etl
```

And these to summarise a trace:

```
xperf -i merged.etl -o heap.txt -a heap -pid <Lightroom pid>
xperf -i merged.etl -o profile.html -a stack -pid <Lightroom pid> -event Profile -butterfly 30
xperf -i merged.etl -o cswitch.html -a stack -pid <Lightroom pid> -event CSwitch -butterfly 30
```

The scripts, the per-run timelines, the stack samples and the merge timing table are in the repository linked at the end.

## Open questions

- **Does the Segment Heap hold up for 12 hours or more?** The longest test so far is 2.3 hours. I will update this thread after a long batch.
- **What stalled the merge task in run 1?** It happened once in two Segment Heap runs. It began about 45 seconds after an ETW capture with heap tracing, but three other captures of the same kind were not followed by a stall. The Segment Heap, the tracing and an unrelated Lightroom bug are all unproven suspects.
- **Why does the NT heap degrade over time rather than at once?** Heap growth and fragmentation is the likely mechanism, but I measured only the end state.
- **Why is Camera Raw limited to 5 threads and 50% of RAM, and can users raise either?** Both values come from Lightroom's own System Info.
- **Does this affect macOS?** Not tested. The heap lock is specific to the Windows NT heap; the scratch-file and parallelism findings may apply to both platforms.
- **Do other long operations hit the same lock?** Only Photo Merge was measured. Exports ran on the same Camera Raw worker threads in my tests.

## Data and scripts

Everything behind this report is in the repository [NiyaNagi/lightroom-classic-merge-slowdown](https://github.com/NiyaNagi/lightroom-classic-merge-slowdown).

| Folder | Contents |
| --- | --- |
| `scripts/` | PowerShell samplers for thread states, stacks and memory layout; the monitor; the ETW capture, controller and analysis scripts; the merge timing script |
| `data/merge-times.csv` | Finish time, pixel size and file size of all 43 merged files from the day |
| `data/old-session-nt-heap/` | CPU timeline, stack sample summary and memory layout of the slow state |
| `data/run1-segment-heap/` | Timeline, snapshots, raw stack samples, ETW summaries and the stalled-task thread stacks |
| `data/run2-segment-heap/` | Timeline, snapshots, raw stack samples and ETW summaries |

The raw ETW traces (13 GB) and the process dump of the stalled merge task are not in the repository because of their size and because they contain file names from the whole machine. I can send them to Adobe staff directly. A few figures in this report were read live and have no file in the repository: the scratch and orphaned file sizes, the antivirus CPU share, the heap signatures and the System Info values.
