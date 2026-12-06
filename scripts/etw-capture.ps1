param([int]$TargetPid, [string]$Label = 'manual', [int]$KernelSeconds = 20, [int]$HeapSeconds = 8, [string]$Root = 'D:\LrTrace')
# One ETW capture. Must run elevated. Records, system-wide, for $KernelSeconds:
#   CPU sampling (1 ms), context switches and ready-thread events with stacks (lock wait analysis),
#   VirtualAlloc/VirtualFree with stacks.
# and for the first $HeapSeconds, in the target process only:
#   every heap alloc / realloc / free with size and stack.
# ETW does not suspend the target. Heap tracing slows the target's allocations while it is on.
$x ='C:\Program Files (x86)\Windows Kits\10\Windows Performance Toolkit\xperf.exe'
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$tmp = Join-Path $Root 'tmp'
$k = Join-Path $tmp "kernel-$stamp.etl"
$h = Join-Path $tmp "heap-$stamp.etl"
$out = Join-Path $Root "etl\$stamp-$Label.etl"
$log = Join-Path $Root 'capture.log'
function L($m) { "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $m" | Out-File -FilePath $log -Append -Encoding utf8 }
L "BEGIN label=$Label pid=$TargetPid kernel=${KernelSeconds}s heap=${HeapSeconds}s"
$o = (& $x -on PROC_THREAD+LOADER+PROFILE+CSWITCH+DISPATCHER+VIRT_ALLOC+HARD_FAULTS+FILENAME+FILE_IO+FILE_IO_INIT -stackwalk Profile+CSwitch+ReadyThread+VirtualAlloc+VirtualFree+HardFault -BufferSize 1024 -MinBuffers 512 -MaxBuffers 2048 -f $k 2>&1 | Out-String).Trim()
L "kernel start exit=$LASTEXITCODE $o"
if ($LASTEXITCODE -ne 0) { L "ABORT kernel logger did not start"; return }
$heapOk = $false
if ($HeapSeconds -gt 0 -and $TargetPid -gt 0) {
    $o = (& $x -start LrHeap -heap -Pids $TargetPid -BufferSize 1024 -MinBuffers 256 -MaxBuffers 1024 -stackwalk HeapAlloc+HeapRealloc+HeapFree -f $h 2>&1 | Out-String).Trim()
    L "heap start exit=$LASTEXITCODE $o"
    if ($LASTEXITCODE -eq 0) { $heapOk = $true; Start-Sleep -Seconds $HeapSeconds; $o = (& $x -stop LrHeap 2>&1 | Out-String).Trim(); L "heap stop exit=$LASTEXITCODE" }
}
$rest = $KernelSeconds - $(if ($heapOk) { $HeapSeconds } else { 0 })
if ($rest -gt 0) { Start-Sleep -Seconds $rest }
$o = (& $x -stop 2>&1 | Out-String).Trim()
L "kernel stop exit=$LASTEXITCODE"
if ($heapOk -and (Test-Path $h)) { $o = (& $x -merge $k $h $out 2>&1 | Out-String).Trim() } else { $o = (& $x -merge $k $out 2>&1 | Out-String).Trim() }
L "merge exit=$LASTEXITCODE"
if (Test-Path $out) { Remove-Item $k, $h -Force -ErrorAction SilentlyContinue; L ("END file={0} size_MB={1:N0}" -f $out, ((Get-Item $out).Length / 1MB)) } else { L "END merge failed, raw files kept in $tmp : $o" }
