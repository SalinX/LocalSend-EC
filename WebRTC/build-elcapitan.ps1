param(
    [Parameter(Mandatory)]
    [string]$GoRoot
)

$ErrorActionPreference = 'Stop'
$GoRoot = (Resolve-Path -LiteralPath $GoRoot).Path
$go = Join-Path $GoRoot 'bin/go.exe'
$linker = Join-Path $GoRoot 'pkg/tool/windows_amd64/link.exe'
$patch = Join-Path $PSScriptRoot 'go1.26.1-elcapitan.patch'
if ((Get-Content -LiteralPath (Join-Path $GoRoot 'VERSION') -TotalCount 1) -ne 'go1.26.1') {
    throw 'Use a writable copy of the Go 1.26.1 Windows x64 distribution.'
}

$previousCeiling = $env:GIT_CEILING_DIRECTORIES
$env:GIT_CEILING_DIRECTORIES = Split-Path -Parent $GoRoot
try {
    & git -C $GoRoot apply --reverse --check $patch 2>$null
    if ($LASTEXITCODE -ne 0) {
        & git -C $GoRoot apply $patch
        if ($LASTEXITCODE -ne 0) { throw 'Could not apply the El Capitan compatibility patch.' }
    }
    & git -C $GoRoot apply --reverse --check $patch
    if ($LASTEXITCODE -ne 0) { throw 'The El Capitan patch was not applied to the Go SDK.' }
} finally {
    $env:GIT_CEILING_DIRECTORIES = $previousCeiling
}

$env:GOROOT = $GoRoot
$env:GOTOOLCHAIN = 'local'
$env:CGO_ENABLED = '0'
$env:GOOS = 'windows'
$env:GOARCH = 'amd64'
$env:GOAMD64 = 'v1'
Push-Location -LiteralPath $GoRoot
try {
    & $go build -o "$linker.new.exe" cmd/link
    if ($LASTEXITCODE -ne 0) { throw 'Could not rebuild the Go Mach-O linker.' }
    Move-Item -LiteralPath "$linker.new.exe" -Destination $linker -Force
} finally {
    Pop-Location
}

$env:GOOS = 'darwin'
$output = Join-Path $PSScriptRoot 'bin'
New-Item -ItemType Directory -Path $output -Force | Out-Null
Push-Location -LiteralPath $PSScriptRoot
try {
    & $go build -mod=readonly -buildvcs=false -trimpath -ldflags '-s -w' -o (Join-Path $output 'localsend-webrtc') .
    if ($LASTEXITCODE -ne 0) { throw 'Could not cross-compile the WebRTC helper.' }
} finally {
    Pop-Location
}
