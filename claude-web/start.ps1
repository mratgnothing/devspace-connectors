param([switch]$LocalOnly)
. (Join-Path $PSScriptRoot 'common.ps1')

if ($settings.requireAdmin -eq $true) {
    . (Join-Path $PSScriptRoot 'admin.ps1')
    Invoke-AdminRelaunch -ScriptPath $PSCommandPath -LocalOnly:$LocalOnly
}

$packageRoot = Resolve-DevSpacePackageRoot

New-Item -ItemType Directory -Path $runtime, (Join-Path $runtime 'logs'), (Join-Path $runtime 'private'), (Join-Path $runtime 'state'), (Join-Path $runtime 'config'), (Join-Path $runtime 'worktrees') -Force | Out-Null

# Apply ACL lock once per user SID to protect private secrets and OAuth DB.
$currentSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$aclMarker = Join-Path $runtime '.acl-locked.marker'
$aclReady = $false
if (Test-Path -LiteralPath $aclMarker) {
    try { $aclReady = ((Get-Content -LiteralPath $aclMarker -Raw).Trim() -eq $currentSid) } catch { $aclReady = $false }
}
if (-not $aclReady) {
    & "$env:SystemRoot\System32\icacls.exe" $runtime /grant:r ("*${currentSid}:(OI)(CI)F") '*S-1-5-18:(OI)(CI)F' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Cannot protect connector runtime directory.' }
    & "$env:SystemRoot\System32\icacls.exe" $runtime /inheritance:r | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Cannot remove inherited runtime permissions.' }
    [IO.File]::WriteAllText($aclMarker, $currentSid)
}

if (!(Test-Path -LiteralPath $secretPath)) {
    $bytes = New-Object byte[] 32
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    $password = [Convert]::ToBase64String($bytes)
    $password | ConvertTo-SecureString -AsPlainText -Force | ConvertFrom-SecureString | Set-Content -LiteralPath $secretPath -Encoding ASCII
    $password = $null
    [Array]::Clear($bytes, 0, $bytes.Length)
}

$state = Read-ServiceState
if (!(Test-OwnedProcess $state.serverPid $nodeExe $serverPath)) {
    $tcpCheck = New-Object Net.Sockets.TcpClient
    $portBusy = $false
    try {
        $t = $tcpCheck.ConnectAsync('127.0.0.1', [int]$settings.port)
        $portBusy = ($t.Wait(200) -and $tcpCheck.Connected)
    } catch { $portBusy = $false } finally { $tcpCheck.Dispose() }
    if ($portBusy) { throw "Port $($settings.port) belongs to an unverified process; no process was stopped." }

    Get-ChildItem Env: | Where-Object { $_.Name -like 'DEVSPACE_*' } | ForEach-Object { Remove-Item -LiteralPath ("Env:" + $_.Name) }
    $env:HOST = '127.0.0.1'
    $env:PORT = [string]$settings.port
    if (-not [string]::IsNullOrWhiteSpace($settings.gitBinDir)) {
        $env:Path = "$($settings.gitBinDir);" + $env:Path
    }
    $env:CLAUDE_DEVSPACE_PACKAGE_ROOT = $packageRoot
    $env:DEVSPACE_CONFIG_DIR = Join-Path $runtime 'config'
    $env:DEVSPACE_PUBLIC_BASE_URL = $settings.publicBaseUrl
    $env:DEVSPACE_ALLOWED_ROOTS = $settings.allowedRoots -join ','
    $env:DEVSPACE_OAUTH_ALLOWED_REDIRECT_HOSTS = 'claude.ai,localhost,127.0.0.1'
    $env:DEVSPACE_OAUTH_OWNER_TOKEN = Read-OwnerPassword
    $env:DEVSPACE_STATE_DIR = Join-Path $runtime 'state'
    $env:DEVSPACE_WORKTREE_ROOT = Join-Path $runtime 'worktrees'
    $env:DEVSPACE_TOOL_MODE = 'minimal'
    $env:DEVSPACE_WIDGETS = 'off'
    $env:DEVSPACE_LOG_LEVEL = 'warn'
    $env:DEVSPACE_LOG_REQUESTS = '0'
    $env:DEVSPACE_LOG_TOOL_CALLS = '0'
    $env:DEVSPACE_LOG_SHELL_COMMANDS = '0'
    try {
        $p = Start-Process -FilePath $nodeExe -ArgumentList ('"' + $serverPath + '"') -WorkingDirectory $PSScriptRoot -WindowStyle Hidden -PassThru -RedirectStandardOutput (Join-Path $runtime 'logs\server.out.log') -RedirectStandardError (Join-Path $runtime 'logs\server.err.log')
        $state.serverPid = $p.Id
        $state | ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding UTF8
    } finally {
        Remove-Item Env:DEVSPACE_OAUTH_OWNER_TOKEN -ErrorAction SilentlyContinue
    }
}

for ($i = 0; $i -lt 30 -and !(Test-LocalHealth); $i++) { Start-Sleep -Milliseconds 250 }
if (!(Test-LocalHealth)) { throw 'OAuth DevSpace did not become healthy; inspect the runtime server log.' }

if (!$LocalOnly) {
    if (!$settings.bridgeUrl) { throw 'HTTPS bridge URL has not been configured yet. Run deploy.ps1 first.' }
    if (!(Test-Path -LiteralPath $bridgeSecretPath)) { throw 'Bridge credential is missing. Run deploy.ps1 first.' }
    if (!(Test-OwnedProcess $state.relayPid $nodeExe $relayPath)) {
        $env:CLAUDE_BRIDGE_TOKEN = Read-EncryptedSecret $bridgeSecretPath
        $env:CLAUDE_BRIDGE_URL = $settings.bridgeUrl
        try {
            $p = Start-Process -FilePath $nodeExe -ArgumentList ('"' + $relayPath + '"') -WorkingDirectory $PSScriptRoot -WindowStyle Hidden -PassThru -RedirectStandardOutput (Join-Path $runtime 'logs\relay.out.log') -RedirectStandardError (Join-Path $runtime 'logs\relay.err.log')
            $state.relayPid = $p.Id
            $state | ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding UTF8
        } finally {
            Remove-Item Env:CLAUDE_BRIDGE_TOKEN -ErrorAction SilentlyContinue
        }
    }
}

[pscustomobject]@{
    localHealthy = Test-LocalHealth
    oauthEnabled = $true
    serverPid = $state.serverPid
    relayPid = $state.relayPid
    bridgeProcessStarted = !$LocalOnly
    mcpUrl = "$($settings.publicBaseUrl.TrimEnd('/'))/mcp"
} | ConvertTo-Json -Compress
