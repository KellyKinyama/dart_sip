# Cross-compile the multi-provider anchoring trunk to a linux-x64
# ELF from a Windows host. Uses `dart compile exe --target-os=linux`
# (Dart 3.6+), which cross-compiles without needing WSL / Docker /
# Linux at build time.
#
# Output:
#   packages\sip_proxy\build\linux-x64\pbx_multi_provider_anchor_trunk
#     ELF 64-bit LSB pie executable, x86-64, dynamically linked,
#     GNU/Linux 2.6.32+ (glibc). ~7 MB, self-contained (bundles
#     the Dart runtime); no Dart SDK needed on the target.
#
# Deploy to a Linux host, then run e.g.:
#   scp .\build\linux-x64\pbx_multi_provider_anchor_trunk root@10.1.8.20:/usr/local/bin/
#   ssh root@10.1.8.20 /usr/local/bin/pbx_multi_provider_anchor_trunk --help

param(
    [string]$Target = 'x64',    # x64 | arm64 (arm64 requires Dart 3.6+)
    [switch]$Verbose
)

$ErrorActionPreference = 'Stop'

$repo   = Split-Path -Parent $PSScriptRoot   # ...\packages\sip_proxy
$src    = Join-Path $repo 'example\pbx_multi_provider_anchor_trunk.dart'
$outDir = Join-Path $repo "build\linux-$Target"
$outBin = Join-Path $outDir 'pbx_multi_provider_anchor_trunk'

if (-not (Test-Path $outDir)) {
    New-Item -ItemType Directory -Force -Path $outDir | Out-Null
}

$dartArgs = @(
    'compile', 'exe',
    $src,
    '--target-os=linux',
    "--target-arch=$Target",
    '-o', $outBin
)
if ($Verbose) { $dartArgs += '--verbose' }

Write-Host "[build] dart $($dartArgs -join ' ')"
Push-Location $repo
try {
    & dart @dartArgs
    if ($LASTEXITCODE -ne 0) {
        throw "dart compile exe exited with code $LASTEXITCODE"
    }
}
finally {
    Pop-Location
}

$size = [math]::Round((Get-Item $outBin).Length / 1MB, 2)
Write-Host ""
Write-Host "[build] OK  $outBin  ($size MB)"
Write-Host ""
Write-Host "Deploy example:"
Write-Host "  scp `"$outBin`" root@10.1.8.20:/usr/local/bin/"
Write-Host "  ssh root@10.1.8.20 /usr/local/bin/pbx_multi_provider_anchor_trunk --help"
