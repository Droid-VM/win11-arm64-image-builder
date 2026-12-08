[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force

if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
        ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "Administrator privileges required."
}

$STEALTH_DIR = $PSScriptRoot
$WIN_DIR     = Split-Path $STEALTH_DIR -Parent
$ROOT        = Split-Path $WIN_DIR -Parent

function Assert-Exit([string]$what) {
    if ($LASTEXITCODE -ne 0) { throw "$what failed (exit code $LASTEXITCODE)" }
}

function Invoke-Ext([string]$FilePath, [object[]]$ArgumentList = @(), [string]$What = '') {
    Write-Host ("> $FilePath " + ($ArgumentList -join ' ')) -ForegroundColor DarkCyan
    & $FilePath @ArgumentList
    if ($What) { Assert-Exit $What }
}

function Get-FreeDriveLetter([string[]]$Exclude = @()) {
    $used = New-Object System.Collections.Generic.HashSet[string]
    foreach ($l in (Get-Volume -ErrorAction SilentlyContinue).DriveLetter) { if ($l) { [void]$used.Add("$l".ToUpper()) } }
    foreach ($d in (Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue).Name) { if ($d.Length -eq 1) { [void]$used.Add($d.ToUpper()) } }
    try {
        $md = Get-Item 'HKLM:\SYSTEM\MountedDevices' -ErrorAction SilentlyContinue
        if ($md) { foreach ($p in $md.Property) { if ($p -match '^\\DosDevices\\([A-Z]):$') { [void]$used.Add($Matches[1]) } } }
    } catch {}
    foreach ($e in $Exclude) { [void]$used.Add("$e".ToUpper()) }
    foreach ($c in @('W', 'X', 'Y', 'Z', 'V', 'U', 'T', 'S', 'R', 'Q', 'P', 'N', 'M', 'L', 'K', 'J', 'H', 'G')) {
        if (-not $used.Contains($c)) { return $c }
    }
    throw "No free drive letter available"
}

if (-not ('PeChkBuilder' -as [type])) {
    Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public static class PeChkBuilder { [DllImport("imagehlp.dll", CharSet = CharSet.Unicode)] public static extern uint MapFileAndCheckSum(string Filename, out uint HeaderSum, out uint CheckSum); }'
}

function Verify-AllSysChecksums([string]$Folder) {
    $bad = 0
    Get-ChildItem $Folder -Recurse -Filter '*.sys' | ForEach-Object {
        [uint32]$h = 0; [uint32]$c = 0
        $rc = [PeChkBuilder]::MapFileAndCheckSum($_.FullName, [ref]$h, [ref]$c)
        if ($rc -ne 0 -or $h -ne $c) {
            Write-Host ("  [FAIL] PE CheckSum mismatch on {0}: rc={1} Header=0x{2:X8} Calc=0x{3:X8}" -f $_.Name, $rc, $h, $c) -ForegroundColor Red
            $bad++
        } else {
            Write-Host ("  [OK]   {0,-22} CheckSum=0x{1:X8}" -f $_.Name, $h) -ForegroundColor Green
        }
    }
    if ($bad -gt 0) { throw "Aborting: $bad .sys driver(s) failed PE CheckSum verification!" }
}

# --- Inputs ---
$SRC_ISO     = $env:SRC_ISO
$IMAGE_INDEX = if ($env:IMAGE_INDEX) { [int]$env:IMAGE_INDEX } else { 2 }
$DISK_MB     = if ($env:DISK_SIZE_MB) { [int]$env:DISK_SIZE_MB } else { 488386 }
$OUT_QCOW    = $env:OUT_QCOW
$OUT_VMPKG   = $env:OUT_VMPKG
$VMS_JSON    = $env:VMS_JSON
$PLAT_ZIP    = $env:PLAT_DRIVERS_ZIP
$GPU_ZIP     = $env:GPU_DRIVERS_ZIP
$OPENSSH_MSI = $env:OPENSSH_SRC
$WINFSP_MSI  = $env:WINFSP_MSI
$USERNAME    = if ($env:DVM_USERNAME) { $env:DVM_USERNAME } else { "USER" }
$PASSWORD    = if ($env:DVM_PASSWORD) { $env:DVM_PASSWORD } else { "DroidVM" }
$SSH_PUBKEY  = $env:SSH_PUBKEY

