$ErrorActionPreference = 'Stop'
$prov = 'C:\ProgramData\Lenovo\Provision'

$msi = Get-ChildItem $prov -Filter 'OpenSSH*.msi' -ErrorAction SilentlyContinue | Select-Object -First 1
$sshInstalled = $false

if ($msi) {
    $p = Start-Process msiexec.exe -ArgumentList @('/i', "`"$($msi.FullName)`"", '/qn', '/norestart') -Wait -PassThru
    if ($p.ExitCode -ne 0) { throw "OpenSSH msiexec failed (exit $($p.ExitCode))" }
    $sshInstalled = $true
}

if ($sshInstalled) {
    Set-Service sshd      -StartupType Automatic
    Set-Service ssh-agent -StartupType Automatic -ErrorAction SilentlyContinue

    if (-not (Test-Path 'HKLM:\SOFTWARE\OpenSSH')) { New-Item -Path 'HKLM:\SOFTWARE\OpenSSH' -Force | Out-Null }
    New-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell -PropertyType String -Force `
        -Value "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" | Out-Null

    if (Test-Path "$prov\authorized_keys") {
        $ak = 'C:\ProgramData\ssh\administrators_authorized_keys'
        New-Item -ItemType Directory -Force (Split-Path $ak) | Out-Null
        Copy-Item "$prov\authorized_keys" $ak -Force
        icacls $ak /inheritance:r /grant 'Administrators:F' 'SYSTEM:F' | Out-Null
    }

    if (-not (Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -DisplayName 'OpenSSH Server (sshd)' `
            -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 | Out-Null
    }
    Start-Service sshd -ErrorAction SilentlyContinue
}

Enable-NetFirewallRule -DisplayGroup 'Remote Desktop' -ErrorAction SilentlyContinue
