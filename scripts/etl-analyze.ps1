param([string]$Etl, [int]$TargetPid, [string]$Tag)
# Runs xperf analysis actions on one ETL and prints compact summaries.
$x = 'C:\Program Files (x86)\Windows Kits\10\Windows Performance Toolkit\xperf.exe'
$env:_NT_SYMBOL_PATH = 'D:\LrTrace\sym'
$rep = 'D:\LrTrace\reports'
$heap = Join-Path $rep "$Tag-heap.txt"
$prof = Join-Path $rep "$Tag-profile.html"
$cs = Join-Path $rep "$Tag-cswitch.html"
$hf = Join-Path $rep "$Tag-hardfault.txt"
& $x -i $Etl -o $heap -a heap -pid $TargetPid 2>&1 | Out-Null
& $x -i $Etl -o $prof -a stack -pid $TargetPid -event Profile -butterfly 30 2>&1 | Out-Null
& $x -i $Etl -o $cs -a stack -pid $TargetPid -event CSwitch -butterfly 30 2>&1 | Out-Null
& $x -i $Etl -o $hf -a hardfault -file -bytes 2>&1 | Out-Null
"=== $Tag heap"
if (Test-Path $heap) { [IO.File]::ReadAllLines($heap) | Where-Object { $_ -match 'Heap totals|Alloc#|TOTAL|^\s+\d+,' } | Select-Object -First 8 }
function Table($path, $title, $rows) {
    if (-not (Test-Path $path)) { "missing $path"; return }
    $t = [IO.File]::ReadAllText($path)
    $i = $t.IndexOf(">$title</h2>")
    if ($i -lt 0) { "no section $title"; return }
    $seg = $t.Substring($i, [math]::Min(60000, $t.Length - $i))
    $n = 0
    foreach ($m in [regex]::Matches($seg, '(?s)<tr[^>]*>(.*?)</tr>')) {
        $cells = [regex]::Matches($m.Groups[1].Value, '(?s)<t[dh][^>]*>(.*?)</t[dh]>') | ForEach-Object { ($_.Groups[1].Value -replace '<[^>]+>', '' -replace '&nbsp;', ' ' -replace '&lt;', '<' -replace '&gt;', '>' -replace '&amp;', '&').Trim() }
        if ($cells.Count -ge 3) { ($cells | Select-Object -First 5) -join ' | '; $n++ }
        if ($n -ge $rows) { break }
    }
}
"=== $Tag profile: modules by exclusive hits"
Table $prof 'Modules by Exclusive Hits' 10
"=== $Tag profile: functions by exclusive hits"
Table $prof 'Functions by Exclusive Hits' 14
"=== $Tag cswitch: functions by exclusive hits"
Table $cs 'Functions by Exclusive Hits' 8
"=== $Tag cswitch: functions by uni-inclusive hits"
Table $cs 'Functions by UniInclusive Hits' 22
"=== $Tag hardfault (Lightroom lines)"
if (Test-Path $hf) { $l = [IO.File]::ReadAllLines($hf); "lines=$($l.Count)"; $l | Where-Object { $_ -match 'Lightroom' } | Select-Object -First 6 }
