<#
.SYNOPSIS
  把這台 Windows 變成 Network Switcher 的跳板。 / Turn this Windows PC into a Network Switcher relay.

.DESCRIPTION
  用系統管理員身分開 PowerShell 執行。會用 WSL 跑一個很小、只能用金鑰登入的 SSH 主機,
  看不到 Windows 的檔案;開機自動啟動。
  Run from an elevated PowerShell. Runs a tiny, key-only SSH server inside WSL that cannot see
  your Windows files, and starts it at boot.

.PARAMETER PublicKey
  你 Mac 上的 SSH 公鑰(~/.ssh/id_ed25519.pub 的內容)。 / Your Mac's SSH public key.
.PARAMETER Port
  對外的埠,預設 2222。 / Port to listen on. Default 2222.
.PARAMETER Remove
  全部移除。 / Remove everything this script added.
#>
[CmdletBinding()]
param(
  [string]$PublicKey,
  [ValidateRange(1, 65535)][int]$Port = 2222,
  [string]$RootFs,
  [switch]$Remove
)
$ErrorActionPreference = 'Stop'
# wsl.exe 預設輸出 UTF-16,不設的話每個字中間都夾著空字元,比對字串一定失敗。
$env:WSL_UTF8 = '1'
[Console]::OutputEncoding = [Text.Encoding]::UTF8

$Name  = 'NetworkSwitcherRelay'
$Dir   = Join-Path $env:ProgramData $Name
$Repo  = 'HACO8888/Network-Switcher'
# WSL 裡面聽的埠要跟對外的不同:WSL 會在 127.0.0.1 上開同號的埠,跟下面的轉送搶。
$Inner = if ($Port -eq 22022) { 22023 } else { 22022 }

function Info($m) { Write-Host '[i] ' -ForegroundColor Cyan -NoNewline; Write-Host $m }
function Ok($m)   { Write-Host '[+] ' -ForegroundColor Green -NoNewline; Write-Host $m }
function Stop-With($m) { Write-Host '[x] ' -ForegroundColor Red -NoNewline; Write-Host $m; exit 1 }

# 原生指令失敗不會丟例外,要自己看 exit code。
function Invoke-Wsl { & wsl.exe @args; if ($LASTEXITCODE -ne 0) { throw "wsl $($args -join ' ') -> $LASTEXITCODE" } }
function Test-Distro { @(& wsl.exe --list --quiet 2>$null | ForEach-Object { $_.Trim() }) -contains $Name }

function Remove-Relay {
  Unregister-ScheduledTask -TaskName $Name -Confirm:$false -ErrorAction SilentlyContinue
  Get-NetFirewallRule -Name $Name -ErrorAction SilentlyContinue | Remove-NetFirewallRule
  # 埠可能跟這次的參數不同,所以照「轉送到我們內部埠」去找。
  foreach ($line in (& netsh interface portproxy show v4tov4)) {
    if ($line -match '^\s*(\S+)\s+(\d+)\s+127\.0\.0\.1\s+(22022|22023)\s*$') {
      & netsh interface portproxy delete v4tov4 listenaddress=$($Matches[1]) listenport=$($Matches[2]) | Out-Null
    }
  }
  if (Test-Distro) { & wsl.exe --terminate $Name | Out-Null; & wsl.exe --unregister $Name | Out-Null }
  if (Test-Path $Dir) { Remove-Item $Dir -Recurse -Force }
}

$me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  Stop-With '請用「以系統管理員身分執行」開啟 PowerShell。 / Run PowerShell as Administrator.'
}
if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
  Stop-With '需要 Windows 10 2004 以上或 Windows 11。 / Requires Windows 10 2004+ or Windows 11.'
}
if ($Remove) { Remove-Relay; Ok '已移除。 / Removed.'; exit 0 }

if (-not $PublicKey) { $PublicKey = Read-Host '貼上 Mac 的 SSH 公鑰 / Paste your Mac''s SSH public key' }
$PublicKey = $PublicKey.Trim()
if ($PublicKey -notmatch '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)) AAAA[A-Za-z0-9+/=]{50,}( [^\r\n]*)?$') {
  Stop-With '這不是有效的 SSH 公鑰。 / That is not a valid SSH public key.'
}

& wsl.exe --status *> $null
if ($LASTEXITCODE -ne 0) {
  Info '安裝 WSL… / Installing WSL…'
  & wsl.exe --install --no-distribution
  Info '請重新開機,再執行一次同樣的指令。 / Restart Windows, then run the same command again.'
  exit 0
}

