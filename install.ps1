<#
  Installs Brother Scan Key for the current user.
    - copies the app to %LOCALAPPDATA%\Programs\BrotherScanKey
    - finds Brother printers on the network (or uses -PrinterIp)
    - adds a firewall rule for UDP 54925 (asks for administrator once)
    - starts it now and at every logon (Startup folder)
#>
[CmdletBinding()]
param(
  [string[]]$PrinterIp,
  [string]$PcName,
  [string]$OutDir,
  [switch]$NoFirewall,
  [switch]$Quiet
)
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$dest = Join-Path $env:LOCALAPPDATA 'Programs\BrotherScanKey'
$cfgPath = Join-Path $env:APPDATA 'BrotherScanKey\config.json'
$ruleName = 'Brother Scan Key (UDP 54925)'

$lang = (Get-UICulture).TwoLetterISOLanguageName
$S = @{
  en = @{ Title = 'Brother Scan Key - installer'; Search = 'Searching for Brother printers on the network...'
          None = 'No Brother printer answered. Make sure it is on and on the same network.'
          AskIp = 'Printer IP address (empty: install anyway, printers are found later)'; Found = 'Found'; NoScanner = 'WARNING: Windows has no scanner for this printer yet. Add it in Settings > Bluetooth & devices > Printers & scanners and test it with the Windows Scan app.'
          Firewall = 'Adding firewall rule (Windows will ask for administrator permission)...'; FirewallFail = 'WARNING: firewall rule not added; the printer button may not reach this PC.'
          Done = 'Done. On the printer choose Scan > File (or Image/OCR/E-mail) and select'; Saved = 'Scans are saved in'; Tray = 'A scanner icon in the notification area shows it is running.' }
  es = @{ Title = 'Brother Scan Key - instalador'; Search = 'Buscando impresoras Brother en la red...'
          None = 'Ninguna impresora Brother respondió. Comprueba que está encendida y en la misma red.'
          AskIp = 'Dirección IP de la impresora (vacío: instalar igualmente, se buscarán más tarde)'; Found = 'Encontrada'; NoScanner = 'AVISO: Windows aún no tiene un escáner para esta impresora. Añádela en Configuración > Bluetooth y dispositivos > Impresoras y escáneres y pruébala con la app Escáner de Windows.'
          Firewall = 'Añadiendo regla del firewall (Windows pedirá permiso de administrador)...'; FirewallFail = 'AVISO: no se añadió la regla del firewall; el botón de la impresora puede no llegar a este PC.'
          Done = 'Listo. En la impresora elige Escanear > Archivo (o Imagen/OCR/E-mail) y selecciona'; Saved = 'Los escaneos se guardan en'; Tray = 'Un icono de escáner en el área de notificación indica que está funcionando.' }
  gl = @{ Title = 'Brother Scan Key - instalador'; Search = 'Buscando impresoras Brother na rede...'
          None = 'Ningunha impresora Brother respondeu. Comproba que está acesa e na mesma rede.'
          AskIp = 'Enderezo IP da impresora (baleiro: instalar igualmente, buscaranse máis tarde)'; Found = 'Atopada'; NoScanner = 'AVISO: Windows aínda non ten un escáner para esta impresora. Engádea en Configuración > Bluetooth e dispositivos > Impresoras e escáneres e próbaa coa app Escáner de Windows.'
          Firewall = 'Engadindo regra do firewall (Windows pedirá permiso de administrador)...'; FirewallFail = 'AVISO: non se engadiu a regra do firewall; o botón da impresora pode non chegar a este PC.'
          Done = 'Feito. Na impresora elixe Escanear > Arquivo (ou Imaxe/OCR/E-mail) e selecciona'; Saved = 'Os escaneos gárdanse en'; Tray = 'Unha icona de escáner na área de notificacións indica que está a funcionar.' }
}
$t = $S[$lang]; if (-not $t) { $t = $S.en }

