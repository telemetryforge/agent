param(
    [string]$MsgId = 'MSG01',
    [string]$Message = 'hello from windows server 2022 via syslog tcp input'
)
$ErrorActionPreference = 'Stop'

$ts = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
$line = "<14>1 $ts win2022-vm tfagent-bats 100 $MsgId - $Message`n"

$client = New-Object System.Net.Sockets.TcpClient('127.0.0.1', 5140)
$stream = $client.GetStream()
$bytes = [System.Text.Encoding]::UTF8.GetBytes($line)
$stream.Write($bytes, 0, $bytes.Length)
$stream.Flush()
Start-Sleep 2
$client.Close()

Write-Host "SENT=$line"
