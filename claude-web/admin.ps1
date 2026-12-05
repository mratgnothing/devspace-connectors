function Invoke-AdminRelaunch([string]$ScriptPath, [switch]$LocalOnly) {
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { return }
    $arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $ScriptPath + '"'
    if ($LocalOnly) { $arguments += ' -LocalOnly' }
    try {
        $child = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList $arguments -Verb RunAs -Wait -PassThru
    } catch {
        throw "Administrator approval was cancelled or elevation failed. DevSpace was not changed. $($_.Exception.Message)"
    }
    exit $child.ExitCode
}
