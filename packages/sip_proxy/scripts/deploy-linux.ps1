# Deploy the multi-provider trunk to 10.1.8.20 (or another host).
# Copies the pre-built Linux binary, systemd unit, and example config
# to the target, then enables and starts the service.
#
# Prereq: run scripts\build-linux.ps1 first, and have an SSH key
# accepted by the target root (or pass -SshUser).

param(
    [string]$Target      = '10.1.8.20',
    [string]$SshUser     = 'root',
    [string]$BinDest     = '/usr/local/bin',
    [string]$ConfigDest  = '/etc/rtpengine',
    [string]$UnitDest    = '/etc/systemd/system',
    [switch]$SkipConfig,
    [switch]$SkipEnable
)

$ErrorActionPreference = 'Stop'

$repo    = Split-Path -Parent $PSScriptRoot
$bin     = Join-Path $repo 'build\linux-x64\pbx_multi_provider_anchor_trunk'
$unit    = Join-Path $PSScriptRoot 'rtpengine-trunk.service'
$example = Join-Path $PSScriptRoot 'providers.example.json'

foreach ($f in @($bin, $unit, $example)) {
    if (-not (Test-Path $f)) {
        throw "missing: $f  (did you run build-linux.ps1?)"
    }
}

$sshTarget = "$SshUser@$Target"
$prefix    = if ($SshUser -eq 'root') { '' } else { 'sudo ' }

Write-Host "[deploy] target = $sshTarget"
Write-Host "[deploy] binary = $bin"

# Ensure destination dirs + user.
Write-Host "[deploy] preparing remote dirs..."
& ssh $sshTarget "${prefix}install -d -m 0755 $BinDest $ConfigDest && (id rtpengine >/dev/null 2>&1 || ${prefix}useradd --system --no-create-home --shell /usr/sbin/nologin rtpengine)"

Write-Host "[deploy] copying binary..."
& scp $bin "${sshTarget}:/tmp/pbx_multi_provider_anchor_trunk"
& ssh $sshTarget "${prefix}install -m 0755 /tmp/pbx_multi_provider_anchor_trunk $BinDest/pbx_multi_provider_anchor_trunk && rm -f /tmp/pbx_multi_provider_anchor_trunk"

if (-not $SkipConfig) {
    Write-Host "[deploy] copying example config (won't overwrite if exists)..."
    & scp $example "${sshTarget}:/tmp/providers.example.json"
    & ssh $sshTarget "if [ ! -f $ConfigDest/providers.json ]; then ${prefix}install -m 0640 -o rtpengine -g rtpengine /tmp/providers.example.json $ConfigDest/providers.json; echo '  installed new $ConfigDest/providers.json (edit it!)'; else echo '  $ConfigDest/providers.json already exists, left untouched'; fi; rm -f /tmp/providers.example.json"
}

Write-Host "[deploy] copying systemd unit..."
& scp $unit "${sshTarget}:/tmp/rtpengine-trunk.service"
& ssh $sshTarget "${prefix}install -m 0644 /tmp/rtpengine-trunk.service $UnitDest/rtpengine-trunk.service && rm -f /tmp/rtpengine-trunk.service && ${prefix}systemctl daemon-reload"

if (-not $SkipEnable) {
    Write-Host "[deploy] enabling + restarting rtpengine-trunk.service..."
    & ssh $sshTarget "${prefix}systemctl enable rtpengine-trunk.service; ${prefix}systemctl restart rtpengine-trunk.service; sleep 1; ${prefix}systemctl --no-pager status rtpengine-trunk.service | head -15"
}

Write-Host ""
Write-Host "[deploy] done. Follow logs with:"
Write-Host "  ssh $sshTarget '${prefix}journalctl -u rtpengine-trunk -f'"
