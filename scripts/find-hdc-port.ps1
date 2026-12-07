# 扫描局域网内某个 IP 上开着的 hdc 端口（无线调试每次重开端口都会变）
# 用法： powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\find-hdc-port.ps1 -Ip 172.28.117.52
param(
  [string]$Ip = '172.28.117.52',
  [int]$From = 30000,
  [int]$To = 50000,
  [int]$TimeoutMs = 250,
  [int]$Batch = 200
)

$hdc = 'D:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe'

function Test-Port {
  param([string]$Host_, [int]$Port, [int]$Timeout)
  $client = New-Object System.Net.Sockets.TcpClient
  try {
    $task = $client.ConnectAsync($Host_, $Port)
    if ($task.Wait($Timeout) -and $client.Connected) {
      return $true
    }
  } catch {
    return $false
  } finally {
    $client.Close()
  }
  return $false
}

Write-Host "scanning $Ip port $From..$To ..."
$open = @()
for ($p = $From; $p -le $To; $p += $Batch) {
  $end = [Math]::Min($p + $Batch - 1, $To)
  $p | Out-Null
  $p..$end | ForEach-Object {
    if (Test-Port -Host_ $Ip -Port $_ -Timeout $TimeoutMs) { $script:open += $_ }
  }
  if ($open.Count -gt 0) { break }
}

if ($open.Count -eq 0) {
  Write-Host "no open port found in range; device may be offline or on another subnet"
  exit 1
}

foreach ($port in $open) {
  $key = "$Ip`:$port"
  $r = & $hdc tconn $key 2>&1
  Write-Host "$key => $r"
  $targets = & $hdc list targets 2>&1
  if ($targets -match [regex]::Escape($key)) {
    Write-Host "device connected: $key"
    exit 0
  }
}

Write-Host "open ports found but none accepted by hdc: $($open -join ',')"
exit 1