param([int]$TargetPid)
# Read-only address-space summary via VirtualQueryEx (PROCESS_QUERY_INFORMATION only).
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class VmScan {
    [DllImport("kernel32.dll", SetLastError=true)] static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll", SetLastError=true)] static extern IntPtr VirtualQueryEx(IntPtr h, IntPtr addr, IntPtr buf, IntPtr len);
    public class Alloc { public ulong Base, Reserve, Commit; public int Pieces, CommitRuns; public uint Type; }
    public static List<Alloc> Scan(int pid, out ulong freeLargest, out ulong freeTotal, out int freeRegions) {
        var list = new List<Alloc>(); freeLargest = 0; freeTotal = 0; freeRegions = 0;
        IntPtr h = OpenProcess(0x0400, false, pid);
        if (h == IntPtr.Zero) return list;
        IntPtr buf = Marshal.AllocHGlobal(64);
        ulong addr = 0; Alloc cur = null; bool lastCommit = false;
        while (addr < 0x7FFFFFFF0000UL) {
            if (VirtualQueryEx(h, (IntPtr)(long)addr, buf, (IntPtr)48) == IntPtr.Zero) break;
            ulong ab = (ulong)Marshal.ReadInt64(buf, 8);
            ulong size = (ulong)Marshal.ReadInt64(buf, 0x18);
            uint state = (uint)Marshal.ReadInt32(buf, 0x20);
            uint type = (uint)Marshal.ReadInt32(buf, 0x28);
            if (state == 0x10000) { freeRegions++; freeTotal += size; if (size > freeLargest) freeLargest = size; cur = null; }
            else {
                if (cur == null || cur.Base != ab) { cur = new Alloc { Base = ab, Type = type }; list.Add(cur); lastCommit = false; }
                cur.Reserve += size; cur.Pieces++;
                bool c = state == 0x1000;
                if (c) { cur.Commit += size; if (!lastCommit) cur.CommitRuns++; }
                lastCommit = c;
            }
            addr += size;
        }
        Marshal.FreeHGlobal(buf); CloseHandle(h);
        return list;
    }
}
'@
$fl = [uint64]0; $ft = [uint64]0; $fr = 0
$sw = [Diagnostics.Stopwatch]::StartNew()
$a = [VmScan]::Scan($TargetPid, [ref]$fl, [ref]$ft, [ref]$fr)
"scan_ms=$($sw.ElapsedMilliseconds) allocations=$($a.Count)"
$priv = $a | Where-Object { $_.Type -eq 0x20000 }
"private: allocations=$($priv.Count) reserve_GB=$([math]::Round(($priv | Measure-Object Reserve -Sum).Sum/1GB,1)) commit_GB=$([math]::Round(($priv | Measure-Object Commit -Sum).Sum/1GB,1)) commit_runs=$(($priv | Measure-Object CommitRuns -Sum).Sum)"
"mapped : allocations=$(@($a | Where-Object { $_.Type -eq 0x40000 }).Count) commit_GB=$([math]::Round((($a | Where-Object { $_.Type -eq 0x40000 }) | Measure-Object Commit -Sum).Sum/1GB,1))"
"image  : allocations=$(@($a | Where-Object { $_.Type -eq 0x1000000 }).Count)"
"--- private allocations by reserve size"
$buckets = @(@('<64KB',0,64KB),@('64KB-1MB',64KB,1MB),@('1-2MB',1MB,2MB),@('2-16MB',2MB,16MB),@('16-17MB (heap segment size)',16MB,17MB),@('17-64MB',17MB,64MB),@('64-256MB',64MB,256MB),@('256MB-1GB',256MB,1GB),@('>1GB',1GB,[uint64]::MaxValue))
foreach ($b in $buckets) { $g = @($priv | Where-Object { $_.Reserve -ge $b[1] -and $_.Reserve -lt $b[2] }); if ($g.Count) { "{0,-28} n={1,7}  reserve_GB={2,7:N2}  commit_GB={3,7:N2}  commit_runs={4,8}  avg_runs/alloc={5,6:N1}" -f $b[0], $g.Count, (($g | Measure-Object Reserve -Sum).Sum/1GB), (($g | Measure-Object Commit -Sum).Sum/1GB), ($g | Measure-Object CommitRuns -Sum).Sum, (($g | Measure-Object CommitRuns -Average).Average) } }
"--- most common exact reserve sizes (private)"
$priv | Group-Object Reserve | Sort-Object Count -Descending | Select-Object -First 8 | ForEach-Object { "{0,7} x {1,10:N0} KB   commit_GB={2:N2}" -f $_.Count, ([uint64]$_.Name/1KB), (($_.Group | Measure-Object Commit -Sum).Sum/1GB) }
