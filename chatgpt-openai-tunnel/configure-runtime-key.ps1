$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$secretDir = Split-Path -Path $SecretPath -Parent
New-Item -ItemType Directory -Path $secretDir -Force | Out-Null

Write-Host ''
Write-Host 'Paste your OpenAI Tunnel Runtime API Key (CONTROL_PLANE_API_KEY).'
Write-Host 'Input is hidden and stored encrypted with Windows DPAPI for your current user.'
$secureKey = Read-Host 'Runtime API Key' -AsSecureString

$pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secureKey)
try {
  $plainKey = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
  if ([string]::IsNullOrWhiteSpace($plainKey) -or $plainKey.Length -lt 16) {
    throw 'Runtime API Key is empty or unexpectedly short.'
  }
} finally {
  if ($pointer -ne [IntPtr]::Zero) {
    [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)
  }
  Remove-Variable plainKey -ErrorAction SilentlyContinue
}

$encrypted = ConvertFrom-SecureString -SecureString $secureKey
Set-Content -LiteralPath $SecretPath -Value $encrypted -Encoding Ascii -NoNewline

Write-Host ''
Write-Host "Runtime API Key encrypted and saved to: $SecretPath"
