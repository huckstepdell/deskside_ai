<#
.SYNOPSIS
    Installs or updates OpenVINO Model Server (OVMS) from the latest GitHub release on Windows.
.EXAMPLE
    .\scripts\Install-Ovms.ps1
    .\scripts\Install-Ovms.ps1 -InstallDir C:\ovms -Force
#>
param(
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA "ovms"),
    [string]$Version = "latest",
    [switch]$Force
)

$ErrorActionPreference = "Stop"

$apiUrl = if ($Version -eq "latest") {
    "https://api.github.com/repos/openvinotoolkit/model_server/releases/latest"
} else {
    "https://api.github.com/repos/openvinotoolkit/model_server/releases/tags/$Version"
}

Write-Host "==> Checking openvinotoolkit/model_server ($Version)..." -ForegroundColor Cyan
$headers = @{ "User-Agent" = "deskside_ai-installer" }
$release = Invoke-RestMethod -Uri $apiUrl -Headers $headers
$tag = $release.tag_name

$versionFile = Join-Path $InstallDir ".ovms-version"
if (-not $Force -and (Test-Path $versionFile) -and ((Get-Content $versionFile -Raw).Trim() -eq $tag)) {
    Write-Host "OVMS $tag is already installed at $InstallDir." -ForegroundColor Green
    exit 0
}

$asset = $release.assets | Where-Object { $_.name -match 'windows.*\.zip$' } | Select-Object -First 1
if (-not $asset) {
    Write-Error "No Windows .zip asset found in release '$tag'."
}

$tmpZip = Join-Path $env:TEMP $asset.name
$tmpExtract = Join-Path $env:TEMP ("ovms-extract-" + [guid]::NewGuid().ToString("N"))

try {
    Write-Host "==> Downloading $($asset.name) ($tag)..." -ForegroundColor Cyan
    Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $tmpZip

    Write-Host "==> Extracting to $InstallDir..." -ForegroundColor Cyan
    Expand-Archive -Path $tmpZip -DestinationPath $tmpExtract -Force

    if (Test-Path $InstallDir) {
        Remove-Item $InstallDir -Recurse -Force
    }
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null

    # Unwrap top-level folder (e.g. ovms/) if the archive contains a single directory
    $topItems = Get-ChildItem -Path $tmpExtract
    $sourceRoot = if ($topItems.Count -eq 1 -and $topItems[0].PSIsContainer) {
        $topItems[0].FullName
    } else {
        $tmpExtract
    }
    Copy-Item -Path (Join-Path $sourceRoot "*") -Destination $InstallDir -Recurse -Force
    $tag | Set-Content -Path $versionFile -Encoding ASCII
} finally {
    Remove-Item $tmpZip -Force -ErrorAction SilentlyContinue
    Remove-Item $tmpExtract -Recurse -Force -ErrorAction SilentlyContinue
}

$ovmsExe = Get-ChildItem -Path $InstallDir -Filter "ovms.exe" -Recurse | Select-Object -First 1
if ($ovmsExe) {
    $binDir = $ovmsExe.DirectoryName
    $userPath = [Environment]::GetEnvironmentVariable("Path", "User")
    if ($userPath -notlike "*$binDir*") {
        [Environment]::SetEnvironmentVariable("Path", "$userPath;$binDir", "User")
        $env:Path = "$env:Path;$binDir"
        Write-Host "==> Added $binDir to User PATH." -ForegroundColor DarkGray
    }
    Write-Host "Installed OVMS $tag at $($ovmsExe.FullName)" -ForegroundColor Green
} else {
    Write-Host "Extracted OVMS $tag to $InstallDir (ovms.exe not found at expected path; check contents)." -ForegroundColor Yellow
}

$setupVars = Join-Path $InstallDir "setupvars.ps1"
if (Test-Path $setupVars) {
    Write-Host "Run before starting ovms: . `"$setupVars`"" -ForegroundColor DarkGray
}
