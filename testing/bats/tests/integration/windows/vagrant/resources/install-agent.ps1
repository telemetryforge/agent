$ErrorActionPreference = 'Stop'

$msi = 'C:\tfagent\agent.msi'
$proc = Start-Process msiexec.exe -ArgumentList "/i `"$msi`" /qn /l*v C:\tfagent\install.log" -Wait -PassThru
Write-Host "MSIEXEC_EXIT_CODE=$($proc.ExitCode)"
if ($proc.ExitCode -ne 0) {
    Get-Content C:\tfagent\install.log -Tail 50
    exit 1
}

$svc = Get-Service fluent-bit -ErrorAction SilentlyContinue
if ($null -eq $svc) {
    Write-Host 'SERVICE_MISSING'
    exit 1
}
Write-Host "SERVICE_STATUS=$($svc.Status)"

if (-not (Test-Path 'C:\Program Files\telemetryforge-agent\bin\fluent-bit.exe')) {
    Write-Host 'BINARY_MISSING'
    exit 1
}

Write-Host 'INSTALL_OK'
