$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$packageRoot = Resolve-DevSpacePackageRoot
$logsDir = Join-Path $RuntimeRoot 'logs'
$devspaceHealthUrl = "http://127.0.0.1:$DevSpacePort/healthz"
$tunnelHealthUrl = "http://127.0.0.1:$TunnelHealthPort"
$proxyUrl = Resolve-OptionalHttpProxy

function Test-McpInitializeNoAuth {
  $body = @{
    jsonrpc = '2.0'
    id = 1
    method = 'initialize'
    params = @{
      protocolVersion = '2025-06-18'
      capabilities = @{}
      clientInfo = @{ name = 'devspace-tunnel-launcher'; version = '1.0.0' }
    }
  } | ConvertTo-Json -Depth 8 -Compress
  try {
    $response = Invoke-WebRequest -Uri "http://127.0.0.1:$DevSpacePort/mcp" -Method Post -UseBasicParsing -TimeoutSec 4 `
      -ContentType 'application/json' -Headers @{ Accept = 'application/json, text/event-stream' } -Body $body
    return ($response.StatusCode -eq 200) -and ($response.Content -notmatch '(?i)unauthorized')
  } catch { return $false }
}

function Wait-TunnelMcpReady {
  param([int]$TimeoutSeconds)
  $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
  do {
    try {
      $response = Invoke-WebRequest -Uri "$tunnelHealthUrl/readyz" -UseBasicParsing -TimeoutSec 2
      if (($response.StatusCode -eq 200) -and ($response.Content -notmatch '(?i)(requires auth|unauthorized)')) { return $true }
    } catch {}
    Start-Sleep -Milliseconds 300
  } while ((Get-Date) -lt $deadline)
  return $false
}

function Get-ReusableDevSpaceProcess {
  $owners = @(Get-LoopbackPortOwners -Port $DevSpacePort)
  if ($owners.Count -eq 0) { return $null }
  if ($owners.Count -ne 1) {
    throw "Loopback port $DevSpacePort is owned by multiple PIDs ($($owners -join ', ')); no process was stopped."
  }

  $ownerPid = [int]$owners[0]
  $details = Get-ProcessDetails -ProcessId $ownerPid
  if (-not $details -or -not (Test-SamePath -Actual $details.Path -Expected $NodeExe)) {
    throw "Loopback port $DevSpacePort is owned by PID $ownerPid (not the expected Node executable); no process was stopped."
  }

  if (-not [string]::IsNullOrWhiteSpace($details.CommandLine) -and -not (Test-CommandContainsPath -CommandLine $details.CommandLine -ExpectedPath $ServerScript)) {
    throw "Loopback port $DevSpacePort is owned by PID $ownerPid (command line does not match server.mjs); no process was stopped."
  }

  try {
    $healthResponse = Invoke-WebRequest -Uri $devspaceHealthUrl -UseBasicParsing -TimeoutSec 3
    $health = $healthResponse.Content | ConvertFrom-Json
    $hasSignature = ($healthResponse.StatusCode -eq 200) -and ($health.ok -eq $true) -and ($health.name -eq 'devspace')
  } catch { $hasSignature = $false }

  if (-not $hasSignature) {
    throw "Loopback port $DevSpacePort is owned by PID $ownerPid, but DevSpace health verification failed."
  }

  if (-not (Test-McpInitializeNoAuth)) {
    throw "Verified DevSpace PID $ownerPid on port $DevSpacePort still requires OAuth/Bearer auth instead of tunnel-noauth."
  }

  return $details.Process
}

if (-not (Test-Path -LiteralPath $NodeExe)) { throw "Node.js executable not found: $NodeExe" }
if (-not (Test-Path -LiteralPath $TunnelClient)) { throw "OpenAI tunnel-client not found: $TunnelClient" }
if (-not (Test-Path -LiteralPath $ProfileFile)) { throw "Tunnel profile not found: $ProfileFile (copy profiles/devspace.example.yaml to profiles/devspace.yaml)" }

New-Item -ItemType Directory -Path $RuntimeRoot, $logsDir, (Join-Path $RuntimeRoot 'state'), (Join-Path $RuntimeRoot 'config'), (Join-Path $RuntimeRoot 'worktrees') -Force | Out-Null

if (-not (Test-Path -LiteralPath $SecretPath)) {
  & (Join-Path $PSScriptRoot 'configure-runtime-key.ps1')
}

if (Test-Path -LiteralPath $StatePath) {
  $existingState = $null
  try { $existingState = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json } catch { Write-Warning 'State file is unreadable; recovering safely.' }

  if ($existingState -and ($existingState.proxy -eq $proxyUrl) -and (Test-DevSpaceHealthy -State $existingState) -and (Test-TunnelHealthy -State $existingState) -and
      (Test-McpInitializeNoAuth) -and (Wait-TunnelMcpReady -TimeoutSeconds 3)) {
    Write-Host 'ChatGPT DevSpace and OpenAI Tunnel are already running.'
    Write-Host "Local admin UI: $tunnelHealthUrl/ui"
    exit 0
  }

  Write-Host 'Detected stale or incomplete state; recovering safely...'
  if ($existingState -and (Test-DevSpaceHealthy -State $existingState)) {
    if (Test-TunnelIdentity -State $existingState) {
      Stop-Process -Id ([int]$existingState.tunnelPid) -Force -ErrorAction SilentlyContinue
    }
  } else {
    Stop-VerifiedServiceProcesses -State $existingState
  }
  Remove-ServiceStateFiles
  Start-Sleep -Milliseconds 300
}

$devspace = Get-ReusableDevSpaceProcess
$devspaceStartedHere = $false
if ($devspace) {
  Write-Host "Reusing verified DevSpace PID $($devspace.Id)."
}

$tunnelOwners = @(Get-LoopbackPortOwners -Port $TunnelHealthPort)
if ($tunnelOwners.Count -gt 0) {
  if ($tunnelOwners.Count -ne 1) {
    throw "Loopback port $TunnelHealthPort is owned by multiple PIDs ($($tunnelOwners -join ', ')); no process was stopped."
  }
  $existingTunnelPid = [int]$tunnelOwners[0]
  $existingTunnel = Get-ProcessDetails -ProcessId $existingTunnelPid
  $tunnelMatches = $existingTunnel -and (
    [string]::IsNullOrWhiteSpace($existingTunnel.CommandLine) -or
    (Test-CommandContainsPath -CommandLine $existingTunnel.CommandLine -ExpectedPath $ProfileFile)
  )
  if (-not $existingTunnel -or -not (Test-SamePath -Actual $existingTunnel.Path -Expected $TunnelClient) -or -not $tunnelMatches) {
    throw "Loopback port $TunnelHealthPort is owned by unverified PID $existingTunnelPid; no process was stopped."
  }
  Write-Host "Restarting verified tunnel-client PID $existingTunnelPid to refresh MCP session."
  Stop-Process -Id $existingTunnelPid -Force
  for ($i = 0; $i -lt 30; $i++) {
    Start-Sleep -Milliseconds 200
    if ((Get-LoopbackPortOwners -Port $TunnelHealthPort).Count -eq 0) { break }
  }
  if ((Get-LoopbackPortOwners -Port $TunnelHealthPort).Count -gt 0) {
    throw "Port $TunnelHealthPort is still busy after stopping tunnel-client PID $existingTunnelPid."
  }
}

$encryptedKey = Get-Content -LiteralPath $SecretPath -Raw
$secureKey = ConvertTo-SecureString -String $encryptedKey
$pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secureKey)
try {
  $env:CONTROL_PLANE_API_KEY = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
} finally {
  if ($pointer -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
}

if (-not [string]::IsNullOrWhiteSpace($Settings.gitBinDir)) {
  $env:Path = "$($Settings.gitBinDir);" + $env:Path
}
$env:HOST = '127.0.0.1'
$env:PORT = [string]$DevSpacePort
$env:DEVSPACE_PACKAGE_ROOT = $packageRoot
$env:DEVSPACE_PUBLIC_BASE_URL = "http://127.0.0.1:$DevSpacePort"
$env:DEVSPACE_CONFIG_DIR = Join-Path $RuntimeRoot 'config'
$env:DEVSPACE_STATE_DIR = Join-Path $RuntimeRoot 'state'
$env:DEVSPACE_WORKTREE_ROOT = Join-Path $RuntimeRoot 'worktrees'
if ($Settings.allowedRoots -and $Settings.allowedRoots.Count -gt 0) {
  $env:DEVSPACE_ALLOWED_ROOTS = $Settings.allowedRoots -join ','
}
$env:DEVSPACE_AUTH_MODE = 'tunnel-noauth'
$env:DEVSPACE_TUNNEL_NO_AUTH = '1'
$env:NO_PROXY = '127.0.0.1,localhost'
$env:no_proxy = '127.0.0.1,localhost'

$devspaceOut = Join-Path $logsDir 'devspace.out.log'
$devspaceErr = Join-Path $logsDir 'devspace.err.log'
$doctorLog = Join-Path $logsDir 'tunnel-doctor.log'
$tunnelLog = Join-Path $logsDir 'tunnel-client.log'

if (-not $devspace) {
  $devspace = Start-Process -FilePath $NodeExe `
    -ArgumentList @($ServerScript) `
    -WorkingDirectory $ConnectorRoot -WindowStyle Hidden -PassThru `
    -RedirectStandardOutput $devspaceOut -RedirectStandardError $devspaceErr
  $devspaceStartedHere = $true

  if (-not (Wait-HttpOk -Url $devspaceHealthUrl -TimeoutSeconds 45)) {
    Stop-Process -Id $devspace.Id -Force -ErrorAction SilentlyContinue
    throw "DevSpace failed to start. Check log: $devspaceErr"
  }
  if (-not (Test-McpInitializeNoAuth)) {
    Stop-Process -Id $devspace.Id -Force -ErrorAction SilentlyContinue
    throw 'DevSpace started, but MCP initialize did not accept local tunnel-noauth requests.'
  }
}

try {
  $tunnelArgs = @('run', '--profile-file', $ProfileFile, '--pid.file', $TunnelPidFile, '--log.file', $tunnelLog)
  if ($proxyUrl) {
    $tunnelArgs += @('--control-plane.http-proxy', $proxyUrl)
  }

  $tunnel = Start-Process -FilePath $TunnelClient `
    -ArgumentList $tunnelArgs `
    -WorkingDirectory $ConnectorRoot -WindowStyle Hidden -PassThru

  if (-not (Wait-TunnelMcpReady -TimeoutSeconds 30)) {
    Stop-Process -Id $tunnel.Id -Force -ErrorAction SilentlyContinue
    try {
      $doctorArgs = @('doctor', '--profile-file', $ProfileFile, '--explain')
      if ($proxyUrl) { $doctorArgs += @('--control-plane.http-proxy', $proxyUrl) }
      & $TunnelClient @doctorArgs *>&1 | Out-File -FilePath $doctorLog -Encoding UTF8
    } catch {}
    throw "OpenAI Tunnel did not become ready. Diagnostic logs: $doctorLog and $tunnelLog"
  }

  $devspace.Refresh()
  $tunnel.Refresh()
  [pscustomobject]@{
    schemaVersion = 2
    tunnelPid = $tunnel.Id
    devspacePid = $devspace.Id
    tunnelProcessPath = $TunnelClient
    devspaceProcessPath = $NodeExe
    tunnelProcessStartTime = $tunnel.StartTime.ToString('o')
    devspaceProcessStartTime = $devspace.StartTime.ToString('o')
    proxy = $proxyUrl
    mcpUrl = "http://127.0.0.1:$DevSpacePort/mcp"
    adminUi = "$tunnelHealthUrl/ui"
    startedAt = (Get-Date).ToString('o')
  } | ConvertTo-Json | Set-Content -LiteralPath $StatePath -Encoding UTF8

  Write-Host ''
  Write-Host 'ChatGPT DevSpace (tunnel-noauth) and OpenAI Secure MCP Tunnel are running.'
  Write-Host ("Outbound mode: " + $(if ($proxyUrl) { "HTTP proxy ($proxyUrl)" } else { 'Direct connection' }))
  Write-Host "Local admin UI: $tunnelHealthUrl/ui"
} catch {
  if ($devspaceStartedHere) {
    Stop-Process -Id $devspace.Id -Force -ErrorAction SilentlyContinue
  }
  throw
} finally {
  Remove-Item Env:\CONTROL_PLANE_API_KEY -ErrorAction SilentlyContinue
}
