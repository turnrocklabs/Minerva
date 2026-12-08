param(
    [Parameter(Mandatory)]
    [string]$ZigVersion
)

$ErrorActionPreference = 'Stop'
$bundle = "zig-x86_64-windows-$ZigVersion"
$zigDir = Join-Path $env:RUNNER_TEMP $bundle
$zigExe = Join-Path $zigDir 'zig.exe'

if (Test-Path -LiteralPath $zigExe -PathType Leaf) {
    Write-Host "Using cached Zig $ZigVersion"
} else {
    $archive = Join-Path $env:RUNNER_TEMP "$bundle.zip"
    Invoke-WebRequest -Uri "https://ziglang.org/download/$ZigVersion/$bundle.zip" -OutFile $archive
    Expand-Archive -LiteralPath $archive -DestinationPath $env:RUNNER_TEMP -Force
}

& $zigExe version
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
Add-Content -Path $env:GITHUB_PATH -Value $zigDir
