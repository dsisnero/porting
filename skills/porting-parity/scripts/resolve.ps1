# Resolve and verify a prebuilt porting release for Windows.
# Prints the absolute binary path on stdout.
$ErrorActionPreference = "Stop"

$repo = if ($env:PORTING_REPO) { $env:PORTING_REPO } else { "dsisnero/porting" }
$arch = $env:PROCESSOR_ARCHITECTURE
if ($arch -ne "AMD64") {
    throw "Unsupported Windows architecture: $arch"
}
$platform = "windows-x86_64"

$version = $env:PORTING_VERSION
if (-not $version) {
    $version = gh release view --repo $repo --json tagName --jq .tagName
}
if (-not $version) {
    throw "Could not resolve a porting release version."
}

$cacheRoot = if ($env:PORTING_CACHE_DIR) { $env:PORTING_CACHE_DIR } else { Join-Path $HOME ".cache\porting" }
$dest = Join-Path (Join-Path $cacheRoot $version) $platform
$binary = Join-Path $dest "porting.exe"
$manifest = Join-Path $dest "porting-manifest.json"
if ((Test-Path $binary) -and (Test-Path $manifest)) {
    if (-not (Select-String -Path $manifest -Pattern "`"platform`": `"$platform`"" -Quiet)) {
        throw "Cached manifest platform does not match $platform."
    }
    Write-Output $binary
    exit 0
}

$archive = "porting-$platform.zip"
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ([System.Guid]::NewGuid().ToString())
New-Item -ItemType Directory -Path $tmp | Out-Null
try {
    gh release download $version --repo $repo --pattern $archive --pattern "$archive.sha256" --dir $tmp
    $expected = (Get-Content (Join-Path $tmp "$archive.sha256") -TotalCount 1).Split()[0]
    $actual = (Get-FileHash (Join-Path $tmp $archive) -Algorithm SHA256).Hash.ToLower()
    if ($expected.ToLower() -ne $actual) {
        throw "Checksum mismatch for $archive."
    }
    New-Item -ItemType Directory -Force -Path $dest | Out-Null
    Expand-Archive -Path (Join-Path $tmp $archive) -DestinationPath $dest -Force
    if (-not (Test-Path $manifest)) {
        throw "Release archive is missing porting-manifest.json."
    }
    if (-not (Select-String -Path $manifest -Pattern "`"platform`": `"$platform`"" -Quiet)) {
        throw "Release manifest platform does not match $platform."
    }
    Write-Output $binary
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
