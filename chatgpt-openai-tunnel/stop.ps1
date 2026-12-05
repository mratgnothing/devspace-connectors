$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

if (-not (Test-Path -LiteralPath $StatePath)) {
  Write-Host 'No running ChatGPT DevSpace OpenAI Tunnel state file found.'
  exit 0
}

$state = $null
try { $state = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json }
catch { Write-Warning 'State file could not be parsed; no process was stopped.' }

Stop-VerifiedServiceProcesses -State $state
Remove-ServiceStateFiles
Write-Host 'ChatGPT DevSpace OpenAI Tunnel state cleaned up.'
