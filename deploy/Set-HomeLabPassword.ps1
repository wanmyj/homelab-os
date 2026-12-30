param([switch]$Reset)
$ErrorActionPreference = 'Stop'
$site = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../site.json') -Raw | ConvertFrom-Json
$gateway = [System.Net.IPAddress]::Parse($site.gatewayIp).ToString()

function Send-PrivateInput([string]$Command, [string]$InputText) {
  $p = [System.Diagnostics.Process]::new()
  $p.StartInfo.FileName = "$env:WINDIR\System32\OpenSSH\ssh.exe"
  $p.StartInfo.Arguments = '-T -o BatchMode=yes -o StrictHostKeyChecking=yes root@' + $gateway + ' "' + $Command + '"'
  $p.StartInfo.UseShellExecute = $false
  $p.StartInfo.RedirectStandardInput = $true
  $p.StartInfo.RedirectStandardOutput = $true
  try {
    $null = $p.Start()
    $p.StandardInput.Write($InputText)
    $p.StandardInput.Close()
    $result = $p.StandardOutput.ReadToEnd().Trim()
    $p.WaitForExit()
    if ($p.ExitCode -ne 0) { throw 'SSH operation failed.' }
    return $result
  } finally {
    $p.Dispose()
  }
}

$oldEncoding = [Console]::InputEncoding
try {
  $first = Read-Host 'HomeLab password (at least 12 characters)' -AsSecureString
  $second = Read-Host 'Repeat password' -AsSecureString
  $one = [System.Net.NetworkCredential]::new('', $first).Password
  $two = [System.Net.NetworkCredential]::new('', $second).Password
  if ($one.Length -lt 12 -or $one -cne $two) { throw 'Passwords differ or are too short.' }
  if ([Text.Encoding]::UTF8.GetByteCount($one) -gt 1024) { throw 'Password too long.' }
  [Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
  if ($Reset) {
    $command = 'umask 077; cd /root/hl-home && test -s auth.json && test -x /usr/local/bin/homelab-agent && /usr/local/bin/homelab-agent --init-auth -out auth.json && chmod 600 auth.json'
  } else {
    $command = 'umask 077; cd /root/hl-home && test ! -e auth.json && ./.init-auth --init-auth -out auth.json && chmod 600 auth.json'
  }
  $null = Send-PrivateInput $command $one
  if ($Reset) {
    Start-Sleep -Seconds 3
    $json = @{ password = $one } | ConvertTo-Json -Compress
    $verify = "curl -sS --max-time 10 -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -H 'Origin: http://127.0.0.1:4180' --data-binary @- http://127.0.0.1:4180/api/v1/auth/login"
    $status = Send-PrivateInput $verify $json
    if ($status -ne '200') { throw "HomeLab login verification returned HTTP $status." }
    'HomeLab password reset and login verified.'
  } else {
    'HomeLab password initialized.'
  }
} finally {
  [Console]::InputEncoding = $oldEncoding
  $one = $two = $json = $null
  if ($first) { $first.Dispose() }
  if ($second) { $second.Dispose() }
}