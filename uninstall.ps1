# Removes Brother Scan Key for the current user. Scans and config are kept unless -Purge.
[CmdletBinding()]
param([switch]$Purge)
$ErrorActionPreference = 'Continue'
$dest = Join-Path $env:LOCALAPPDATA 'Programs\BrotherScanKey'
$ruleName = 'Brother Scan Key (UDP 54925)'

Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
  Where-Object { $_.CommandLine -match 'BrotherScanKey\.ps1' } |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

Remove-Item -Force -ErrorAction SilentlyContinue (Join-Path ([Environment]::GetFolderPath('Startup')) 'Brother Scan Key.lnk')
if ($Purge) { Remove-Item -Recurse -Force -ErrorAction SilentlyContinue (Join-Path $env:APPDATA 'BrotherScanKey') }

if (Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue) {
  try {
    Start-Process powershell.exe -Verb RunAs -Wait -WindowStyle Hidden -ArgumentList '-NoProfile', '-Command',
      "Remove-NetFirewallRule -DisplayName '$ruleName'"
  } catch { }
}

# remove the program folder last (this script may live in it)
Start-Process cmd.exe -WindowStyle Hidden -ArgumentList '/c', "timeout /t 2 >nul & rmdir /s /q `"$dest`""
Write-Host 'Brother Scan Key removed.'