Write-Host $t.Title -ForegroundColor Cyan

# stop a running copy
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
  Where-Object { $_.CommandLine -match 'BrotherScanKey\.ps1' } |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

# copy files
New-Item -ItemType Directory -Force $dest | Out-Null
Copy-Item -Force (Join-Path $here 'src\BrotherScanKey.ps1'), (Join-Path $here 'src\launch.vbs') $dest
Copy-Item -Force (Join-Path $here 'uninstall.ps1') $dest
Get-ChildItem $dest | Unblock-File

. (Join-Path $dest 'BrotherScanKey.ps1') -ConfigPath $cfgPath

# printers (a reinstall away from a printer's network keeps the ones already configured)
$existing = @((Get-Config).printers)
Write-Host $t.Search
$PrinterIp = @($PrinterIp | ForEach-Object { $_ -split '[,; ]+' } | Where-Object { $_ })
if ($PrinterIp) { $found = @($PrinterIp | ForEach-Object { Find-BrotherPrinters $_ }) }
else { $found = @(Find-BrotherPrinters) }
while ($found.Count -eq 0 -and @($existing).Count -eq 0) {
  Write-Host $t.None -ForegroundColor Yellow
  if ($Quiet) { break }
  $ip = Read-Host $t.AskIp
  if (-not $ip) { break }   # install anyway: printers are found when this PC joins their network
  $found = @(Find-BrotherPrinters $ip)
}
foreach ($p in $found) {
  Write-Host ("  {0}: Brother {1}  ({2})" -f $t.Found, $p.model, $p.ip) -ForegroundColor Green
  $w = Find-WiaDevice $p.ip $p.model
  if ($w) { Write-Host "     WIA: $($w.Name)" } else { Write-Host "     $($t.NoScanner)" -ForegroundColor Yellow }
}

# config (keeps user changes from a previous install)
$cfg = Get-Config
# merge: keep printers from a previous install that are switched off right now
$list = @($found)
foreach ($old in $cfg.printers) {
  # same MAC at another IP = that printer moved (DHCP), not a second one
  if (-not ($list | Where-Object { $_.ip -eq $old.ip -or (Test-SamePrinter $_ $old) })) { $list += $old }
}
$cfg.printers = $list
if ($PcName) { $cfg.pcName = $PcName.Substring(0, [Math]::Min(15, $PcName.Length)) }
if ($OutDir) { $cfg.outDir = $OutDir }
Save-Config $cfg

# firewall
if (-not $NoFirewall -and -not (Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue)) {
  Write-Host $t.Firewall
  $cmd = "New-NetFirewallRule -DisplayName '$ruleName' -Direction Inbound -Protocol UDP -LocalPort 54925 -RemoteAddress LocalSubnet -Action Allow -Profile Any | Out-Null"
  try { Start-Process powershell.exe -Verb RunAs -Wait -WindowStyle Hidden -ArgumentList '-NoProfile', '-Command', $cmd } catch { }
  if (-not (Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue)) { Write-Host $t.FirewallFail -ForegroundColor Yellow }
}

# autostart + start now
$lnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'Brother Scan Key.lnk'
$sh = New-Object -ComObject WScript.Shell
$sc = $sh.CreateShortcut($lnk)
$sc.TargetPath = "$env:windir\System32\wscript.exe"
$sc.Arguments = '"' + (Join-Path $dest 'launch.vbs') + '"'
$sc.IconLocation = "$env:windir\System32\wiaacmgr.exe,0"
$sc.Description = 'Brother Scan Key'
$sc.Save()
Start-Process "$env:windir\System32\wscript.exe" -ArgumentList ('"' + (Join-Path $dest 'launch.vbs') + '"')

Write-Host ''
Write-Host ("{0} '{1}'." -f $t.Done, $cfg.pcName) -ForegroundColor Cyan
Write-Host ("{0} {1}" -f $t.Saved, $cfg.outDir)
Write-Host $t.Tray

