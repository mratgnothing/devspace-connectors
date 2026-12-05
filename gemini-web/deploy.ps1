. (Join-Path $PSScriptRoot 'common.ps1')

New-Item -ItemType Directory -Path (Join-Path $runtime 'private') -Force | Out-Null

if (!(Test-Path -LiteralPath $bridgeSecretPath)) {
    $bytes = New-Object byte[] 32
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    [Convert]::ToBase64String($bytes) | ConvertTo-SecureString -AsPlainText -Force | ConvertFrom-SecureString | Set-Content -LiteralPath $bridgeSecretPath -Encoding ASCII
    [Array]::Clear($bytes, 0, $bytes.Length)
}

$env:GEMINI_BRIDGE_TOKEN = Read-EncryptedSecret $bridgeSecretPath
try {
    & $nodeExe (Join-Path $PSScriptRoot 'deploy-worker.mjs')
    if ($LASTEXITCODE -ne 0) { throw 'Cloudflare HTTPS relay deployment failed.' }
} finally {
    Remove-Item Env:GEMINI_BRIDGE_TOKEN -ErrorAction SilentlyContinue
}
