. (Join-Path $PSScriptRoot 'common.ps1')

if ($settings.requireAdmin -eq $true) {
    . (Join-Path $PSScriptRoot 'admin.ps1')
    Invoke-AdminRelaunch -ScriptPath $PSCommandPath
}

$state = Read-ServiceState
foreach ($item in @(@($state.relayPid, $nodeExe, $relayPath), @($state.serverPid, $nodeExe, $serverPath))) {
    if (Test-OwnedProcess ([int]$item[0]) $item[1] $item[2]) {
        Stop-Process -Id ([int]$item[0]) -ErrorAction Stop
    }
}
$state.relayPid = 0
$state.serverPid = 0
if (Test-Path -LiteralPath $runtime) {
    $state | ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding UTF8
}
Write-Output 'Stopped identity-verified Claude connector processes. OAuth credentials are preserved.'
