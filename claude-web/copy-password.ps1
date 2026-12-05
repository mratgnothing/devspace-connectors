. (Join-Path $PSScriptRoot 'common.ps1')
Set-Clipboard -Value (Read-OwnerPassword)
Write-Output 'OAuth owner password copied to clipboard. Paste it only into your DevSpace authorization page.'