foreach ($req in @($SRC_ISO, $PLAT_ZIP, $GPU_ZIP)) {
    if (-not $req -or -not (Test-Path -LiteralPath $req)) { throw "Required input missing: $req" }
}
if (-not (Get-Command qemu-img -ErrorAction SilentlyContinue)) {
    throw "qemu-img.exe not found on PATH"
}

$LETTER_ESP = Get-FreeDriveLetter
$LETTER_WIN = Get-FreeDriveLetter @($LETTER_ESP)
Write-Host "[disk] drive letters: ESP=$LETTER_ESP Windows=$LETTER_WIN" -ForegroundColor Cyan

$WORK = Join-Path $env:TEMP ("win11-stealth-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -ItemType Directory -Force $WORK | Out-Null
$VHDX       = Join-Path $WORK "w11-stealth.vhdx"
$platStage  = Join-Path $WORK "plat"
$gpuStage   = Join-Path $WORK "gpu"
$winreMount = Join-Path $WORK "winre_mnt"
$isoMounted = $false
$vhdAttached = $false
$winreMounted = $false

function Cleanup {
    if ($script:winreMounted) {
        try { & dism /Unmount-Wim /MountDir:$winreMount /Discard | Out-Null } catch {}
        $script:winreMounted = $false
    }
    if ($script:vhdAttached) {
        foreach ($L in @($script:LETTER_ESP, $script:LETTER_WIN)) {
            if ($L) { & cmd /c "mountvol ${L}: /D >nul 2>&1" }
        }
        $df = Join-Path $WORK "detach.txt"
        "select vdisk file=`"$VHDX`"`r`ndetach vdisk`r`nexit" | Out-File -Encoding ascii $df
        & diskpart /s $df | Out-Null
        $script:vhdAttached = $false
    }
    if ($script:isoMounted) {
        try { Dismount-DiskImage -ImagePath $SRC_ISO | Out-Null } catch {}
        $script:isoMounted = $false
    }
}

try {
    # === 1) Extract and verify stealth driver packages ===
    Write-Host "[1/9] Extracting and verifying stealth driver packages..." -ForegroundColor Cyan
    Expand-Archive $PLAT_ZIP -DestinationPath $platStage -Force
    Expand-Archive $GPU_ZIP  -DestinationPath $gpuStage  -Force
    Verify-AllSysChecksums $platStage
    Verify-AllSysChecksums $gpuStage

    # === 2) Mount Windows 11 ARM64 ISO ===
    Write-Host "[2/9] Mounting ISO: $SRC_ISO" -ForegroundColor Cyan
    $mr = Mount-DiskImage -ImagePath $SRC_ISO -PassThru
    $isoMounted = $true
    $isoLetter = ($mr | Get-Volume).DriveLetter
    $wim = "${isoLetter}:\sources\install.wim"
    if (-not (Test-Path $wim)) { throw "install.wim not found at $wim" }

    # === 3) Create GPT VHDX (260MB ESP + 16MB MSR + NTFS Windows) ===
    Write-Host "[3/9] Creating GPT VHDX ($DISK_MB MB)..." -ForegroundColor Cyan
    $dpFile = Join-Path $WORK "part.txt"
    @"
create vdisk file="$VHDX" maximum=$DISK_MB type=expandable
select vdisk file="$VHDX"
attach vdisk
convert gpt
create partition efi size=260
format fs=fat32 quick label=System
assign letter=$LETTER_ESP
create partition msr size=16
create partition primary
format fs=ntfs quick label=Windows
assign letter=$LETTER_WIN
exit
"@ | Out-File -Encoding ascii $dpFile
    & diskpart /s $dpFile | Out-Null
    $vhdAttached = $true
    $W = "${LETTER_WIN}:"
    $S = "${LETTER_ESP}:"
    if (-not (Test-Path "$S\") -or -not (Test-Path "$W\")) {
        throw "diskpart failed to mount $S\ or $W\"
    }

    # === 4) DISM Apply-Image ===
    Write-Host "[4/9] Applying Windows 11 ARM64 image (index $IMAGE_INDEX) -> $W\ ..." -ForegroundColor Cyan
    Invoke-Ext "dism" @("/Apply-Image", "/ImageFile:$wim", "/Index:$IMAGE_INDEX", "/ApplyDir:$W\") "dism /Apply-Image"

    # === 5) Offline driver injection (11 Qualcomm platform + Adreno GPU + Venus VPU) ===
    Write-Host "[5/9] Injecting all 13 stealth Qualcomm drivers offline..." -ForegroundColor Cyan
    $platOrder = @(
        'qcsmmu8650', 'qcpep8650', 'qcufs8650', 'qcscsi8650', 'qchid8650', 'qcaud8650',
        'qcfs8650', 'qcscm8650', 'qctherm8650', 'qcplat8650', 'qcwlan8650'
    )
    foreach ($d in $platOrder) {
        $sub = Join-Path $platStage "drivers\$d"
        if (-not (Test-Path $sub)) { throw "Missing platform driver folder: $sub" }
        Write-Host "  [dism] inject $d" -ForegroundColor Gray
        Invoke-Ext "dism" @("/Image:$W\", "/Add-Driver", "/Driver:$sub", "/Recurse", "/ForceUnsigned") "dism /Add-Driver $d"
    }
    foreach ($g in @('media', 'driver')) {
        $sub = Join-Path $gpuStage $g
        if (-not (Test-Path $sub)) { throw "Missing GPU/media driver folder: $sub" }
        Write-Host "  [dism] inject GPU/$g" -ForegroundColor Gray
        Invoke-Ext "dism" @("/Image:$W\", "/Add-Driver", "/Driver:$sub", "/Recurse", "/ForceUnsigned") "dism /Add-Driver $g"
    }

    # Install Vulkan loader DLLs directly into System32 & SysWOW64
    Write-Host "  [vulkan] Installing Qualcomm Vulkan loader DLLs offline..." -ForegroundColor Gray
    $gpuDrv = Join-Path $gpuStage 'driver'
    Copy-Item (Join-Path $gpuDrv 'qcvulkan_loader_arm64.dll')   "$W\Windows\System32\qcvulkan_loader_arm64.dll"   -Force
    Copy-Item (Join-Path $gpuDrv 'qcvulkan_loader_arm64ec.dll') "$W\Windows\System32\qcvulkan_loader_arm64ec.dll" -Force
    Copy-Item (Join-Path $gpuDrv 'qcvulkan_loader.dll')         "$W\Windows\System32\vulkan-1.dll"                -Force
    Copy-Item (Join-Path $gpuDrv 'qcvulkan_loader_x86.dll')     "$W\Windows\SysWOW64\vulkan-1.dll"                -Force

    # Inject Boot-Start storage + SMMU drivers into Winre.wim so WinRE also sees the disk!
    $winreWim = "$W\Windows\System32\Recovery\Winre.wim"
    if (Test-Path -LiteralPath $winreWim -PathType Leaf) {
        Write-Host "  [winre] Injecting qcsmmu8650 + qcufs8650 into Winre.wim..." -ForegroundColor Cyan
        New-Item -ItemType Directory -Force $winreMount | Out-Null
        try {
            & cmd /c "attrib -h -s -r `"$winreWim`" >nul 2>&1"
            Invoke-Ext "dism" @("/Mount-Wim", "/WimFile:$winreWim", "/Index:1", "/MountDir:$winreMount") "Mount Winre.wim"
            $winreMounted = $true
            Invoke-Ext "dism" @("/Image:$winreMount", "/Add-Driver", "/Driver:$(Join-Path $platStage 'drivers\qcsmmu8650')", "/Recurse", "/ForceUnsigned") "WinRE Add-Driver qcsmmu8650"
            Invoke-Ext "dism" @("/Image:$winreMount", "/Add-Driver", "/Driver:$(Join-Path $platStage 'drivers\qcufs8650')", "/Recurse", "/ForceUnsigned") "WinRE Add-Driver qcufs8650"
            Invoke-Ext "dism" @("/Unmount-Wim", "/MountDir:$winreMount", "/Commit") "Commit Winre.wim"
            $winreMounted = $false
            & cmd /c "attrib +h +s `"$winreWim`" >nul 2>&1"
        } catch {
            Write-Host "  [warn] WinRE injection skipped: $($_.Exception.Message)" -ForegroundColor Yellow
            if ($winreMounted) { & dism /Unmount-Wim /MountDir:$winreMount /Discard | Out-Null; $winreMounted = $false }
        }
    }

    # === 6) Offline Debloat, ResetBase & Stealth Registry Hardening ===
    Write-Host "[6/9] Debloating Appx and hardening offline SYSTEM & SOFTWARE hives..." -ForegroundColor Cyan
    $keep = 'VCLibs|NET\.Native|UI\.Xaml|Store|SecHealth|Photos|Notepad|Terminal|WindowsTerminal'
    try {
        Get-AppxProvisionedPackage -Path "$W\" | Where-Object { $_.DisplayName -notmatch $keep } | ForEach-Object {
            try { Remove-AppxProvisionedPackage -Path "$W\" -PackageName $_.PackageName | Out-Null } catch {}
        }
    } catch { Write-Host "  [warn] Appx debloat skipped: $($_.Exception.Message)" -ForegroundColor Yellow }

    try {
        Invoke-Ext "dism" @("/Image:$W\", "/Cleanup-Image", "/StartComponentCleanup", "/ResetBase") "dism ResetBase"
    } catch { Write-Host "  [warn] ResetBase skipped: $($_.Exception.Message)" -ForegroundColor Yellow }

    # Offline SYSTEM hive edits
    $sysHive = "$W\Windows\System32\config\SYSTEM"
    $sysLoaded = $false
    try {
        Invoke-Ext "reg" @("load", "HKLM\STLSYS", $sysHive) "reg load SYSTEM"
        $sysLoaded = $true
        foreach ($cs in @("ControlSet001", "ControlSet002")) {
            if (-not (Test-Path "Registry::HKEY_LOCAL_MACHINE\STLSYS\$cs")) { continue }
            # Keep RTC in UTC so UTC+N boot clock skew never rejects driver cert NotBefore
            & reg add "HKLM\STLSYS\$cs\Control\TimeZoneInformation" /v RealTimeIsUniversal /t REG_DWORD /d 1 /f | Out-Null
            # Disable CI driver blocklist & WHQL enforcement
            & reg add "HKLM\STLSYS\$cs\Control\CI\Config" /v VulnerableDriverBlocklistEnable /t REG_DWORD /d 0 /f | Out-Null
            & reg add "HKLM\STLSYS\$cs\Control\CI\Policy" /v WhqlSettings /t REG_DWORD /d 0 /f | Out-Null
            # Disable hibernate + enable RDP
            & reg add "HKLM\STLSYS\$cs\Control\Power" /v HibernateEnabled /t REG_DWORD /d 0 /f | Out-Null
            & reg add "HKLM\STLSYS\$cs\Control\Power" /v HibernateEnabledDefault /t REG_DWORD /d 0 /f | Out-Null
            & reg add "HKLM\STLSYS\$cs\Control\Terminal Server" /v fDenyTSConnections /t REG_DWORD /d 0 /f | Out-Null
            # GPU TDR tuning
            & reg add "HKLM\STLSYS\$cs\Control\GraphicsDrivers" /v TdrDelay /t REG_DWORD /d 10 /f | Out-Null
            & reg add "HKLM\STLSYS\$cs\Control\GraphicsDrivers" /v TdrDdiDelay /t REG_DWORD /d 20 /f | Out-Null
            # Disable ALL Hyper-V guest services & drivers (Start=4)
            $hvSvcs = @(
                'HvHost', 'vmicguestinterface', 'vmicheartbeat', 'vmickvpexchange',
                'vmicshutdown', 'vmictimesync', 'vmicvmsession', 'vmicvss', 'vmicrdv',
                'vmbus', 'VMBusHID', 'vmgid', 'hvcrash', 'hvservice', 'hyperkbd', 'HyperVideo', 'vid'
            )
            foreach ($hs in $hvSvcs) {
                if (Test-Path "Registry::HKEY_LOCAL_MACHINE\STLSYS\$cs\Services\$hs") {
                    & reg add "HKLM\STLSYS\$cs\Services\$hs" /v Start /t REG_DWORD /d 4 /f | Out-Null
                }
            }
        }
    } finally {
        if ($sysLoaded) { [gc]::Collect(); [gc]::WaitForPendingFinalizers(); & cmd /c "reg unload HKLM\STLSYS >nul 2>&1" }
    }

    # Offline SOFTWARE hive edits
    $softHive = "$W\Windows\System32\config\SOFTWARE"
    $softLoaded = $false
    try {
        Invoke-Ext "reg" @("load", "HKLM\STLSOFT", $softHive) "reg load SOFTWARE"
        $softLoaded = $true
        & reg add "HKLM\STLSOFT\Microsoft\Windows\CurrentVersion\ReserveManager" /v ShippedWithReserves /t REG_DWORD /d 0 /f | Out-Null
        # Disable user-mode / PnP driver signature warnings
        & reg add "HKLM\STLSOFT\Microsoft\Driver Signing" /v Policy /t REG_BINARY /d 00 /f | Out-Null
        & reg add "HKLM\STLSOFT\Policies\Microsoft\Windows NT\Driver Signing" /v BehaviorOnFailedVerify /t REG_DWORD /d 0 /f | Out-Null
        $oemKey = "HKLM\STLSOFT\Microsoft\Windows\CurrentVersion\OEMInformation"
        & reg add $oemKey /v Manufacturer /t REG_SZ /d "LENOVO" /f | Out-Null
        & reg add $oemKey /v Model        /t REG_SZ /d "IdeaPad Slim 5x 14Q8X9" /f | Out-Null
        & reg add $oemKey /v SupportURL   /t REG_SZ /d "https://pcsupport.lenovo.com" /f | Out-Null
    } finally {
        if ($softLoaded) { [gc]::Collect(); [gc]::WaitForPendingFinalizers(); & cmd /c "reg unload HKLM\STLSOFT >nul 2>&1" }
    }

    # === 7) UEFI Boot files + BCD (signature checks disabled across all BCD objects) ===
    Write-Host "[7/9] Writing UEFI boot files and BCD (disabling driver signature checks)..." -ForegroundColor Cyan
    Invoke-Ext "bcdboot" @("$W\Windows", "/s", $S, "/f", "UEFI") "bcdboot"
    $BCD = "$S\EFI\Microsoft\Boot\BCD"
    foreach ($obj in @("{default}", "{bootmgr}", "{globalsettings}", "{bootloadersettings}")) {
        & bcdedit /store $BCD /set $obj testsigning on | Out-Null
        & bcdedit /store $BCD /set $obj nointegritychecks on | Out-Null
    }
    Invoke-Ext "bcdedit" @("/store", $BCD, "/set", "{default}", "testsigning", "on") "bcdedit testsigning"
    Invoke-Ext "bcdedit" @("/store", $BCD, "/set", "{default}", "nointegritychecks", "on") "bcdedit nointegritychecks"
    Invoke-Ext "bcdedit" @("/store", $BCD, "/set", "{default}", "loadoptions", "DISABLE_INTEGRITY_CHECKS") "bcdedit loadoptions"
    if ($env:ENABLE_EMS -eq '1') {
        Invoke-Ext "bcdedit" @("/store", $BCD, "/emssettings", "BIOS") "bcdedit emssettings"
        Invoke-Ext "bcdedit" @("/store", $BCD, "/ems", "{default}", "on") "bcdedit ems"
        Invoke-Ext "bcdedit" @("/store", $BCD, "/bootems", "{bootmgr}", "on") "bcdedit bootems"
    }

    # === 8) Unattend + Stealth First-Boot Provisioning (self-deleting C:\ProgramData\Lenovo\Provision) ===
    Write-Host "[8/9] Staging unattend.xml and stealth provisioning payload..." -ForegroundColor Cyan
    New-Item -ItemType Directory -Force "$W\Windows\Panther" | Out-Null
    $esc = { param($s) $s.Replace('&','&amp;').Replace('<','&lt;').Replace('>','&gt;').Replace('"','&quot;') }
    $unattendXml = (Get-Content (Join-Path $STEALTH_DIR "unattend-stealth.xml") -Raw).Replace('@@USERNAME@@', (& $esc $USERNAME)).Replace('@@PASSWORD@@', (& $esc $PASSWORD))
    [IO.File]::WriteAllText("$W\Windows\Panther\unattend.xml", $unattendXml, (New-Object Text.UTF8Encoding($false)))

    $prov = "$W\ProgramData\Lenovo\Provision"
    $certs = "$prov\certs"
    New-Item -ItemType Directory -Force $certs | Out-Null
    Copy-Item (Join-Path $platStage 'Qualcomm_ARM64.cer')  "$certs\Qualcomm_ARM64.cer"  -Force
    Copy-Item (Join-Path $gpuStage  'Qualcomm-Adreno.cer') "$certs\Qualcomm-Adreno.cer" -Force
    Copy-Item (Join-Path $STEALTH_DIR 'setup-ssh-stealth.ps1')  "$prov\setup-ssh-stealth.ps1"  -Force
    Copy-Item (Join-Path $STEALTH_DIR 'setup-qcfs-stealth.ps1') "$prov\setup-qcfs-stealth.ps1" -Force
    Copy-Item (Join-Path $STEALTH_DIR 'debloat-stealth.ps1')    "$prov\debloat-stealth.ps1"    -Force
    Copy-Item (Join-Path $platStage 'pvmpower-devnode.ps1')     "$prov\pvmpower-devnode.ps1"   -Force
    Copy-Item (Join-Path $platStage 'drivers\qcfs8650\qcfssvc.exe') "$prov\qcfssvc.exe"        -Force
    if ($OPENSSH_MSI -and (Test-Path -LiteralPath $OPENSSH_MSI)) {
        Copy-Item $OPENSSH_MSI (Join-Path $prov (Split-Path $OPENSSH_MSI -Leaf)) -Force
    }
    if ($WINFSP_MSI -and (Test-Path -LiteralPath $WINFSP_MSI)) {
        Copy-Item $WINFSP_MSI (Join-Path $prov (Split-Path $WINFSP_MSI -Leaf)) -Force
    }
    if ($SSH_PUBKEY) {
        [IO.File]::WriteAllText("$prov\authorized_keys", ($SSH_PUBKEY -replace "`r`n","`n").TrimEnd("`n") + "`n", (New-Object Text.UTF8Encoding($false)))
    }

    try { Optimize-Volume -DriveLetter $LETTER_WIN -ReTrim -ErrorAction Stop } catch {}

    # === 9) Detach VHDX -> Convert to QCOW2 ===
    Write-Host "[9/9] Converting VHDX -> $OUT_QCOW ..." -ForegroundColor Cyan
    Cleanup
    if (Test-Path -LiteralPath $OUT_QCOW) { Remove-Item -LiteralPath $OUT_QCOW -Force }
    Invoke-Ext "qemu-img" @("convert", "-p", "-O", "qcow2", $VHDX, $OUT_QCOW) "qemu-img convert"
    $szGb = "{0:N2} GB" -f ((Get-Item $OUT_QCOW).Length / 1GB)
    Write-Host "SUCCESS: Built fresh stealth Windows 11 ARM64 image -> $OUT_QCOW ($szGb)" -ForegroundColor Green

    if ($OUT_VMPKG) {
        & (Join-Path $ROOT "pack-vmpkg.ps1") -Qcow2 $OUT_QCOW -Config $VMS_JSON -Out $OUT_VMPKG -Compression "auto" -Threads 0
        Write-Host "SUCCESS: Packed vmpkg -> $OUT_VMPKG" -ForegroundColor Green
    }
}
finally {
    Cleanup
    Remove-Item -Recurse -Force $WORK -ErrorAction SilentlyContinue
}
