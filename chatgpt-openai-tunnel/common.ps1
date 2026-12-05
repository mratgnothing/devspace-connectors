$ErrorActionPreference = 'Stop'

$script:ConnectorRoot = $PSScriptRoot
$script:SettingsPath = Join-Path $PSScriptRoot 'settings.json'
if (-not (Test-Path -LiteralPath $script:SettingsPath)) {
  throw "Missing settings.json. Copy settings.example.json to settings.json and fill in your local paths first."
}
$script:Settings = Get-Content -LiteralPath $script:SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json

function Resolve-RelativeToConnector {
  param([string]$PathValue)
  if ([string]::IsNullOrWhiteSpace($PathValue)) { return '' }
  if ([IO.Path]::IsPathRooted($PathValue)) { return [IO.Path]::GetFullPath($PathValue) }
  return [IO.Path]::GetFullPath((Join-Path $script:ConnectorRoot $PathValue))
}

function Resolve-NodeExe {
  if (-not [string]::IsNullOrWhiteSpace($script:Settings.nodePath)) {
    return [IO.Path]::GetFullPath($script:Settings.nodePath)
  }
  $cmd = Get-Command node -ErrorAction SilentlyContinue
  if ($cmd -and $cmd.Source) { return $cmd.Source }
  throw 'Node.js was not found on PATH. Install Node.js >= 20.12 or set nodePath in settings.json.'
}

function Resolve-DevSpacePackageRoot {
  if (-not [string]::IsNullOrWhiteSpace($script:Settings.packageRoot)) {
    return Resolve-RelativeToConnector $script:Settings.packageRoot
  }
  $npmCmd = Get-Command npm -ErrorAction SilentlyContinue
  if ($npmCmd) {
    $globalRoot = (& npm root -g 2>$null | Select-Object -First 1)
    if ($globalRoot) {
      $candidate = Join-Path $globalRoot.Trim() '@waishnav\devspace'
      if (Test-Path -LiteralPath (Join-Path $candidate 'dist\server.js')) { return $candidate }
    }
  }
  throw 'Cannot locate @waishnav/devspace. Run "npm install -g @waishnav/devspace" or set packageRoot in settings.json.'
}

function Resolve-OptionalHttpProxy {
  foreach ($candidate in @($script:Settings.httpProxy, $env:DEVSPACE_HTTP_PROXY, $env:HTTPS_PROXY, $env:https_proxy, $env:HTTP_PROXY, $env:http_proxy)) {
    if (-not [string]::IsNullOrWhiteSpace($candidate)) {
      return $candidate.Trim().TrimEnd('/')
    }
  }
  return $null
}

$script:NodeExe = Resolve-NodeExe
$script:ServerScript = Join-Path $script:ConnectorRoot 'server.mjs'
$script:RuntimeRoot = Resolve-RelativeToConnector ($(if ($script:Settings.runtimeRoot) { $script:Settings.runtimeRoot } else { '.\runtime' }))
$script:TunnelClient = Resolve-RelativeToConnector ($(if ($script:Settings.tunnelClientPath) { $script:Settings.tunnelClientPath } else { '.\bin\tunnel-client.exe' }))
$script:ProfileFile = Resolve-RelativeToConnector ($(if ($script:Settings.profileFile) { $script:Settings.profileFile } else { '.\profiles\devspace.yaml' }))
$script:StatePath = Join-Path $script:RuntimeRoot 'state.json'
$script:TunnelPidFile = Join-Path $script:RuntimeRoot 'tunnel-client.pid'
$script:SecretPath = Join-Path $script:RuntimeRoot 'secrets\runtime-key.dpapi'
$script:DevSpacePort = if ($script:Settings.port) { [int]$script:Settings.port } else { 7676 }
$script:TunnelHealthPort = if ($script:Settings.tunnelHealthPort) { [int]$script:Settings.tunnelHealthPort } else { 8765 }

function Get-ProcessSafe {
  param([object]$ProcessId)
  if (-not $ProcessId) { return $null }
  return Get-Process -Id ([int]$ProcessId) -ErrorAction SilentlyContinue
}

