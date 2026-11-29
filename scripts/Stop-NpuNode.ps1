<#
.SYNOPSIS
    Stops any running OVMS or OpenVINO GenAI NPU server started by Start-NpuNode.ps1.
.EXAMPLE
    .\scripts\Stop-NpuNode.ps1
#>
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$stopped = $false

$pidFiles = @(
    (Join-Path $env:LOCALAPPDATA "ovms-models\ovms.pid"),
    (Join-Path $repoRoot ".venv-npu\npu-server.pid")
)
foreach ($pidFile in $pidFiles) {
    if (Test-Path $pidFile) {
        $savedPid = (Get-Content $pidFile -Raw).Trim()
        if ($savedPid -match '^\d+$') {
            $proc = Get-Process -Id ([int]$savedPid) -ErrorAction SilentlyContinue
            if ($proc) {
                Stop-Process -Id $proc.Id -Force
                Write-Host "Stopped NPU server (PID $($proc.Id))." -ForegroundColor Green
                $stopped = $true
            }
        }
        Remove-Item $pidFile -Force -ErrorAction SilentlyContinue
    }
}

foreach ($proc in (Get-Process -Name "ovms" -ErrorAction SilentlyContinue)) {
    Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    Write-Host "Stopped OVMS (PID $($proc.Id))." -ForegroundColor Green
    $stopped = $true
}

$pyProcs = Get-CimInstance Win32_Process -Filter "CommandLine LIKE '%ov_npu_server.py%'" -ErrorAction SilentlyContinue
foreach ($p in $pyProcs) {
    Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
    Write-Host "Stopped Python NPU server (PID $($p.ProcessId))." -ForegroundColor Green
    $stopped = $true
}

if (-not $stopped) {
    Write-Host "No running NPU server found." -ForegroundColor DarkGray
}
