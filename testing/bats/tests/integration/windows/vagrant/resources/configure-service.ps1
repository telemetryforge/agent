$ErrorActionPreference = 'Stop'

# Point the installed service at the syslog test configuration.
# sc.exe quoting does not survive WinRM, so set the registry ImagePath directly.
$bin = '"C:\Program Files\telemetryforge-agent\bin\fluent-bit.exe" -c "C:\tfagent\agent-syslog.yaml" --workdir "C:\tfagent"'
Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Services\fluent-bit' -Name ImagePath -Value $bin
Restart-Service fluent-bit

$deadline = (Get-Date).AddSeconds(30)
$listening = $false
while ((Get-Date) -lt $deadline) {
    if (Get-NetTCPConnection -State Listen -LocalPort 5140 -ErrorAction SilentlyContinue) {
        $listening = $true
        break
    }
    Start-Sleep 2
}

Write-Host "SERVICE_STATUS=$((Get-Service fluent-bit).Status)"
if ($listening) {
    Write-Host 'LISTENING_5140'
} else {
    Write-Host 'NOT_LISTENING_5140'
    exit 1
}
