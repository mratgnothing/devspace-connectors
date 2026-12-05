$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'common.ps1')

function Get-HttpStatus([string]$Url) {
  try { return (Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 3).StatusCode }
  catch {
    if ($_.Exception.Response) { return [int]$_.Exception.Response.StatusCode }
    return 'unreachable'
  }
}

$state = $null
if (Test-Path -LiteralPath $StatePath) {
  try { $state = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json }
  catch { Write-Warning 'State file is unreadable.' }
}

$devspaceIdentity = $state -and (Test-DevSpaceIdentity -State $state)
$tunnelIdentity = $state -and (Test-TunnelIdentity -State $state)
$stateHealthy = $state -and (Test-DevSpaceHealthy -State $state) -and (Test-TunnelHealthy -State $state)

[pscustomobject]@{
  stateValid = [bool]$stateHealthy
  devspaceIdentityVerified = [bool]$devspaceIdentity
  tunnelIdentityVerified = [bool]$tunnelIdentity
  devspaceHealth = Get-HttpStatus "http://127.0.0.1:$DevSpacePort/healthz"
  tunnelHealth = Get-HttpStatus "http://127.0.0.1:$TunnelHealthPort/healthz"
  tunnelReady = Get-HttpStatus "http://127.0.0.1:$TunnelHealthPort/readyz"
  oauthMetadataStatus = Get-HttpStatus "http://127.0.0.1:$DevSpacePort/.well-known/oauth-protected-resource/mcp"
  proxy = if ($state) { $state.proxy } else { $null }
  adminUi = "http://127.0.0.1:$TunnelHealthPort/ui"
} | ConvertTo-Json
