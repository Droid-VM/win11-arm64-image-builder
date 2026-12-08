$ErrorActionPreference = 'Continue'
$prov = 'C:\ProgramData\Lenovo\Provision'
$log  = 'C:\Windows\Temp\oem-qcfs.log'
function Log([string]$m) { "{0}  {1}" -f (Get-Date -Format o), $m | Out-File -Append -Encoding utf8 $log }

Log "setup-qcfs-stealth start"

# 1. Install WinFsp silently (needed for Z:\ ShareVM bridge)
$winfsp = Get-ChildItem $prov -Filter 'winfsp*.msi' -ErrorAction SilentlyContinue | Select-Object -First 1
if ($winfsp) {
    Log "Installing $($winfsp.Name)..."
    $p = Start-Process msiexec.exe -ArgumentList @('/i', "`"$($winfsp.FullName)`"", '/qn', '/norestart') -Wait -PassThru
    Log "WinFsp msiexec exit=$($p.ExitCode)"
} else {
    Log "No WinFsp MSI found in $prov"
}

# 2. Install qcfssvc.exe and register QcFsBridge service
$svcSrc = Join-Path $prov 'qcfssvc.exe'
if (Test-Path $svcSrc) {
    $dstDir = 'C:\Program Files\Qualcomm\SystemInterface'
    New-Item -ItemType Directory -Path $dstDir -Force | Out-Null
    $dstExe = Join-Path $dstDir 'qcfssvc.exe'
    Copy-Item $svcSrc $dstExe -Force
    sc.exe delete QcFsBridge 2>$null | Out-Null
    & sc.exe create QcFsBridge 'binPath=' "`"$dstExe`"" 'start=' 'auto' 'depend=' 'WinFsp.Launcher/qcfsdrv' 'DisplayName=' 'Qualcomm System Storage Interface Service' | Out-Null
    Start-Service 'WinFsp.Launcher' -ErrorAction SilentlyContinue
    Start-Service 'QcFsBridge' -ErrorAction SilentlyContinue
    Log "QcFsBridge registered & started"
} else {
    Log "No qcfssvc.exe found in $prov"
}
Log "setup-qcfs-stealth done"
