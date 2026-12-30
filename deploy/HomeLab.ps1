param([ValidateSet('Open', 'Update', 'Uninstall')] [string]$Action = 'Open')
$ErrorActionPreference='Stop'
$project = Split-Path -Parent $PSScriptRoot
Set-Location -LiteralPath $project
$site = Get-Content -LiteralPath (Join-Path $project 'site.json') -Raw | ConvertFrom-Json
$gateway = [System.Net.IPAddress]::Parse($site.gatewayIp).ToString()
$ssh = "$env:WINDIR\System32\OpenSSH\ssh.exe"
$target = "root@$gateway"
if ($Action -eq 'Open') {
  Start-Process "https://${gateway}:4180/"
  exit 0
}\nif ($Action -eq 'Uninstall') {
  $script = @'
set -e
cd /root/hl-home
test "$(jsonfilter -i site.json -e '@["storageMounts"].routerDataDir')" = /root/hl-home
test ! -e /etc/homelab-safeops/pending.json
test ! -e nikki-mixin.pending-rollback.yaml
test -x /etc/init.d/homelab-agent
test -x /etc/init.d/homelab-guardian
grep -q -- '-monitor-only' /etc/init.d/homelab-agent
cmp -s /etc/init.d/homelab-cgroups /root/hl-home/homelab-cgroups.init
if [ -e /etc/init.d/homelab-https ]; then
  cmp -s /etc/init.d/homelab-https /root/hl-home/https/homelab-https.init
  /etc/init.d/homelab-https disable
  /etc/init.d/homelab-https stop
  rm -f /etc/init.d/homelab-https /lib/upgrade/keep.d/homelab-https
fi
for svc in homelab-agent homelab-guardian; do
  /etc/init.d/$svc disable
  /etc/init.d/$svc stop
done
for i in $(seq 1 15); do
  if ! pidof homelab-agent homelab-guard >/dev/null; then break; fi
  sleep 1
done
if pidof homelab-agent homelab-guard >/dev/null; then exit 1; fi
/etc/init.d/homelab-cgroups disable
for dir in /sys/fs/cgroup/homelab-agent /sys/fs/cgroup/homelab-guardian; do
  if test -d "$dir"; then rmdir "$dir"; fi
done
rm -f /etc/init.d/homelab-agent /etc/init.d/homelab-guardian /etc/init.d/homelab-cgroups
rm -f /usr/local/bin/homelab-agent /usr/local/bin/homelab-guard
rm -f /lib/upgrade/keep.d/homelab-agent /lib/upgrade/keep.d/homelab-guardian
if test -z "$(cat /sys/fs/cgroup/services/cgroup.subtree_control)" && ! find /sys/fs/cgroup -mindepth 2 -name cgroup.subtree_control -exec grep -lE 'cpu|memory|pids' {} + 2>/dev/null | grep -q .; then
  echo '-cpu -memory -pids' >/sys/fs/cgroup/cgroup.subtree_control
fi
saved="/root/hl-home.saved-$(date +%Y%m%d-%H%M%S)"
test ! -e "$saved"
cd /root
mv /root/hl-home "$saved"
echo "Saved data: $saved"
'@
  $script.Replace("`r","") | & $ssh -o StrictHostKeyChecking=yes $target 'sh -s'
  exit $LASTEXITCODE
}
$ProgressPreference='SilentlyContinue'
$tools=Join-Path $project '.tools'
$deps=Join-Path $project 'node_modules'
if ((Test-Path $tools) -or (Test-Path $deps)) { throw 'Use a clean project directory for the temporary build.' }
$null=New-Item -ItemType Directory -Path $tools
try {
  $goZip=Join-Path $tools 'go.zip'
  Invoke-WebRequest 'https://dl.google.com/go/go1.26.12.windows-amd64.zip' -OutFile $goZip
  if ((Get-FileHash $goZip).Hash -ne '9c7ccefaccc9865cc5493fb02f6eddc053d45acbc6e86f30ab6c400613d7fcf4') { throw 'Go checksum mismatch' }
  tar -xf $goZip -C $tools
  if ($LASTEXITCODE) { throw 'Go extraction failed' }
  $node=Invoke-RestMethod 'https://registry.npmjs.org/node-win-x64/26.0.0'
  $nodeArchive=Join-Path $tools 'node.tgz'
  Invoke-WebRequest $node.dist.tarball -OutFile $nodeArchive
  if ((Get-FileHash $nodeArchive -Algorithm SHA1).Hash -ne $node.dist.shasum) { throw 'Node checksum mismatch' }
  tar -xf $nodeArchive -C $tools
  if ($LASTEXITCODE) { throw 'Node extraction failed' }
  Rename-Item (Join-Path $tools 'package') 'node'
  $env:Path="$tools\node\bin;$tools\go\bin;$env:WINDIR\System32\OpenSSH;$env:Path"
  $env:GOPATH="$tools\gopath"
  $env:GOCACHE="$tools\cache"
  $env:PNPM_HOME="$tools\pnpm"
  $env:HL_APP_DIR='/root/hl-home'
  $env:HL_DATA_MOUNT='/overlay'
  $env:MSYS2_ARG_CONV_EXCL='*'
  $env:MSYS_NO_PATHCONV='1'
  $env:OS='Windows_NT'
  pnpm install --frozen-lockfile --store-dir "$tools\store"
  if ($LASTEXITCODE) { throw 'Dependency installation failed' }
  & 'D:\Git\bin\bash.exe' -c 'export PATH="/c/Windows/System32/OpenSSH:$PATH"; exec bash deploy/deploy-from-mac.sh "$1"' update $gateway
  if ($LASTEXITCODE) { throw 'Update failed' }
} finally {
  foreach ($path in @($deps,$tools)) {
    if (Test-Path -LiteralPath $path) {
      $resolved=(Resolve-Path -LiteralPath $path).Path
      if ($resolved -eq $path -and -not (Get-Item -LiteralPath $path).LinkType) {
        Remove-Item -LiteralPath $path -Recurse -Force
      }
    }
  }
}