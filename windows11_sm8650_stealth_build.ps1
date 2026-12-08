# =====================================================================
# windows11_sm8650_stealth_build.ps1 — Build a 100% FRESH Stealth
# Windows 11 26H2 IoT Enterprise ARM64 qcow2 for SM8650 (Lenovo ThinkPad
# T14s Gen 6 identity, all 13 Qualcomm stealth drivers pre-injected,
# WinRE storage driver injected, Hyper-V disabled, WinFsp + QcFsBridge
# + OpenSSH auto-provisioned, zero DroidVM/VirtIO/RedHat residue).
#
# Usage (auto-elevates UAC):
#   powershell -ExecutionPolicy Bypass -File windows11_sm8650_stealth_build.ps1
# =====================================================================
param(
    [string]$IsoPath = $(if ($env:SRC_ISO) { $env:SRC_ISO } else { "$env:USERPROFILE\Downloads\win11-arm64.iso" }),
    [string]$ArtifactsDir = $(if ($env:ARTIFACTS_DIR) { $env:ARTIFACTS_DIR } else { Join-Path $PSScriptRoot "inputs" }),
    [string]$Username = $(if ($env:DVM_USERNAME) { $env:DVM_USERNAME } else { "USER" }),
    [string]$Password = $(if ($env:DVM_PASSWORD) { $env:DVM_PASSWORD } else { "DroidVM" }),
    [switch]$PackVmpkg
)

$ErrorActionPreference = 'Stop'
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
        ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $cwd  = (Get-Location).ProviderPath.Replace("'", "''")
    $me   = $PSCommandPath.Replace("'", "''")
    $iso  = $IsoPath.Replace("'", "''")
    $art  = $ArtifactsDir.Replace("'", "''")
    $usr  = $Username.Replace("'", "''")
    $pwd  = $Password.Replace("'", "''")
    $pack = if ($PackVmpkg) { ' -PackVmpkg' } else { '' }
    Start-Process powershell "-NoExit -ExecutionPolicy Bypass -Command `"Set-Location -LiteralPath '$cwd'; & '$me' -IsoPath '$iso' -ArtifactsDir '$art' -Username '$usr' -Password '$pwd'$pack`"" -Verb RunAs
    exit
}

$env:SRC_ISO          = $IsoPath
$env:IMAGE_INDEX      = if ($env:IMAGE_INDEX) { $env:IMAGE_INDEX } else { "2" }      # Windows 11 IoT Enterprise ARM64
$env:DISK_SIZE_MB     = if ($env:DISK_SIZE_MB) { $env:DISK_SIZE_MB } else { "488386" } # 512 GB retail NVMe (477 GiB thin-provisioned qcow2)
$env:OUT_QCOW         = if ($env:OUT_QCOW) { $env:OUT_QCOW } else { "$PSScriptRoot\win11-sm8650-stealth.qcow2" }
$env:OUT_VMPKG        = if ($PackVmpkg) { "$PSScriptRoot\win11-sm8650-stealth.vmpkg" } else { "" }
$env:VMS_JSON         = if ($env:VMS_JSON) { $env:VMS_JSON } else { "$PSScriptRoot\vms-sm8650-stealth.json" }
$env:PLAT_DRIVERS_ZIP = if ($env:PLAT_DRIVERS_ZIP) { $env:PLAT_DRIVERS_ZIP } else { "$ArtifactsDir\Qualcomm-ARM64-Platform-Drivers.zip" }
$env:GPU_DRIVERS_ZIP  = if ($env:GPU_DRIVERS_ZIP)  { $env:GPU_DRIVERS_ZIP }  else { "$ArtifactsDir\DroidVM-GPU-driver.zip" }
$env:OPENSSH_SRC      = if ($env:OPENSSH_SRC)      { $env:OPENSSH_SRC }      else { "$PSScriptRoot\windows\files\OpenSSH-ARM64-v10.0.0.0.msi" }
$env:WINFSP_MSI       = if ($env:WINFSP_MSI)       { $env:WINFSP_MSI }       else { "$ArtifactsDir\winfsp-2.2.26323.msi" }
$env:DVM_USERNAME     = $Username
$env:DVM_PASSWORD     = $Password
$env:SSH_PUBKEY       = if ($env:SSH_PUBKEY) { $env:SSH_PUBKEY } else { "" }
$qemuDir = Join-Path $env:ProgramFiles "qemu"
if (Test-Path $qemuDir) { $env:PATH = "$qemuDir;" + $env:PATH }

Write-Host "==== SM8650 Windows 11 26H2 ARM64 STEALTH Fresh Image Builder ====" -ForegroundColor Cyan
Write-Host "ISO      : $env:SRC_ISO" -ForegroundColor Cyan
Write-Host "Platform : $env:PLAT_DRIVERS_ZIP" -ForegroundColor Cyan
Write-Host "GPU/VPU  : $env:GPU_DRIVERS_ZIP" -ForegroundColor Cyan
Write-Host "Output   : $env:OUT_QCOW" -ForegroundColor Cyan

& "$PSScriptRoot\windows\stealth\build-stealth.ps1"
