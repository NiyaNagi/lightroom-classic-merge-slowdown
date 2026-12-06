param([string]$OutDir = $PSScriptRoot, [double]$MaxHours = 36, [string]$ProcessName = 'Lightroom')
# Read-only Lightroom monitor. Waits for Lightroom.exe, then records:
#   timeline.csv   one row every ~10 s (CPU cores used, running/ready threads, memory, I/O)
#   snapshots.log  periodic thread-state, call-stack and heap-layout snapshots
# It never suspends, writes to, or signals the Lightroom process.
$ErrorActionPreference = 'Continue'
$tl = Join-Path $OutDir 'timeline.csv'
$snap = Join-Path $OutDir 'snapshots.log'
$status = Join-Path $OutDir 'monitor-status.txt'
$sysRx = '^(ntdll|KERNELBASE|KERNEL32|ucrtbase|VCRUNTIME140|VCRUNTIME140_1|MSVCP140|msvcp140_1|win32u|USER32)(\.dll)?[!+]'
$allocRx = 'ucrtbase\.dll!_?(malloc|free|realloc|calloc|recalloc|aligned)|ntdll\.dll!Rtl(Allocate|Free|ReAllocate)Heap'

function Write-Status($msg) { "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $msg" | Set-Content -Path $status -Encoding utf8 }
function Add-Snap($text) { $text | Out-File -FilePath $snap -Append -Encoding utf8 }

function Get-AllocSummary($rawFile) {
    $w = 0; $r = 0; $ow = 0; $work = 0; $n = 0
    foreach ($l in [IO.File]::ReadAllLines($rawFile)) {
        if ($l -like 'ERR*') { continue }
        $fr = @(($l -split '\|', 2)[1] -split ';' | Where-Object { $_ })
        if ($fr.Count -eq 0) { continue }
        $n++
        $pre = @(); foreach ($f in $fr) { if ($f -match $sysRx) { $pre += $f } else { break } }
        $inAlloc = (($pre -join ';') -match $allocRx)
        $waiting = ($fr[0] -match '^(ntdll\.dll!(NtWaitFor|ZwWaitFor|NtDelayExecution|NtRemoveIoCompletion)|win32u\.dll!NtUserMsgWait)')
        if ($waiting -and $inAlloc) { $w++ } elseif ($inAlloc) { $r++ } elseif ($waiting) { $ow++ } else { $work++ }
    }
    if ($n -eq 0) { return "ALLOC_SUMMARY samples=0" }
    "ALLOC_SUMMARY samples=$n waiting_in_allocator={0:P0} running_in_allocator={1:P0} other_wait={2:P0} real_work={3:P0}" -f ($w / $n), ($r / $n), ($ow / $n), ($work / $n)
}

Write-Status "armed, waiting for Lightroom.exe"
$p = $null
while (-not $p) { $p = Get-Process $ProcessName -ErrorAction SilentlyContinue | Sort-Object WorkingSet64 -Descending | Select-Object -First 1; if (-not $p) { Start-Sleep -Seconds 2 } }
$lrPid = $p.Id
$launch = $p.StartTime
"time,uptime_min,cores,running,ready,threads,handles,ws_gb,private_gb,read_mbps,write_mbps" | Set-Content -Path $tl -Encoding utf8
Add-Snap "=== Lightroom pid=$lrPid started=$($launch.ToString('yyyy-MM-dd HH:mm:ss')) monitor attached $(Get-Date -Format 'HH:mm:ss') ==="
Write-Status "attached to Lightroom pid=$lrPid (started $($launch.ToString('HH:mm:ss')))"

