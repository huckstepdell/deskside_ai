<#
.SYNOPSIS
    Starts an Intel NPU inference server on Windows (OVMS by default, or openvino-genai Python).
.EXAMPLE
    .\scripts\Start-NpuNode.ps1 -Profile ultra7-265hx
    .\scripts\Start-NpuNode.ps1 -Profile ultra5-335 -Background
    .\scripts\Start-NpuNode.ps1 -Profile ultra7-265hx -Backend python
#>
param(
    [ValidateSet("ultra7-265hx", "ultra5-335")]
    [string]$Profile = "ultra5-335",
    [ValidateSet("ovms", "python")]
    [string]$Backend = "ovms",
    [string]$Model,
    [string]$EmbedModel,
    [string]$Device = "NPU",
    [int]$Port = 0,
    [string]$OvmsDir = (Join-Path $env:LOCALAPPDATA "ovms"),
    [string]$ModelRepo = (Join-Path $env:LOCALAPPDATA "ovms-models"),
    [switch]$Background
)

$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$profilePath = Join-Path $repoRoot "profiles\$Profile.json"
if (-not (Test-Path $profilePath)) {
    Write-Error "Profile not found: $profilePath"
}

$cfg = Get-Content $profilePath -Raw | ConvertFrom-Json
if (-not $Model) {
    $Model = $cfg.env.OV_MODEL
}
if ($Port -le 0) {
    $Port = if ($cfg.env.OV_PORT) { [int]$cfg.env.OV_PORT } else { 8000 }
}

if ($Backend -eq "ovms") {
    $ovmsExe = $null
    if (Test-Path $OvmsDir) {
        $ovmsExe = (Get-ChildItem -Path $OvmsDir -Filter "ovms.exe" -Recurse | Select-Object -First 1).FullName
    }
    if (-not $ovmsExe) {
        $cmd = Get-Command ovms -ErrorAction SilentlyContinue
        if ($cmd) { $ovmsExe = $cmd.Source }
    }
    if (-not $ovmsExe) {
        Write-Error "ovms.exe not found. Run .\scripts\Install-Ovms.ps1 first."
    }

    $ovmsRoot = Split-Path -Parent $ovmsExe
    foreach ($candidate in @((Join-Path $OvmsDir "setupvars.ps1"), (Join-Path $ovmsRoot "setupvars.ps1"), (Join-Path (Split-Path -Parent $ovmsRoot) "setupvars.ps1"))) {
        if (Test-Path $candidate) {
            Write-Host "==> Sourcing $candidate..." -ForegroundColor DarkGray
            . $candidate
            break
        }
    }

    New-Item -ItemType Directory -Path $ModelRepo -Force | Out-Null
    $maxPromptLen = if ($cfg.env.OV_MAX_PROMPT_LEN) { [int]$cfg.env.OV_MAX_PROMPT_LEN } else { 28672 }
    $graphFile = Join-Path $ModelRepo "$($Model -replace '/', '\')\graph.pbtxt"
    if ((Test-Path $graphFile) -and -not ((Get-Content $graphFile -Raw) -match "MAX_PROMPT_LEN.*$maxPromptLen")) {
        Remove-Item $graphFile -Force -ErrorAction SilentlyContinue
    }
    $ovmsArgs = @(
        "--source_model", $Model,
        "--model_repository_path", $ModelRepo,
        "--target_device", $Device,
        "--task", "text_generation",
        "--max_prompt_len", $maxPromptLen,
        "--rest_port", $Port,
        "--rest_bind_address", "0.0.0.0"
    )

    Write-Host "==> Starting OVMS ($Device) on 0.0.0.0:$Port with '$Model'..." -ForegroundColor Cyan
    if ($Background) {
        $logOut = Join-Path $ModelRepo "ovms.log"
        $logErr = Join-Path $ModelRepo "ovms.err.log"
        $proc = Start-Process -FilePath $ovmsExe -ArgumentList $ovmsArgs -PassThru -WindowStyle Hidden -RedirectStandardOutput $logOut -RedirectStandardError $logErr
        $proc.Id | Set-Content (Join-Path $ModelRepo "ovms.pid")
        Write-Host "Started in background (PID $($proc.Id)). Logs: $logOut" -ForegroundColor Green
        Write-Host "OpenAI endpoint: http://<host>:$Port/v3" -ForegroundColor DarkGray
        Write-Host "Stop with: .\scripts\Stop-NpuNode.ps1" -ForegroundColor DarkGray
    } else {
        & $ovmsExe @ovmsArgs
    }
    exit 0
}

# Python openvino-genai backend
$maxPromptLen = if ($cfg.env.OV_MAX_PROMPT_LEN) { [int]$cfg.env.OV_MAX_PROMPT_LEN } else { 4096 }
$maxNewTokens = if ($cfg.env.OV_MAX_NEW_TOKENS) { [int]$cfg.env.OV_MAX_NEW_TOKENS } else { 1024 }

$venvDir = Join-Path $repoRoot ".venv-npu"
$pyExe = Join-Path $venvDir "Scripts\python.exe"
if (-not (Test-Path $pyExe)) {
    Write-Host "==> Creating Python venv at $venvDir..." -ForegroundColor Cyan
    if (Get-Command py -ErrorAction SilentlyContinue) {
        $created = $false
        foreach ($ver in @("-3.12", "-3.13", "-3.11")) {
            & py $ver -m venv $venvDir 2>$null
            if ($LASTEXITCODE -eq 0) { $created = $true; break }
        }
        if (-not $created) { python -m venv $venvDir }
    } else {
        python -m venv $venvDir
    }
    if ($LASTEXITCODE -ne 0) { Write-Error "Failed to create Python venv." }

    & $pyExe -m pip install --upgrade pip
    & $pyExe -m pip install -r (Join-Path $repoRoot "requirements-npu.txt")
    if ($LASTEXITCODE -ne 0) {
        $verOut = & $pyExe --version
        Remove-Item $venvDir -Recurse -Force -ErrorAction SilentlyContinue
        Write-Error "pip install failed (venv Python was $verOut). Install Python 3.12 (e.g. winget install Python.Python.3.12) or use -Backend ovms."
    }
}

Write-Host "==> Starting OpenVINO GenAI ($Device) on 0.0.0.0:$Port with '$Model'..." -ForegroundColor Cyan
$serverScript = Join-Path $repoRoot "scripts\ov_npu_server.py"
$argsList = @($serverScript, "--device", $Device, "--host", "0.0.0.0", "--port", $Port, "--max-prompt-len", $maxPromptLen, "--max-new-tokens", $maxNewTokens)
if ($Model -and $Model -ne "none") { $argsList += @("--model", $Model) }
if ($EmbedModel) { $argsList += @("--embed-model", $EmbedModel) }

if ($Background) {
    $logOut = Join-Path $venvDir "npu-server.log"
    $logErr = Join-Path $venvDir "npu-server.err.log"
    $proc = Start-Process -FilePath $pyExe -ArgumentList $argsList -PassThru -WindowStyle Hidden -RedirectStandardOutput $logOut -RedirectStandardError $logErr
    $proc.Id | Set-Content (Join-Path $venvDir "npu-server.pid")
    Write-Host "Started in background (PID $($proc.Id)). Logs: $logOut" -ForegroundColor Green
    Write-Host "Stop with: .\scripts\Stop-NpuNode.ps1" -ForegroundColor DarkGray
} else {
    & $pyExe @argsList
}
