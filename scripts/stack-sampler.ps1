param([int]$TargetPid, [int]$PickSeconds = 3, [int]$TopThreads = 8, [int]$Rounds = 40, [int]$SleepMs = 120, [int]$MaxFrames = 40)
# Read-only stack sampler. Opens the process with QUERY|VM_READ and threads with
# GET_CONTEXT|QUERY only. Never suspends a thread and never writes to the process.
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
public static class StackSampler {
    [DllImport("kernel32.dll", SetLastError=true)] static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError=true)] static extern IntPtr OpenThread(uint access, bool inherit, int tid);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool GetThreadContext(IntPtr hThread, IntPtr ctx);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode)] static extern IntPtr LoadLibraryW(string n);
    [DllImport("kernel32.dll", CharSet=CharSet.Ansi)] static extern IntPtr GetProcAddress(IntPtr h, string n);
    [DllImport("dbghelp.dll")] static extern uint SymSetOptions(uint o);
    [DllImport("dbghelp.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern bool SymInitializeW(IntPtr hProcess, string path, bool invade);
    [DllImport("dbghelp.dll")] static extern bool SymCleanup(IntPtr hProcess);
    [DllImport("dbghelp.dll", SetLastError=true)] static extern bool StackWalk64(uint machine, IntPtr hProcess, IntPtr hThread, IntPtr frame, IntPtr ctx, IntPtr readMem, IntPtr funcTable, IntPtr getModBase, IntPtr translate);
    [DllImport("dbghelp.dll", SetLastError=true)] static extern bool SymFromAddr(IntPtr hProcess, ulong addr, out ulong disp, IntPtr sym);

    class Mod { public ulong Base, End; public string Name; }

    static void Zero(IntPtr p, int bytes) { for (int i = 0; i < bytes; i += 8) Marshal.WriteInt64(p, i, 0); }

    public static List<string> Sample(int pid, int[] tids, int rounds, int sleepMs, int maxFrames) {
        var outp = new List<string>();
        IntPtr hProc = OpenProcess(0x0400 | 0x0010, false, pid);
        if (hProc == IntPtr.Zero) { outp.Add("ERR OpenProcess " + Marshal.GetLastWin32Error()); return outp; }
        var mods = new List<Mod>();
        foreach (ProcessModule m in Process.GetProcessById(pid).Modules)
            mods.Add(new Mod { Base = (ulong)m.BaseAddress.ToInt64(), End = (ulong)m.BaseAddress.ToInt64() + (ulong)m.ModuleMemorySize, Name = m.ModuleName });
        SymSetOptions(0x00000002 | 0x00000004 | 0x00080000);
        if (!SymInitializeW(hProc, null, true)) { outp.Add("ERR SymInitialize " + Marshal.GetLastWin32Error()); CloseHandle(hProc); return outp; }
        IntPtr dbg = LoadLibraryW("dbghelp.dll");
        IntPtr pFta = GetProcAddress(dbg, "SymFunctionTableAccess64");
        IntPtr pGmb = GetProcAddress(dbg, "SymGetModuleBase64");
        IntPtr raw = Marshal.AllocHGlobal(1232 + 32);
        IntPtr ctx = (IntPtr)((raw.ToInt64() + 15) & ~15L);
        IntPtr frame = Marshal.AllocHGlobal(512);
        IntPtr sym = Marshal.AllocHGlobal(88 + 600);
        var names = new Dictionary<ulong, string>();
        var handles = new Dictionary<int, IntPtr>();
        foreach (int tid in tids) { IntPtr h = OpenThread(0x0008 | 0x0040, false, tid); if (h != IntPtr.Zero) handles[tid] = h; }
        for (int r = 0; r < rounds; r++) {
            foreach (var kv in handles) {
                Zero(ctx, 1232);
                Marshal.WriteInt32(ctx, 0x30, 0x10000B);
                if (!GetThreadContext(kv.Value, ctx)) continue;
                long rip = Marshal.ReadInt64(ctx, 0xF8), rsp = Marshal.ReadInt64(ctx, 0x98), rbp = Marshal.ReadInt64(ctx, 0xA0);
                Zero(frame, 512);
                Marshal.WriteInt64(frame, 0, rip); Marshal.WriteInt32(frame, 12, 3);
                Marshal.WriteInt64(frame, 32, rbp); Marshal.WriteInt32(frame, 44, 3);
                Marshal.WriteInt64(frame, 48, rsp); Marshal.WriteInt32(frame, 60, 3);
                var parts = new List<string>();
                for (int f = 0; f < maxFrames; f++) {
                    if (!StackWalk64(0x8664, hProc, kv.Value, frame, ctx, IntPtr.Zero, pFta, pGmb, IntPtr.Zero)) break;
                    ulong pc = (ulong)Marshal.ReadInt64(frame, 0);
                    if (pc == 0) break;
                    string s;
                    if (!names.TryGetValue(pc, out s)) {
                        string mod = "?"; ulong off = pc;
                        foreach (var m in mods) if (pc >= m.Base && pc < m.End) { mod = m.Name; off = pc - m.Base; break; }
                        Zero(sym, 688);
                        Marshal.WriteInt32(sym, 0, 88); Marshal.WriteInt32(sym, 80, 512);
                        ulong disp;
                        if (mod != "?" && SymFromAddr(hProc, pc, out disp, sym)) {
                            int len = Marshal.ReadInt32(sym, 76);
                            string nm = Marshal.PtrToStringAnsi((IntPtr)(sym.ToInt64() + 84), Math.Min(len, 120));
                            s = mod + "!" + nm + "+0x" + disp.ToString("x");
                        } else s = mod + "+0x" + off.ToString("x");
                        names[pc] = s;
                    }
                    parts.Add(s);
                }
                outp.Add(kv.Key + "|" + string.Join(";", parts.ToArray()));
            }
            System.Threading.Thread.Sleep(sleepMs);
        }
        foreach (var h in handles.Values) CloseHandle(h);
        SymCleanup(hProc); CloseHandle(hProc);
        Marshal.FreeHGlobal(raw); Marshal.FreeHGlobal(frame); Marshal.FreeHGlobal(sym);
        return outp;
    }
}
'@
$p = Get-Process -Id $TargetPid
$t1 = @{}; $p.Threads | ForEach-Object { $t1[$_.Id] = $_.TotalProcessorTime.TotalMilliseconds }
Start-Sleep -Seconds $PickSeconds
$p.Refresh()
$hot = $p.Threads | ForEach-Object { [pscustomobject]@{ Tid = $_.Id; D = $(if ($t1.ContainsKey($_.Id)) { $_.TotalProcessorTime.TotalMilliseconds - $t1[$_.Id] } else { 0 }) } } | Sort-Object D -Descending | Select-Object -First $TopThreads
"hot threads (ms CPU in $PickSeconds s): " + (($hot | ForEach-Object { "$($_.Tid)=$([math]::Round($_.D))" }) -join ' ')
$lines = [StackSampler]::Sample($TargetPid, [int[]]($hot.Tid), $Rounds, $SleepMs, $MaxFrames)
$lines | Set-Content -Path (Join-Path $PSScriptRoot 'stacks-raw.txt') -Encoding utf8
"samples=$($lines.Count) errors=$(@($lines | Where-Object { $_ -like 'ERR*' }).Count)"
$lines | Where-Object { $_ -like 'ERR*' } | Select-Object -First 3
$sys = '^(ntdll|KERNELBASE|KERNEL32|ucrtbase|VCRUNTIME140|VCRUNTIME140_1|MSVCP140|msvcp140_1|win32u|USER32)(\.dll)?[!+]'
$parsed = foreach ($l in $lines) { if ($l -like 'ERR*') { continue }; $a = $l -split '\|', 2; $fr = @($a[1] -split ';' | Where-Object { $_ }); if ($fr.Count -eq 0) { continue }; [pscustomobject]@{ Tid = $a[0]; Frames = $fr } }
"--- top frame (what the thread is doing at the instant of the sample)"
$parsed | Group-Object { ($_.Frames[0] -replace '\+0x[0-9a-f]+$', '') } | Sort-Object Count -Descending | Select-Object -First 10 | ForEach-Object { "{0,5}  {1}" -f $_.Count, $_.Name }
"--- system-frame prefix (lock / wait type)"
$parsed | Group-Object { $pre = @(); foreach ($f in $_.Frames) { if ($f -match $sys) { $pre += ($f -replace '\+0x[0-9a-f]+$', '') } else { break } }; ($pre -join ' < ') } | Sort-Object Count -Descending | Select-Object -First 8 | ForEach-Object { "{0,5}  {1}" -f $_.Count, $_.Name }
"--- first 3 non-system frames (who asked for the lock)"
$parsed | Group-Object { $ns = @($_.Frames | Where-Object { $_ -notmatch $sys }); (@($ns | Select-Object -First 3) -join ' < ') } | Sort-Object Count -Descending | Select-Object -First 14 | ForEach-Object { "{0,5}  {1}" -f $_.Count, $_.Name }
"--- module chain, top to bottom (collapsed)"
$parsed | Group-Object { $ch = @(); foreach ($f in $_.Frames) { $m = ($f -split '[!+]')[0]; if ($ch.Count -eq 0 -or $ch[-1] -ne $m) { $ch += $m } }; (@($ch | Select-Object -First 9) -join ' < ') } | Sort-Object Count -Descending | Select-Object -First 10 | ForEach-Object { "{0,5}  {1}" -f $_.Count, $_.Name }
