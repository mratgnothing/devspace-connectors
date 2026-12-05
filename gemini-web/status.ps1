. (Join-Path $PSScriptRoot 'common.ps1')
$state = Read-ServiceState
$bridgeConnected = $false
$readyUrl = $settings.publicBaseUrl.TrimEnd('/') + '/_bridge/ready'
$proxyUrl = Resolve-OptionalHttpProxy

try {
    $response = if ($proxyUrl) {
        Invoke-RestMethod -Uri $readyUrl -Proxy $proxyUrl -TimeoutSec 6
    } else {
        Invoke-RestMethod -Uri $readyUrl -TimeoutSec 6
    }
    $bridgeConnected = $response.connected -eq $true
} catch {}

[pscustomobject]@{
    localHealthy = Test-LocalHealth
    serverRunning = [bool](Test-OwnedProcess $state.serverPid $nodeExe $serverPath)
    relayRunning = [bool](Test-OwnedProcess $state.relayPid $nodeExe $relayPath)
    bridgeConnected = $bridgeConnected
    mcpUrl = "$($settings.publicBaseUrl.TrimEnd('/'))/mcp"
} | ConvertTo-Json
