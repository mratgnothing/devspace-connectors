$ErrorActionPreference = 'Stop'

$settingsPath = Join-Path $PSScriptRoot 'settings.json'
if (-not (Test-Path -LiteralPath $settingsPath)) {
    throw 'Missing settings.json. Copy settings.example.json to settings.json first.'
}
$settings = Get-Content -LiteralPath $settingsPath -Raw -Encoding UTF8 | ConvertFrom-Json

function Resolve-RelativeToConnector {
    param([string]$PathValue)
    if ([string]::IsNullOrWhiteSpace($PathValue)) { return '' }
    if ([IO.Path]::IsPathRooted($PathValue)) { return [IO.Path]::GetFullPath($PathValue) }
    return [IO.Path]::GetFullPath((Join-Path $PSScriptRoot $PathValue))
}

function Resolve-NodeExe {
    if (-not [string]::IsNullOrWhiteSpace($settings.nodePath)) {
        return [IO.Path]::GetFullPath($settings.nodePath)
    }
    $cmd = Get-Command node -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) { return $cmd.Source }
    throw 'Node.js was not found on PATH. Install Node.js >= 20.12 or set nodePath in settings.json.'
}

function Resolve-DevSpacePackageRoot {
    if (-not [string]::IsNullOrWhiteSpace($settings.packageRoot)) {
        return Resolve-RelativeToConnector $settings.packageRoot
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
    foreach ($candidate in @($settings.httpProxy, $env:DEVSPACE_HTTP_PROXY, $env:HTTPS_PROXY, $env:https_proxy, $env:HTTP_PROXY, $env:http_proxy)) {
        if (-not [string]::IsNullOrWhiteSpace($candidate)) {
            return $candidate.Trim().TrimEnd('/')
        }
    }
    return $null
}

$nodeExe = Resolve-NodeExe
$runtime = Resolve-RelativeToConnector ($(if ($settings.runtimeRoot) { $settings.runtimeRoot } else { '.\runtime' }))
$statePath = Join-Path $runtime 'process-state.json'
$secretPath = Join-Path $runtime 'private\owner-token.dpapi'
$serverPath = Join-Path $PSScriptRoot 'server.mjs'
$relayPath = Join-Path $PSScriptRoot 'relay-client.mjs'
$bridgeSecretPath = Join-Path $runtime 'private\bridge-token.dpapi'

function Read-ServiceState {
    $state = if (Test-Path -LiteralPath $statePath) {
        Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
    } else {
        [pscustomobject]@{ serverPid = 0; relayPid = 0 }
    }
    if (!$state.PSObject.Properties['serverPid']) { $state | Add-Member NoteProperty serverPid 0 }
    if (!$state.PSObject.Properties['relayPid']) { $state | Add-Member NoteProperty relayPid 0 }
    return $state
}

function Test-OwnedProcess([int]$ProcessId, [string]$ExpectedPath, [string]$ArgumentPath) {
    if ($ProcessId -le 0) { return $false }
    $p = Get-CimInstance Win32_Process -Filter "ProcessId=$ProcessId" -ErrorAction SilentlyContinue
    return [bool]($p -and $p.ExecutablePath -ieq $ExpectedPath -and $p.CommandLine -and $p.CommandLine.Contains($ArgumentPath))
}

function Read-EncryptedSecret([string]$Path) {
    $secure = (Get-Content -LiteralPath $Path -Raw).Trim() | ConvertTo-SecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

function Read-OwnerPassword {
    return Read-EncryptedSecret $secretPath
}

function Test-LocalHealth {
    try {
        $r = Invoke-RestMethod -Uri "http://127.0.0.1:$($settings.port)/healthz" -TimeoutSec 3
        return $r.ok -eq $true -and $r.name -eq 'devspace'
    } catch { return $false }
}