$prevCpu = $p.TotalProcessorTime.TotalSeconds
$prevIo = Get-CimInstance Win32_Process -Filter "ProcessId=$lrPid"
$sw = [Diagnostics.Stopwatch]::StartNew()
$lastSnap = -999.0
$snapCount = 0
$stop = (Get-Date).AddHours($MaxHours)
while ((Get-Date) -lt $stop) {
    $t0 = $sw.Elapsed.TotalSeconds
    $run = 0; $rdy = 0; $k = 0; $q = $null
    while ($sw.Elapsed.TotalSeconds - $t0 -lt 10) {
        $q = Get-Process -Id $lrPid -ErrorAction SilentlyContinue
        if (-not $q) { break }
        $run += @($q.Threads | Where-Object { $_.ThreadState -eq 'Running' }).Count
        $rdy += @($q.Threads | Where-Object { $_.ThreadState -eq 'Ready' }).Count
        $k++
        Start-Sleep -Milliseconds 500
    }
    if (-not $q) { Add-Snap "=== Lightroom exited $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ==="; break }
    $el = $sw.Elapsed.TotalSeconds - $t0
    $cpu = $q.TotalProcessorTime.TotalSeconds
    $cores = ($cpu - $prevCpu) / $el; $prevCpu = $cpu
    $io = Get-CimInstance Win32_Process -Filter "ProcessId=$lrPid"
    $up = ((Get-Date) - $launch).TotalMinutes
    $rd = 0; $wr = 0
    if ($io -and $prevIo) { $rd = ($io.ReadTransferCount - $prevIo.ReadTransferCount) / 1MB / $el; $wr = ($io.WriteTransferCount - $prevIo.WriteTransferCount) / 1MB / $el }
    $prevIo = $io
    ("{0},{1:F1},{2:F2},{3:F2},{4:F2},{5},{6},{7:F2},{8:F2},{9:F1},{10:F1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $up, $cores, ($run / [math]::Max($k, 1)), ($rdy / [math]::Max($k, 1)), $q.Threads.Count, $q.HandleCount, ($q.WorkingSet64 / 1GB), ($q.PrivateMemorySize64 / 1GB), $rd, $wr) | Out-File -FilePath $tl -Append -Encoding utf8

    # Snapshot cadence: every 3 min during the first 45 min, then every 10 min. Skip stack work when idle.
    $every = if ($up -lt 45) { 3 } else { 10 }
    if (($up - $lastSnap) -ge $every) {
        $lastSnap = $up; $snapCount++
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        Add-Snap ""
        Add-Snap ("##### SNAPSHOT {0}  uptime_min={1:N1}  cores_last_10s={2:N2}  private_gb={3:N1}" -f $stamp, $up, $cores, ($q.PrivateMemorySize64 / 1GB))
        try {
            if ($cores -ge 0.5) {
                Add-Snap "--- thread states"
                Add-Snap ((& (Join-Path $PSScriptRoot 'thread-sampler.ps1') -TargetPid $lrPid -Seconds 6 -Top 10 | Out-String).TrimEnd())
                Add-Snap "--- stacks"
                Add-Snap ((& (Join-Path $PSScriptRoot 'stack-sampler.ps1') -TargetPid $lrPid -PickSeconds 2 -TopThreads 10 -Rounds 25 -SleepMs 100 | Out-String).TrimEnd())
                $raw = Join-Path $PSScriptRoot 'stacks-raw.txt'
                $stackDir = Join-Path $OutDir 'stacks'; if (-not (Test-Path $stackDir)) { New-Item -ItemType Directory -Force -Path $stackDir | Out-Null }
                if (Test-Path $raw) { Add-Snap (Get-AllocSummary $raw); Copy-Item $raw (Join-Path $stackDir "stacks-$stamp.txt") -Force }
            } else { Add-Snap "idle (under 0.5 cores): thread and stack sampling skipped" }
            if ($snapCount -eq 1 -or ($snapCount % 3) -eq 0 -or $cores -ge 0.5) {
                Add-Snap "--- memory layout"
                Add-Snap ((& (Join-Path $PSScriptRoot 'vm-layout.ps1') -TargetPid $lrPid | Out-String).TrimEnd())
            }
        } catch { Add-Snap "snapshot error: $($_.Exception.Message)" }
        Write-Status "attached to Lightroom pid=$lrPid ; snapshots=$snapCount ; last=$stamp ; cores=$([math]::Round($cores,2)) ; private_gb=$([math]::Round($q.PrivateMemorySize64/1GB,1))"
    }
}
Write-Status "stopped (Lightroom exited or time limit reached) ; snapshots=$snapCount"