function Test-SamePath {
  param([string]$Actual, [string]$Expected)
  if ([string]::IsNullOrWhiteSpace($Actual) -or [string]::IsNullOrWhiteSpace($Expected)) { return $false }
  try {
    return [string]::Equals(
      [IO.Path]::GetFullPath($Actual).TrimEnd('\'),
      [IO.Path]::GetFullPath($Expected).TrimEnd('\'),
      [StringComparison]::OrdinalIgnoreCase
    )
  } catch { return $false }
}

function Get-ProcessDetails {
  param([object]$ProcessId)
  $process = Get-ProcessSafe -ProcessId $ProcessId
  if (-not $process) { return $null }
  $commandLine = $null
  try { $commandLine = (Get-CimInstance Win32_Process -Filter "ProcessId = $($process.Id)" -ErrorAction Stop).CommandLine } catch {}
  try {
    return [pscustomobject]@{
      Process = $process
      Path = $process.Path
      CommandLine = $commandLine
      StartTime = $process.StartTime
    }
  } catch { return $null }
}

function Test-SavedStartTime {
  param([datetime]$Actual, [object]$Saved)
  if (-not $Saved) { return $true }
  try {
    $expected = [datetime]::Parse([string]$Saved, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
    return [Math]::Abs(($Actual.ToUniversalTime() - $expected.ToUniversalTime()).TotalSeconds) -lt 2
  } catch { return $false }
}

function Test-CommandContainsPath {
  param([string]$CommandLine, [string]$ExpectedPath)
  if ([string]::IsNullOrWhiteSpace($CommandLine)) { return $false }
  return $CommandLine.IndexOf($ExpectedPath, [StringComparison]::OrdinalIgnoreCase) -ge 0
}

function Get-LoopbackPortOwners {
  param([int]$Port)
  $owners = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
    Where-Object { $_.LocalAddress -in @('127.0.0.1', '0.0.0.0', '::', '::1') } |
    Select-Object -ExpandProperty OwningProcess -Unique)
  if ($owners.Count -gt 0) { return $owners }

  $netstatOwners = @()
  foreach ($line in @(& netstat.exe -ano -p tcp 2>$null)) {
    if ($line -match '^\s*TCP\s+(127\.0\.0\.1|0\.0\.0\.0|\[::\]|\[::1\]):(\d+)\s+\S+\s+LISTENING\s+(\d+)\s*$' -and [int]$Matches[2] -eq $Port) {
      $netstatOwners += [int]$Matches[3]
    }
  }
  return @($netstatOwners | Select-Object -Unique)
}

function Test-HttpOk {
  param([string]$Url, [int]$TimeoutSeconds = 3)
  try {
    $response = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec $TimeoutSeconds
    return $response.StatusCode -eq 200
  } catch { return $false }
}

function Wait-HttpOk {
  param([string]$Url, [int]$TimeoutSeconds)
  $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
  do {
    if (Test-HttpOk -Url $Url -TimeoutSeconds 3) { return $true }
    Start-Sleep -Milliseconds 500
  } while ((Get-Date) -lt $deadline)
  return $false
}

function Test-DevSpaceIdentity {
  param([object]$State)
  $details = Get-ProcessDetails -ProcessId $State.devspacePid
  if (-not $details) { return $false }
  if (-not (Test-SamePath -Actual $details.Path -Expected $script:NodeExe)) { return $false }
  if ($State.devspaceProcessStartTime) {
    return Test-SavedStartTime -Actual $details.StartTime -Saved $State.devspaceProcessStartTime
  }
  return (Test-CommandContainsPath -CommandLine $details.CommandLine -ExpectedPath $script:ServerScript) -or
    ((Get-LoopbackPortOwners -Port $script:DevSpacePort) -contains [int]$State.devspacePid)
}

function Test-TunnelIdentity {
  param([object]$State)
  $details = Get-ProcessDetails -ProcessId $State.tunnelPid
  if (-not $details) { return $false }
  if (-not (Test-SamePath -Actual $details.Path -Expected $script:TunnelClient)) { return $false }
  if ($State.tunnelProcessStartTime) {
    return Test-SavedStartTime -Actual $details.StartTime -Saved $State.tunnelProcessStartTime
  }
  return (Test-CommandContainsPath -CommandLine $details.CommandLine -ExpectedPath $script:ProfileFile) -or
    ((Get-LoopbackPortOwners -Port $script:TunnelHealthPort) -contains [int]$State.tunnelPid)
}

function Test-DevSpaceHealthy {
  param([object]$State)
  if (-not (Test-DevSpaceIdentity -State $State)) { return $false }
  if ((Get-LoopbackPortOwners -Port $script:DevSpacePort) -notcontains [int]$State.devspacePid) { return $false }
  return Test-HttpOk -Url "http://127.0.0.1:$($script:DevSpacePort)/healthz"
}

function Test-TunnelHealthy {
  param([object]$State)
  if (-not (Test-TunnelIdentity -State $State)) { return $false }
  if ((Get-LoopbackPortOwners -Port $script:TunnelHealthPort) -notcontains [int]$State.tunnelPid) { return $false }
  return Test-HttpOk -Url "http://127.0.0.1:$($script:TunnelHealthPort)/readyz"
}

function Stop-VerifiedServiceProcesses {
  param([object]$State)
  if ($State -and (Test-TunnelIdentity -State $State)) {
    Stop-Process -Id ([int]$State.tunnelPid) -Force -ErrorAction SilentlyContinue
    Write-Host "Stopped verified OpenAI Tunnel PID $($State.tunnelPid)."
  } elseif ($State -and (Get-ProcessSafe -ProcessId $State.tunnelPid)) {
    Write-Warning "PID $($State.tunnelPid) did not match Tunnel identity; left running."
  }

  if ($State -and (Test-DevSpaceIdentity -State $State)) {
    Stop-Process -Id ([int]$State.devspacePid) -Force -ErrorAction SilentlyContinue
    Write-Host "Stopped verified DevSpace PID $($State.devspacePid)."
  } elseif ($State -and (Get-ProcessSafe -ProcessId $State.devspacePid)) {
    Write-Warning "PID $($State.devspacePid) did not match DevSpace identity; left running."
  }
}

function Remove-ServiceStateFiles {
  Remove-Item -LiteralPath $script:StatePath, $script:TunnelPidFile -Force -ErrorAction SilentlyContinue
}
