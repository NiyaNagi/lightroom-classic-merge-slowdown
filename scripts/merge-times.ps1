param([string]$Root = '<photo-folder>, [string]$OutCsv)
# Lists merged DNG files written today with their pixel dimensions (read from the TIFF/DNG IFDs) and the gap
# since the previous merged file. Read-only.
function Read-Ifd([IO.BinaryReader]$br, [long]$off, [bool]$le) {
    $res = @{ W = 0; H = 0; Sub = @(); Model = ''; NewSub = -1 }
    $br.BaseStream.Position = $off
    $rd16 = { $b = $br.ReadBytes(2); if ($le) { [BitConverter]::ToUInt16($b, 0) } else { [uint16](($b[0] -shl 8) -bor $b[1]) } }
    $rd32 = { $b = $br.ReadBytes(4); if (-not $le) { [array]::Reverse($b) }; [BitConverter]::ToUInt32($b, 0) }
    $n = & $rd16
    for ($i = 0; $i -lt $n; $i++) {
        $br.BaseStream.Position = $off + 2 + 12 * $i
        $tag = & $rd16; $type = & $rd16; $cnt = & $rd32
        $valPos = $br.BaseStream.Position
        $val = if ($type -eq 3) { & $rd16 } else { & $rd32 }
        switch ($tag) {
            254 { $res.NewSub = [int]$val }
            256 { $res.W = [int]$val }
            257 { $res.H = [int]$val }
            272 { if ($cnt -le 4) { $br.BaseStream.Position = $valPos } else { $br.BaseStream.Position = $val }; $res.Model = ([Text.Encoding]::ASCII.GetString($br.ReadBytes([int][math]::Min($cnt, 64)))).Trim([char]0, ' ') }
            330 { if ($cnt -eq 1) { $res.Sub = @([long]$val) } else { $br.BaseStream.Position = $val; $res.Sub = @(1..$cnt | ForEach-Object { [long](& $rd32) }) } }
        }
    }
    $res
}
$since = (Get-Date).Date
$files = @([IO.Directory]::EnumerateFiles($Root, '*.dng', [IO.SearchOption]::AllDirectories) | ForEach-Object { New-Object IO.FileInfo $_ } | Where-Object { $_.CreationTime -ge $since -and $_.Name -match '-(HDR|Pano|HDR-Pano)\.dng$' } | Sort-Object LastWriteTime)
$prev = $null
$rows = foreach ($f in $files) {
    $w = 0; $h = 0; $model = ''
    try {
        $fs = [IO.File]::Open($f.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        $br = New-Object IO.BinaryReader $fs
        $bo = $br.ReadBytes(2); $le = ($bo[0] -eq 0x49); [void]$br.ReadBytes(2)
        $b = $br.ReadBytes(4); if (-not $le) { [array]::Reverse($b) }; $ifd0 = [BitConverter]::ToUInt32($b, 0)
        $i0 = Read-Ifd $br $ifd0 $le
        $model = $i0.Model; $w = $i0.W; $h = $i0.H
        foreach ($s in $i0.Sub) { $si = Read-Ifd $br $s $le; if (([long]$si.W * $si.H) -gt ([long]$w * $h)) { $w = $si.W; $h = $si.H } }
        $br.Close(); $fs.Close()
    } catch { $model = "parse error: $($_.Exception.Message)" }
    $gap = if ($prev) { ($f.LastWriteTime - $prev).TotalMinutes } else { $null }
    $prev = $f.LastWriteTime
    [pscustomobject]@{ finished = $f.LastWriteTime.ToString('HH:mm:ss'); file = $f.Name; kind = ($f.Name -replace '^.*?-(HDR-Pano|HDR|Pano)\.dng$', '$1'); width = $w; height = $h; megapixels = [math]::Round(([long]$w * $h) / 1e6, 1); size_mb = [math]::Round($f.Length / 1MB, 0); gap_min = if ($null -ne $gap) { [math]::Round($gap, 1) } else { '' }; model = $model }
}
$rows | Format-Table finished, file, kind, megapixels, size_mb, gap_min, model -AutoSize | Out-String -Width 200
if ($OutCsv) { $rows | Select-Object finished, file, kind, width, height, megapixels, size_mb, gap_min | Export-Csv -Path $OutCsv -NoTypeInformation -Encoding UTF8; "wrote $OutCsv" }