try {
  Info '清掉上次的安裝(如果有) / Cleaning up any previous install'
  # 主機金鑰要留著:換掉的話 Mac 會當成主機被冒充而拒絕連線。
  $hostKey = $null
  if (Test-Distro) { $hostKey = (& wsl.exe -d $Name -u root -- sh -c 'base64 -w0 /data/ssh_host_ed25519_key 2>/dev/null') -join '' }
  Remove-Relay
  New-Item -ItemType Directory -Force $Dir | Out-Null

  if (-not $RootFs) {
    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'amd64' }
    $url = "https://github.com/$Repo/releases/latest/download/relay-rootfs-$arch.tar.gz"
    $RootFs = Join-Path $Dir 'rootfs.tar.gz'
    Info "下載 / Downloading $url"
    $ProgressPreference = 'SilentlyContinue'   # 不關的話 PowerShell 5 的下載會慢上十倍
    Invoke-WebRequest -UseBasicParsing $url -OutFile $RootFs
    # 要存成檔案再讀:PowerShell 5 對這種下載回傳的 .Content 是位元組陣列,不是文字。
    Invoke-WebRequest -UseBasicParsing "$url.sha256" -OutFile "$RootFs.sha256"
    $want = ((Get-Content "$RootFs.sha256" -Raw) -split '\s+')[0]
    if ((Get-FileHash $RootFs -Algorithm SHA256).Hash -ne $want) { throw '下載的檔案不完整 / Checksum mismatch' }
  }
  Invoke-Wsl --import $Name (Join-Path $Dir 'disk') $RootFs

  # 用 base64 帶進去:直接放指令列或管線會被加上 BOM、CRLF 或吃掉引號。
  $b64 = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("$PublicKey`n"))
  Invoke-Wsl -d $Name -u root -- sh -c "mkdir -p /data && echo $b64 | base64 -d > /data/authorized_keys && echo $Inner > /data/port"
  if ($hostKey) { Invoke-Wsl -d $Name -u root -- sh -c "echo $hostKey | base64 -d > /data/ssh_host_ed25519_key" }
  Invoke-Wsl --terminate $Name | Out-Null    # 讓 wsl.conf 生效

  # 開機就跑,不必有人登入(S4U);登入時再試一次當保險。WSL 的發行版屬於個別使用者,所以不能用 SYSTEM。
  $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
  $action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\wsl.exe" -Argument "-d $Name -u root --exec /entrypoint.sh"
  $triggers = @((New-ScheduledTaskTrigger -AtStartup), (New-ScheduledTaskTrigger -AtLogOn -User $user))
  $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -MultipleInstances IgnoreNew -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit ([TimeSpan]::Zero)
  $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType S4U -RunLevel Highest
  Register-ScheduledTask -TaskName $Name -Action $action -Trigger $triggers -Settings $settings -Principal $principal -Force | Out-Null

  & netsh interface portproxy add v4tov4 listenaddress=0.0.0.0 listenport=$Port connectaddress=127.0.0.1 connectport=$Inner | Out-Null
  New-NetFirewallRule -Name $Name -DisplayName 'Network Switcher Relay' -Direction Inbound -Action Allow -Protocol TCP -LocalPort $Port | Out-Null
  Start-ScheduledTask -TaskName $Name

  # 「工作啟動了」不等於「連得進來」:真的讀到 SSH 的招呼語才算。
  $ready = $false
  foreach ($i in 1..40) {
    Start-Sleep -Milliseconds 750
    try {
      $c = New-Object Net.Sockets.TcpClient; $c.ReceiveTimeout = 2000; $c.Connect('127.0.0.1', $Port)
      $b = New-Object byte[] 8; $n = $c.GetStream().Read($b, 0, 8); $c.Close()
      if ([Text.Encoding]::ASCII.GetString($b, 0, $n) -like 'SSH-2.0*') { $ready = $true; break }
    } catch { }
  }
  if (-not $ready) { throw "跳板沒有起來 / The relay did not start (task state: $((Get-ScheduledTask $Name).State))" }
} catch {
  $why = $_
  Remove-Relay
  Stop-With "安裝失敗,已還原。 / Install failed and was rolled back: $why"
}

# 只是要印給人看的,查不到不能算安裝失敗。不用 Get-NetIPConfiguration:WSL 剛建好虛擬網卡的那一刻
# 它會丟例外。改問系統「要連外面的話,會用哪個位址」—— UDP 的 Connect 不會真的送出封包。
$ip = 'THIS_PC_IP'
try {
  $udp = New-Object Net.Sockets.UdpClient
  $udp.Connect('1.1.1.1', 53)
  $ip = $udp.Client.LocalEndPoint.Address.ToString()
  $udp.Close()
} catch { }
Ok '跳板已啟動,之後開機會自動執行。 / The relay is running and will start at boot.'
Write-Host ''
Write-Host "  Mac:   ./quick-install.sh relay@${ip}:$Port"
Write-Host "  不在同一個區網的話,要在路由器把 TCP $Port 轉到這台,並改用對外的 IP。"
Write-Host "  From another network, forward TCP $Port on your router and use the public IP."
