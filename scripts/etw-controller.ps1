param([string]$MonDir = $PSScriptRoot, [string]$Root = 'D:\LrTrace', [double]$MaxHours = 36, [int]$MaxCaptures = 24, [double]$MaxGB = 120)
# Elevated trace controller. Decides WHEN to take an ETW capture of Lightroom; etw-capture.ps1 does the capture.
# It only ever runs that one fixed capture recipe. Triggers:
#   fast      once, the first time Lightroom holds >= 4 cores for a minute (healthy baseline)
#   slow      Lightroom was fast earlier (>= 6 cores) but has sat between 0.7 and 2.5 cores for 5 minutes
#   periodic  every 90 minutes while Lightroom is working
#   manual    a file named capture-now.txt appears in $Root
$tl = Join-Path $MonDir 'timeline.csv'
$trigger = Join-Path $Root 'capture-now.txt'
$clog = Join-Path $Root 'controller.log'
$cap = Join-Path $PSScriptRoot 'etw-capture.ps1'
function L($m) { "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $m" | Out-File -FilePath $clog -Append -Encoding utf8 }
L "armed, waiting for Lightroom.exe (max $MaxCaptures captures, $MaxGB GB)"
$stop = (Get-Date).AddHours($MaxHours)
$count = 0; $lastCap = [datetime]::MinValue; $fastDone = $false; $peak = 0.0; $sawLr = $false; $lrStart = $null
while ((Get-Date) -lt $stop) {
    Start-Sleep -Seconds 10
    $lr = Get-Process Lightroom -ErrorAction SilentlyContinue | Sort-Object WorkingSet64 -Descending | Select-Object -First 1
    if (-not $lr) { if ($sawLr) { L "Lightroom exited, controller stopping"; break }; continue }
    if (-not $sawLr) { $sawLr = $true; $lrStart = $lr.StartTime; L "attached to Lightroom pid=$($lr.Id) started=$($lrStart.ToString('HH:mm:ss'))" }
    $label = $null
    if (Test-Path $trigger) { Remove-Item $trigger -Force -ErrorAction SilentlyContinue; $label = 'manual' }
    $rows = @()
    if (Test-Path $tl) {
        $rows = @(Get-Content $tl -Tail 31 -ErrorAction SilentlyContinue | Where-Object { $_ -match '^\d{4}-' } | ForEach-Object { $a = $_ -split ','; [pscustomobject]@{ T = [datetime]$a[0]; Up = [double]$a[1]; Cores = [double]$a[2] } } | Where-Object { $_.T -ge $lrStart })
    }
    if (-not $label -and $rows.Count -ge 6) {
        $last6 = $rows | Select-Object -Last 6
        $min6 = ($last6 | Measure-Object Cores -Minimum).Minimum
        $avg6 = ($last6 | Measure-Object Cores -Average).Average
        if ($avg6 -gt $peak) { $peak = $avg6 }
        $up = $rows[-1].Up
        $sinceCap = ((Get-Date) - $lastCap).TotalMinutes
        if (-not $fastDone -and $up -ge 2 -and $min6 -ge 4) { $label = 'fast'; $fastDone = $true }
        elseif ($peak -ge 6 -and $rows.Count -ge 30 -and ($rows | Measure-Object Cores -Maximum).Maximum -le 2.5 -and ($rows | Measure-Object Cores -Minimum).Minimum -ge 0.7 -and $sinceCap -ge 45) { $label = 'slow' }
        elseif ($avg6 -ge 0.8 -and $sinceCap -ge 90 -and ($fastDone -or $up -ge 20)) { $label = 'periodic' }
    }
    if ($label) {
        $etlDir = Join-Path $Root 'etl'
        $usedGB = (@(Get-ChildItem $etlDir -File -ErrorAction SilentlyContinue) | Measure-Object Length -Sum).Sum / 1GB
        $freeGB = (Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$($Root.Substring(0,2))'").FreeSpace / 1GB
        if ($count -ge $MaxCaptures -or $usedGB -ge $MaxGB -or $freeGB -lt 30) { L "skip $label capture: limits reached (count=$count used=$([math]::Round($usedGB,1))GB free=$([math]::Round($freeGB))GB)"; $lastCap = Get-Date; continue }
        L "capture $label begins (peak=$([math]::Round($peak,1)) cores)"
        try { & $cap -TargetPid $lr.Id -Label $label -KernelSeconds 15 -HeapSeconds 6 -Root $Root } catch { L "capture error: $($_.Exception.Message)" }
        $count++; $lastCap = Get-Date
        L "capture $label done (total captures=$count)"
    }
}
L "controller stopped"
