$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$notices = Join-Path $root 'main/Resources/THIRD_PARTY_NOTICES.txt'
$output = [System.Collections.Generic.List[string]]::new()
$licensePaths = @(
    'NOTICE'
    'LICENSE'
    'ThirdParty/LocalSend-LICENSE'
    'ThirdParty/CocoaAsyncSocket/LICENSE.txt'
    'WebRTC/LICENSE-Go'
    'WebRTC/PATENTS-Go'
)
$licensePaths += Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'LICENSES') -Recurse -File |
    Sort-Object FullName |
    ForEach-Object { [System.IO.Path]::GetRelativePath($root, $_.FullName).Replace('\', '/') }

foreach ($relativePath in $licensePaths) {
    $output.Add('')
    $output.Add("===== $relativePath =====")
    $licenseText = [System.IO.File]::ReadAllText((Join-Path $root $relativePath))
    $output.Add(($licenseText.TrimEnd() -replace "\r\n", "`n"))
}
[System.IO.File]::WriteAllText($notices, ($output -join "`n") + "`n", [System.Text.UTF8Encoding]::new($false))
