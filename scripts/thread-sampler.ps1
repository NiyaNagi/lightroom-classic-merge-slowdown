param([int]$TargetPid, [int]$Seconds = 10, [int]$Top = 14)
# Read-only sampler. Uses NtQuerySystemInformation(SystemProcessInformation), which
# opens no handle to the target process and never suspends it.
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public class ThrSample { public long K, U; public uint Cs, State, Wait; public int Pri; }
public static class Sampler {
    [DllImport("ntdll.dll")] static extern int NtQuerySystemInformation(int cls, IntPtr buf, int len, out int ret);
    static IntPtr buf = IntPtr.Zero; static int cap = 0;
    public static Dictionary<int, ThrSample> Snap(int pid) {
        var d = new Dictionary<int, ThrSample>();
        int ret; int st;
        while (true) {
            if (cap == 0) { cap = 8 << 20; buf = Marshal.AllocHGlobal(cap); }
            st = NtQuerySystemInformation(5, buf, cap, out ret);
            if (st == unchecked((int)0xC0000004)) { Marshal.FreeHGlobal(buf); cap = ret + (1 << 20); buf = Marshal.AllocHGlobal(cap); continue; }
            break;
        }
        if (st != 0) return d;
        long p = buf.ToInt64();
        while (true) {
            int next = Marshal.ReadInt32((IntPtr)p);
            int n = Marshal.ReadInt32((IntPtr)(p + 4));
            long upid = Marshal.ReadInt64((IntPtr)(p + 0x50));
            if (upid == pid) {
                long t = p + 0x100;
                for (int i = 0; i < n; i++, t += 0x50) {
                    var s = new ThrSample();
                    s.K = Marshal.ReadInt64((IntPtr)t);
                    s.U = Marshal.ReadInt64((IntPtr)(t + 8));
                    int tid = (int)Marshal.ReadInt64((IntPtr)(t + 0x30));
                    s.Pri = Marshal.ReadInt32((IntPtr)(t + 0x38));
                    s.Cs = (uint)Marshal.ReadInt32((IntPtr)(t + 0x40));
                    s.State = (uint)Marshal.ReadInt32((IntPtr)(t + 0x44));
                    s.Wait = (uint)Marshal.ReadInt32((IntPtr)(t + 0x48));
                    d[tid] = s;
                }
                break;
            }
            if (next == 0) break;
            p += next;
        }
        return d;
    }
}
'@
$stateNames = @{0='Init';1='Ready';2='Running';3='Standby';4='Terminated';5='Wait';6='Transition';7='DeferredReady'}
$waitNames = @{0='Executive';1='FreePage';2='PageIn';3='PoolAlloc';4='DelayExec';5='Suspended';6='UserRequest';7='WrExecutive';8='WrFreePage';9='WrPageIn';10='WrPoolAlloc';11='WrDelayExec';12='WrSuspended';13='WrUserRequest';14='WrEventPair';15='WrQueue';16='WrLpcReceive';17='WrLpcReply';18='WrVirtualMemory';19='WrPageOut';20='WrRendezvous';21='WrKeyedEvent';22='WrTerminated';23='WrProcessInSwap';24='WrCpuRateControl';25='WrCalloutStack';26='WrKernel';27='WrResource';28='WrPushLock';29='WrMutex';30='WrQuantumEnd';31='WrDispatchInt';32='WrPreempted';33='WrYield';34='WrFastMutex';35='WrGuardedMutex';36='WrRundown';37='WrAlertByThreadId';38='WrDeferredPreempt'}
$first = [Sampler]::Snap($TargetPid)
$hist = @{}
$sw = [Diagnostics.Stopwatch]::StartNew()
$samples = 0
$last = $first
while ($sw.Elapsed.TotalSeconds -lt $Seconds) {
    $s = [Sampler]::Snap($TargetPid)
    $samples++
    foreach ($kv in $s.GetEnumerator()) {
        $t = $kv.Value
        $label = if ($t.State -eq 5) { $waitNames[[int]$t.Wait] } else { $stateNames[[int]$t.State] }
        if (-not $label) { $label = "s$($t.State)w$($t.Wait)" }
        $key = "$($kv.Key)|$label"
        $hist[$key] = 1 + [int]$hist[$key]
    }
    $last = $s
    Start-Sleep -Milliseconds 5
}
$el = $sw.Elapsed.TotalSeconds
$rows = foreach ($kv in $last.GetEnumerator()) {
    if (-not $first.ContainsKey($kv.Key)) { continue }
    $a = $first[$kv.Key]; $b = $kv.Value
    $u = ($b.U - $a.U) / 1e7; $k = ($b.K - $a.K) / 1e7
    $states = ($hist.Keys | Where-Object { $_ -like "$($kv.Key)|*" } | ForEach-Object { [pscustomobject]@{ L = ($_ -split '\|')[1]; C = $hist[$_] } } | Sort-Object C -Descending | ForEach-Object { "{0}:{1:P0}" -f $_.L, ($_.C / $samples) }) -join ' '
    [pscustomobject]@{ Tid = $kv.Key; UserCore = [math]::Round($u / $el, 3); KernCore = [math]::Round($k / $el, 3); CsPerSec = [math]::Round(($b.Cs - $a.Cs) / $el); Pri = $b.Pri; States = $states }
}
"pid=$TargetPid samples=$samples over $([math]::Round($el,1)) s threads=$($last.Count)"
"total user cores=$([math]::Round(($rows | Measure-Object UserCore -Sum).Sum,2)) kernel cores=$([math]::Round(($rows | Measure-Object KernCore -Sum).Sum,2)) ctx_switches_per_s=$(($rows | Measure-Object CsPerSec -Sum).Sum)"
$rows | Sort-Object { $_.UserCore + $_.KernCore } -Descending | Select-Object -First $Top | Format-Table -AutoSize -Wrap | Out-String -Width 220
"--- whole-process state histogram (share of all thread-samples)"
$agg = @{}
foreach ($k in $hist.Keys) { $l = ($k -split '\|')[1]; $agg[$l] = $hist[$k] + [int]$agg[$l] }
$tot = ($agg.Values | Measure-Object -Sum).Sum
$agg.GetEnumerator() | Sort-Object Value -Descending | ForEach-Object { "{0,-20} {1,7:P2}  avg threads in state: {2:N2}" -f $_.Key, ($_.Value / $tot), ($_.Value / $samples) }
