<#
  Brother Scan Key for Windows
  Makes the "Scan to PC" / "Scan to File" button of networked Brother printers work
  without Brother's (x86/x64-only) drivers, e.g. on Windows on ARM.

  - Registers this PC on the printer(s) via SNMP, like Brother's BrNetSti.dll does.
  - Listens on UDP 54925 for the button event and acknowledges it.
  - Scans via Brother's native TCP 54921 protocol (supporting the printer's "Next Page? Yes/No"
    multi-page flatbed prompt), falling back to WIA (in-box WSD/eSCL driver), and saves JPEG or PDF.

  Usage:
    BrotherScanKey.ps1               tray app (normal mode, started at logon)
    BrotherScanKey.ps1 -Console      same, logging to the console, no tray icon
    BrotherScanKey.ps1 -Discover     list Brother printers found on the network
    . BrotherScanKey.ps1             dot-source to use the functions (installer)
  See docs/PROTOCOL.md for the protocol.
#>
[CmdletBinding()]
param(
  [string]$ConfigPath = (Join-Path $env:APPDATA 'BrotherScanKey\config.json'),
  [switch]$Console,
  [switch]$Discover,
  # internal: scan worker process
  [switch]$ScanWorker,
  [string]$PrinterIp,
  [string]$Model,
  [string]$Out,
  [int]$Dpi = 300,
  [int]$Color = 1,
  [string]$Format = 'pdf',
  [string]$Source = 'auto',
  [string]$Protocol = 'auto'
)
Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'

$script:SKeyPort = 54925
$script:ScanTcpPort = 54921
$script:SKeyOid = '1.3.6.1.4.1.2435.2.3.9.2.11.1.1.0'
$script:ModelOid = '1.3.6.1.2.1.25.3.2.1.3.1'   # hrDeviceDescr, e.g. "Brother DCP-J132W"
$script:MacOid = '1.3.6.1.2.1.2.2.1.6.1'        # ifPhysAddress.1
$script:AppDir = Split-Path -Parent $ConfigPath
$script:LogPath = Join-Path $script:AppDir 'BrotherScanKey.log'

# ---------------------------------------------------------------- strings
$script:Lang = (Get-UICulture).TwoLetterISOLanguageName
$script:Strings = @{
  en = @{ Scanning = 'Scanning...'; Saved = 'Scan saved'; Failed = 'Scan failed'; OpenFolder = 'Open scans folder'
          Register = 'Register again / find printers'; Exit = 'Exit'; Registered = 'Registered on'; NotRegistered = 'No printer reachable'
          NewPrinter = 'New printer added' }
  es = @{ Scanning = 'Escaneando...'; Saved = 'Escaneo guardado'; Failed = 'Error al escanear'; OpenFolder = 'Abrir carpeta de escaneos'
          Register = 'Registrar de nuevo / buscar impresoras'; Exit = 'Salir'; Registered = 'Registrado en'; NotRegistered = 'Ninguna impresora accesible'
          NewPrinter = 'Nueva impresora añadida' }
  gl = @{ Scanning = 'Escaneando...'; Saved = 'Escaneo gardado'; Failed = 'Erro ao escanear'; OpenFolder = 'Abrir cartafol de escaneos'
          Register = 'Rexistrar de novo / buscar impresoras'; Exit = 'Saír'; Registered = 'Rexistrado en'; NotRegistered = 'Ningunha impresora accesible'
          NewPrinter = 'Nova impresora engadida' }
}
function T([string]$Key) {
  $t = $script:Strings[$script:Lang]; if (-not $t) { $t = $script:Strings.en }
  return $t[$Key]
}

function Write-Log([string]$Text) {
  $line = '{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $Text
  if ($Console) { Write-Host $line }
  try {
    if (-not (Test-Path $script:AppDir)) { New-Item -ItemType Directory -Force $script:AppDir | Out-Null }
    if ((Test-Path $script:LogPath) -and (Get-Item $script:LogPath).Length -gt 1MB) {
      Move-Item -Force $script:LogPath "$script:LogPath.old"
    }
    Add-Content -Path $script:LogPath -Value $line -Encoding UTF8
  } catch { }
}

# ---------------------------------------------------------------- config
function Get-DefaultConfig {
  [pscustomobject]@{
    pcName           = $env:COMPUTERNAME.Substring(0, [Math]::Min(15, $env:COMPUTERNAME.Length))
    outDir           = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'Scans'
    registerEverySec = 300
    protocol         = 'auto'
    printers         = @()
    # APPNUM sent by the printer -> what to do. open: file | folder | none
    functions        = [pscustomobject]@{
      '1' = [pscustomobject]@{ func = 'IMAGE'; format = 'jpg'; color = $true;  dpi = 300; open = 'file' }
      '2' = [pscustomobject]@{ func = 'EMAIL'; format = 'pdf'; color = $true;  dpi = 200; open = 'folder' }
      '3' = [pscustomobject]@{ func = 'OCR';   format = 'pdf'; color = $false; dpi = 300; open = 'file' }
      '4' = [pscustomobject]@{ func = 'FILE';  format = 'pdf'; color = $true;  dpi = 300; open = 'folder' }
    }
  }
}

function Get-Config {
  $cfg = Get-DefaultConfig
  if (Test-Path $ConfigPath) {
    $user = Get-Content -Raw -Encoding UTF8 $ConfigPath | ConvertFrom-Json
    foreach ($p in $user.PSObject.Properties) {
      if ($cfg.PSObject.Properties[$p.Name]) { $cfg.($p.Name) = $p.Value } else { $cfg | Add-Member $p.Name $p.Value }
    }
  }
  $cfg.printers = @($cfg.printers)
  return $cfg
}

function Save-Config($Cfg) {
  if (-not (Test-Path $script:AppDir)) { New-Item -ItemType Directory -Force $script:AppDir | Out-Null }
  $Cfg | ConvertTo-Json -Depth 6 | Set-Content -Encoding UTF8 $ConfigPath
}

# ---------------------------------------------------------------- BER / SNMPv1
function Join-Bytes {
  $ms = New-Object IO.MemoryStream
  foreach ($p in $args) { $b = [byte[]]$p; $ms.Write($b, 0, $b.Length) }
  return , $ms.ToArray()
}
function New-Tlv([int]$Tag, [byte[]]$Value) {
  $n = $Value.Length
  if ($n -lt 0x80) { $len = [byte[]]@($n) }
  else {
    $l = New-Object System.Collections.Generic.List[byte]
    while ($n -gt 0) { $l.Insert(0, [byte]($n -band 0xff)); $n = $n -shr 8 }
    $l.Insert(0, [byte](0x80 -bor $l.Count)); $len = $l.ToArray()
  }
  $r = Join-Bytes ([byte[]]@($Tag)) $len $Value
  return , $r
}
function New-BerInt([long]$N) {
  $b = New-Object System.Collections.Generic.List[byte]
  do { $b.Insert(0, [byte]($N -band 0xff)); $N = $N -shr 8 } while ($N -gt 0)
  if ($b[0] -band 0x80) { $b.Insert(0, 0) }
  $r = New-Tlv 0x02 $b.ToArray(); return , $r
}
function New-BerOid([string]$Oid) {
  $p = [long[]]($Oid.Split('.'))
  $b = New-Object System.Collections.Generic.List[byte]
  $b.Add([byte](40 * $p[0] + $p[1]))
  for ($i = 2; $i -lt $p.Count; $i++) {
    $v = $p[$i]; $g = New-Object System.Collections.Generic.List[byte]
    do { $g.Insert(0, [byte]($v -band 0x7f)); $v = $v -shr 7 } while ($v -gt 0)
    for ($j = 0; $j -lt $g.Count - 1; $j++) { $g[$j] = [byte]($g[$j] -bor 0x80) }
    $b.AddRange($g)
  }
  $r = New-Tlv 0x06 $b.ToArray(); return , $r
}
# PduTag 0xA0 = GetRequest, 0xA3 = SetRequest. $Value $null -> NULL (for Get)
function New-SnmpMessage([int]$PduTag, [int]$ReqId, [string]$Community, [string]$Oid, [string]$Value) {
  if ($null -eq $Value -or $Value -eq '') { $val = [byte[]](0x05, 0x00) }
  else { $val = New-Tlv 0x04 ([Text.Encoding]::UTF8.GetBytes($Value)) }
  $vb = New-Tlv 0x30 (New-Tlv 0x30 (Join-Bytes (New-BerOid $Oid) $val))
  $pdu = New-Tlv $PduTag (Join-Bytes (New-BerInt $ReqId) (New-BerInt 0) (New-BerInt 0) $vb)
  $r = New-Tlv 0x30 (Join-Bytes (New-BerInt 0) (New-Tlv 0x04 ([Text.Encoding]::ASCII.GetBytes($Community))) $pdu)
  return , $r
}
function Read-Ber([byte[]]$B, [int]$Pos, [int]$End) {
  $nodes = New-Object System.Collections.Generic.List[object]
  while ($Pos + 1 -lt $End) {
    $tag = [int]$B[$Pos]; $len = [int]$B[$Pos + 1]; $p = $Pos + 2
    if ($len -band 0x80) {
      $n = $len -band 0x7f; $len = 0
      for ($i = 0; $i -lt $n; $i++) { $len = ($len -shl 8) -bor $B[$p + $i] }
      $p += $n
    }
    $node = @{ Tag = $tag; Start = $p; Len = $len; Children = $null }
    if ($tag -eq 0x30 -or ($tag -ge 0xA0 -and $tag -le 0xA7)) { $node.Children = Read-Ber $B $p ($p + $len) }
    $nodes.Add($node); $Pos = $p + $len
  }
  return , $nodes
}
function ConvertFrom-BerInt([byte[]]$B, $Node) {
  $v = 0L; for ($i = 0; $i -lt $Node.Len; $i++) { $v = ($v -shl 8) -bor $B[$Node.Start + $i] }; return $v
}
# -> @{ ReqId; Error; Value(string) } or $null
function Read-SnmpResponse([byte[]]$B) {
  try {
    $msg = (Read-Ber $B 0 $B.Length)[0]
    $pdu = $msg.Children[2]
    if ($pdu.Tag -ne 0xA2) { return $null }
    $vb = $pdu.Children[3].Children[0].Children[1]
    $val = ''; $raw = New-Object byte[] 0
    if ($vb.Tag -eq 0x04) {
      $val = [Text.Encoding]::UTF8.GetString($B, $vb.Start, $vb.Len)
      $raw = New-Object byte[] $vb.Len; [Array]::Copy($B, $vb.Start, $raw, 0, $vb.Len)
    }
    return @{ ReqId = (ConvertFrom-BerInt $B $pdu.Children[0]); Error = (ConvertFrom-BerInt $B $pdu.Children[1]); Value = $val; Raw = $raw }
  } catch { return $null }
}

$script:ReqId = Get-Random -Minimum 1000 -Maximum 0x3fffffff

# ---------------------------------------------------------------- discovery
function Get-BroadcastAddresses {
  $list = @('255.255.255.255')
  foreach ($a in Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue) {
    if ($a.IPAddress -like '127.*' -or $a.IPAddress -like '169.254.*') { continue }
    $ip = [Net.IPAddress]::Parse($a.IPAddress).GetAddressBytes()
    $bits = [int]$a.PrefixLength
    $bc = New-Object byte[] 4
    for ($i = 0; $i -lt 4; $i++) {
      $m = [Math]::Max(0, [Math]::Min(8, $bits - 8 * $i))
      $mask = (0xff -shl (8 - $m)) -band 0xff
      $bc[$i] = [byte](($ip[$i] -band $mask) -bor ((-bnot $mask) -band 0xff))
    }
    $list += ([Net.IPAddress]$bc).ToString()
  }
  return $list | Select-Object -Unique
}

# Returns @(@{ ip; model; mac }) for every Brother device answering; $Target limits to one host.
function Find-BrotherPrinters([string]$Target, [int]$TimeoutMs = 2000) {
  $u = New-Object Net.Sockets.UdpClient(0)
  $u.EnableBroadcast = $true
  $u.Client.ReceiveTimeout = 200
  $req = New-SnmpMessage 0xA0 1 'public' $script:ModelOid $null
  $targets = if ($Target) { @($Target) } else { Get-BroadcastAddresses }
  foreach ($t in $targets) { try { [void]$u.Send($req, $req.Length, $t, 161) } catch { } }
  $models = @{}; $macs = @{}
  $deadline = (Get-Date).AddMilliseconds($TimeoutMs)
  while ((Get-Date) -lt $deadline) {
    try {
      $ep = New-Object Net.IPEndPoint([Net.IPAddress]::Any, 0)
      $data = $u.Receive([ref]$ep)
      $ip = $ep.Address.ToString()
      $r = Read-SnmpResponse $data
      if (-not $r) { continue }
      if ($r.ReqId -eq 1 -and $r.Value -match 'Brother' -and -not $models.ContainsKey($ip)) {
        $models[$ip] = $r.Value.Trim()
        # MAC (ifPhysAddress.1) identifies the printer across IP changes and networks
        $q = New-SnmpMessage 0xA0 2 'public' $script:MacOid $null
        [void]$u.Send($q, $q.Length, $ip, 161)
        $min = (Get-Date).AddMilliseconds(500)
        if ($deadline -lt $min) { $deadline = $min }
      } elseif ($r.ReqId -eq 2 -and $r.Raw.Length -eq 6) {
        $macs[$ip] = ($r.Raw | ForEach-Object { '{0:x2}' -f $_ }) -join ''
      }
    } catch [Net.Sockets.SocketException] { }
  }
  $u.Close()
  return @($models.GetEnumerator() | Sort-Object Name | ForEach-Object {
      [pscustomobject]@{ ip = $_.Name; model = ($_.Value -replace '^Brother\s+', ''); mac = [string]$macs[$_.Name] } })
}

# Same physical printer? MAC when both known, else model.
function Test-SamePrinter($A, $B) {
  $ma = if ($A.PSObject.Properties['mac']) { [string]$A.mac } else { '' }
  $mb = if ($B.PSObject.Properties['mac']) { [string]$B.mac } else { '' }
  if ($ma -and $mb) { return $ma -eq $mb }
  return $A.model -eq $B.model
}

# Changes when the PC joins another network (local IPv4 addresses + gateways).
function Get-NetworkSignature {
  $parts = foreach ($n in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
    if ($n.OperationalStatus -ne 'Up' -or $n.NetworkInterfaceType -eq 'Loopback') { continue }
    $ipp = $n.GetIPProperties()
    foreach ($a in $ipp.UnicastAddresses) {
      if ($a.Address.AddressFamily -eq 'InterNetwork' -and -not $a.Address.ToString().StartsWith('169.254.')) { $a.Address.ToString() }
    }
    foreach ($g in $ipp.GatewayAddresses) { if ($g.Address.AddressFamily -eq 'InterNetwork') { 'gw' + $g.Address } }
  }
  return (@($parts) | Sort-Object) -join ' '
}

function Get-LocalIpFor([string]$Ip) {
  $u = New-Object Net.Sockets.UdpClient
  try { $u.Connect($Ip, 9); return $u.Client.LocalEndPoint.Address.ToString() } catch { return $null } finally { $u.Close() }
}

# ---------------------------------------------------------------- registration
# Sends one SNMP Set per function to each printer (all at once, one 2 s wait).
# Returns @{ <index in $Printers> = number of accepted functions }.
function Register-OnPrinters($Cfg, $Printers) {
  $u = New-Object Net.Sockets.UdpClient(0)
  $u.Client.ReceiveTimeout = 200
  $owner = @{}; $ok = @{}; $sent = 0
  for ($i = 0; $i -lt $Printers.Count; $i++) {
    $ok[$i] = 0
    $myIp = Get-LocalIpFor $Printers[$i].ip
    if (-not $myIp) { continue }
    foreach ($p in $Cfg.functions.PSObject.Properties) {
      $text = 'TYPE=BR;BUTTON=SCAN;USER="{0}";FUNC={1};HOST={2}:{3};APPNUM={4};DURATION=360;CC=1;' -f `
        $Cfg.pcName, $p.Value.func, $myIp, $script:SKeyPort, $p.Name
      $script:ReqId++
      $owner[[long]$script:ReqId] = $i
      $m = New-SnmpMessage 0xA3 $script:ReqId 'internal' $script:SKeyOid $text
      try { [void]$u.Send($m, $m.Length, $Printers[$i].ip, 161); $sent++ } catch { }
    }
  }
  $got = 0
  $deadline = (Get-Date).AddMilliseconds(2000)
  while ($sent -gt 0 -and $got -lt $sent -and (Get-Date) -lt $deadline) {
    try {
      $ep = New-Object Net.IPEndPoint([Net.IPAddress]::Any, 0)
      $r = Read-SnmpResponse ($u.Receive([ref]$ep))
      if ($r -and $owner.ContainsKey([long]$r.ReqId)) {
        $got++
        if ($r.Error -eq 0) { $ok[$owner[[long]$r.ReqId]]++ }
      }
    } catch [Net.Sockets.SocketException] { }
  }
  $u.Close()
  return $ok
}

# Registers on every configured printer.
#  -Discover: also look for Brother printers on the current network and add new ones.
#  A configured printer that does not answer is looked up again (same MAC at a new IP).
# Returns @{ State = @{ "model (ip)" = n }; Added = @(printers) }
$script:LastDiscovery = [DateTime]::MinValue
function Register-All($Cfg, [bool]$Discover) {
  $printers = @($Cfg.printers)
  $found = $null
  $added = @()
  $changed = $false
  if ($Discover) { $found = @(Find-BrotherPrinters); $script:LastDiscovery = Get-Date }

  $ok = Register-OnPrinters $Cfg $printers
  $missing = @(0..($printers.Count - 1) | Where-Object { $printers.Count -gt 0 -and $ok[$_] -eq 0 })
  # unreachable printers: maybe their IP changed; rediscover at most every 30 min unless forced
  if ($missing.Count -and $null -eq $found -and ((Get-Date) - $script:LastDiscovery).TotalMinutes -ge 30) {
    $found = @(Find-BrotherPrinters); $script:LastDiscovery = Get-Date
  }
  if ($null -ne $found) {
    $retry = @()
    foreach ($i in $missing) {
      $pr = $printers[$i]
      $moved = $found | Where-Object { $_.ip -ne $pr.ip -and $_.mac -and (Test-SamePrinter $pr $_) } | Select-Object -First 1
      if ($moved -and -not ($printers | Where-Object { $_.ip -eq $moved.ip })) {
        Write-Log "printer $($pr.model) moved $($pr.ip) -> $($moved.ip)"
        $pr.ip = $moved.ip; $changed = $true; $retry += $i
      }
    }
    foreach ($f in $found) {
      $known = $printers | Where-Object { $_.ip -eq $f.ip -or ($f.mac -and (Test-SamePrinter $_ $f)) } | Select-Object -First 1
      if ($known) {
        if ($f.mac -and -not ($known.PSObject.Properties['mac'] -and $known.mac)) {
          $known | Add-Member -Force mac $f.mac; $changed = $true
        }
      } else {
        Write-Log "new printer $($f.model) ($($f.ip))"
        $printers += $f; $added += $f; $retry += ($printers.Count - 1); $changed = $true
      }
    }
    if ($retry.Count) {
      $ok2 = Register-OnPrinters $Cfg @($retry | ForEach-Object { $printers[$_] })
      for ($k = 0; $k -lt $retry.Count; $k++) { $ok[$retry[$k]] = $ok2[$k] }
    }
  }
  if ($changed) { $Cfg.printers = $printers; Save-Config $Cfg }
  $state = [ordered]@{}
  for ($i = 0; $i -lt $printers.Count; $i++) { $state["$($printers[$i].model) ($($printers[$i].ip))"] = $ok[$i] }
  return @{ State = $state; Added = $added }
}

# ---------------------------------------------------------------- WIA scanning
$script:WiaJpeg = '{B96B3CAE-0728-11D3-9D7B-0000F81EF32E}'
$script:CatFeeder = '{FE131934-F84C-42AD-8DA4-6129CDDD7288}'
$script:CatFlatbed = '{FB607B1F-43F3-488B-855B-FB703EC342A6}'

function Get-WiaProp($Props, [int]$Id) {
  foreach ($p in $Props) { if ($p.PropertyID -eq $Id) { return $p } }
  return $null
}
function Set-WiaProp($Props, [int]$Id, $Value) {
  $p = Get-WiaProp $Props $Id
  if ($p) { try { $p.Value = $Value } catch { } }
}

# IPv4 addresses Windows knows for a scanner device node (WSD exposes them; eSCL may not)
function Get-ScannerIps([string]$FriendlyName) {
  $ips = @()
  foreach ($d in Get-PnpDevice -Class Image -ErrorAction SilentlyContinue | Where-Object { $_.FriendlyName -eq $FriendlyName }) {
    foreach ($p in Get-PnpDeviceProperty -InstanceId $d.InstanceId -ErrorAction SilentlyContinue) {
      foreach ($m in [regex]::Matches("$($p.Data)", '\b\d{1,3}(\.\d{1,3}){3}\b')) { $ips += $m.Value }
    }
  }
  return $ips | Select-Object -Unique
}

# WIA scanners that may belong to a printer, best match first:
# same IP, then same model name, then (if nothing else) the only Brother scanner.
function Find-WiaDevices([string]$Ip, [string]$Model) {
  $dm = New-Object -ComObject WIA.DeviceManager
  $scanners = @()
  foreach ($di in $dm.DeviceInfos) {
    if ($di.Type -eq 1) { $scanners += [pscustomobject]@{ Info = $di; Name = [string](Get-WiaProp $di.Properties 7).Value } }
  }
  $byIp = @(); $byModel = @()
  foreach ($s in $scanners) {
    $sameModel = $Model -and $s.Name -like "*$Model*"
    if ($Ip -and (Get-ScannerIps $s.Name) -contains $Ip) {
      # same IP but another model = a printer on another network with the same address
      if (-not $Model -or $sameModel) { $byIp += $s }
    } elseif ($sameModel) { $byModel += $s }
  }
  $list = @($byIp + $byModel)
  if ($list.Count -eq 0) {
    $b = @($scanners | Where-Object { $_.Name -match 'Brother' })
    if ($b.Count -eq 1) { $list = $b }
  }
  return , $list
}
function Find-WiaDevice([string]$Ip, [string]$Model) {
  $l = Find-WiaDevices $Ip $Model
  if ($l.Count) { return $l[0] } else { return $null }
}

function Save-WiaImageAsJpeg($Img, [string]$Path) {
  if (Test-Path $Path) { Remove-Item $Path }
  if ($Img.FormatID -eq $script:WiaJpeg) { $Img.SaveFile($Path); return }
  Add-Type -AssemblyName System.Drawing
  $ms = New-Object IO.MemoryStream(, [byte[]]$Img.FileData.BinaryData)
  $bmp = [Drawing.Image]::FromStream($ms)
  try {
    $enc = [Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' }
    $ep = New-Object Drawing.Imaging.EncoderParameters(1)
    $ep.Param[0] = New-Object Drawing.Imaging.EncoderParameter([Drawing.Imaging.Encoder]::Quality, [long]88)
    $bmp.Save($Path, $enc, $ep)
  } finally { $bmp.Dispose(); $ms.Dispose() }
}

function Set-ScanItemProps($Item, [int]$Dpi, [bool]$Color) {
  $pr = $Item.Properties
  Set-WiaProp $pr 6146 $(if ($Color) { 1 } else { 2 })   # WIA_IPS_CUR_INTENT
  Set-WiaProp $pr 4103 $(if ($Color) { 3 } else { 2 })   # WIA_IPA_DATATYPE
  Set-WiaProp $pr 6147 $Dpi; Set-WiaProp $pr 6148 $Dpi  # resolution
  foreach ($id in 6151, 6152) { $p = Get-WiaProp $pr $id; if ($p) { try { $p.Value = $p.SubTypeMax } catch { } } }
}

# Scans all pages (feeder if loaded, else flatbed). Returns list of JPEG paths.
function Invoke-WiaScan([string]$Ip, [string]$Model, [string]$BasePath, [int]$Dpi, [bool]$Color, [string]$Source) {
  $cands = Find-WiaDevices $Ip $Model
  if ($cands.Count -eq 0) { throw "No WIA scanner found for $Model ($Ip). Add the printer in Windows Settings > Printers & scanners." }
  # offline scanners (e.g. same model at the other site) fail to connect: try each, a few rounds
  $dev = $null
  for ($i = 0; $i -lt 4 -and -not $dev; $i++) {
    foreach ($s in $cands) { try { $dev = $s.Info.Connect(); break } catch { } }
    if (-not $dev) { Start-Sleep 2 }
  }
  if (-not $dev) { throw "Cannot connect to scanner $(($cands | ForEach-Object { $_.Name }) -join ' / ')" }

  $flatbed = $null; $feeder = $null; $other = $null
  foreach ($it in $dev.Items) {
    $cat = Get-WiaProp $it.Properties 4125   # WIA_IPA_ITEM_CATEGORY
    $c = if ($cat) { [string]$cat.Value } else { '' }
    if ($c -eq $script:CatFeeder) { $feeder = $it }
    elseif ($c -eq $script:CatFlatbed) { $flatbed = $it }
    elseif (-not $other) { $other = $it }
  }
  if (-not $flatbed) { $flatbed = $other }
  # WIA1-style view (no item categories): feeder is chosen with device property 3088
  if (-not $feeder -and $Source -ne 'flatbed') {
    $caps = Get-WiaProp $dev.Properties 3086     # WIA_DPS_DOCUMENT_HANDLING_CAPABILITIES
    $stat = Get-WiaProp $dev.Properties 3087     # WIA_DPS_DOCUMENT_HANDLING_STATUS
    if ($caps -and ($caps.Value -band 1) -and $stat -and ($stat.Value -band 1)) {
      Set-WiaProp $dev.Properties 3088 1         # FEEDER
      Set-WiaProp $dev.Properties 3096 1         # WIA_DPS_PAGES: one per transfer
      $feeder = $flatbed
    }
  }
  $pages = New-Object System.Collections.Generic.List[string]
  if ($feeder -and $Source -ne 'flatbed') {
    Set-ScanItemProps $feeder $Dpi $Color
    while ($pages.Count -lt 200) {
      try { $img = $feeder.Transfer($script:WiaJpeg) }
      catch {
        $h = $_.Exception.HResult
        if (($h -band 0xffffffff) -eq 0x80210003 -or ($_.Exception.Message -match '0x80210003')) { break }  # paper empty
        throw
      }
      $p = '{0}_p{1}.jpg' -f $BasePath, ($pages.Count + 1)
      Save-WiaImageAsJpeg $img $p; $pages.Add($p)
    }
  }
  if ($pages.Count -eq 0) {
    if (-not $flatbed) { throw 'Scanner has no flatbed and the feeder is empty' }
    $sel = Get-WiaProp $dev.Properties 3088
    if ($sel -and $sel.Value -ne 2) { Set-WiaProp $dev.Properties 3088 2 }   # FLATBED
    Set-ScanItemProps $flatbed $Dpi $Color
    try { $img = $flatbed.Transfer($script:WiaJpeg) } catch { $img = $flatbed.Transfer() }
    $p = '{0}_p1.jpg' -f $BasePath
    Save-WiaImageAsJpeg $img $p; $pages.Add($p)
  }
  return , $pages
}

# ---------------------------------------------------------------- Brother TCP 54921 scanning
function Read-TcpExact($Stream, [int]$Count) {
  $b = New-Object byte[] $Count
  $off = 0
  while ($off -lt $Count) {
    $n = $Stream.Read($b, $off, $Count - $off)
    if ($n -le 0) { throw "TCP 54921 unexpected EOF at $off/$Count" }
    $off += $n
  }
  return , $b
}

function Read-TcpLine($Stream, [int]$MaxLen = 256) {
  $ms = New-Object IO.MemoryStream
  while ($ms.Length -lt $MaxLen) {
    $b = $Stream.ReadByte()
    if ($b -lt 0) { break }
    $ms.WriteByte([byte]$b)
    if ($b -eq 0x0A) { break }
  }
  return [Text.Encoding]::ASCII.GetString($ms.ToArray()).Trim()
}

# Scans one or more pages over Brother's native TCP 54921 protocol.
# Keeps the TCP session open after each 0x82 (Page End) so the printer displays its
# native "Next Page? Yes / No" prompt on the LCD and finishes cleanly when 0x80 arrives.
function Invoke-BrotherTcpScan([string]$Ip, [string]$BasePath, [int]$Dpi, [bool]$Color) {
  $mode = if ($Color) { 'CGRAY' } else { 'GRAY64' }
  $client = $null
  for ($attempt = 1; $attempt -le 3 -and -not $client; $attempt++) {
    $c = New-Object Net.Sockets.TcpClient
    try {
      $ar = $c.BeginConnect($Ip, $script:ScanTcpPort, $null, $null)
      if (-not $ar.AsyncWaitHandle.WaitOne(5000)) { throw "TCP 54921 connect timeout ($Ip)" }
      $c.EndConnect($ar)
      $s = $c.GetStream()
      $s.ReadTimeout = 10000
      $banner = Read-TcpLine $s
      if ($banner -like '+OK*') {
        $client = $c
      } else {
        $c.Close()
        if ($attempt -lt 3) { Start-Sleep -Milliseconds 1500 } else { throw "TCP 54921 rejected: $banner" }
      }
    } catch {
      try { $c.Close() } catch { }
      if ($attempt -ge 3) { throw }
      Start-Sleep -Milliseconds 1500
    }
  }

  $pages = New-Object System.Collections.Generic.List[string]
  $jpgMs = New-Object IO.MemoryStream
  try {
    $s = $client.GetStream()
    $s.ReadTimeout = 15000

    # Inquiry: ESC I -> returns 0x00, uint16 LE len, "dpiX,dpiY,src,wMm,wPx,hMm,hPx,\0"
    $inq = [byte[]](0x1b, 0x49, 0x0a) + [Text.Encoding]::ASCII.GetBytes("R=$Dpi,$Dpi`nM=$mode`n") + [byte[]](0x80)
    $s.Write($inq, 0, $inq.Length); $s.Flush()
    $inqHdr = Read-TcpExact $s 3
    if ($inqHdr[0] -ne 0) { throw ("TCP 54921 inquiry error: 0x{0:X2}" -f $inqHdr[0]) }
    $inqLen = [BitConverter]::ToUInt16($inqHdr, 1)
    $inqBody = Read-TcpExact $s $inqLen
    $inqTxt = [Text.Encoding]::ASCII.GetString($inqBody).TrimEnd([char]0)
    $parts = $inqTxt.Split(',')
    if ($parts.Count -lt 7) { throw "TCP 54921 unexpected inquiry response: $inqTxt" }
    $dpiX = [int]$parts[0]; $dpiY = [int]$parts[1]
    $w = [int]$parts[4]; $h = [int]$parts[6]
    Write-Log "tcp54921 inquiry: ${dpiX}x${dpiY}dpi ${w}x${h}px mode=$mode"

    # Execute scan: ESC X
    $scanCmd = [byte[]](0x1b, 0x58, 0x0a) +
      [Text.Encoding]::ASCII.GetBytes("R=$dpiX,$dpiY`nM=$mode`nC=JPEG`nJ=MID`nB=50`nN=50`nA=0,0,$w,$h`nD=SIN`nL=128`n") +
      [byte[]](0x80)
    $s.Write($scanCmd, 0, $scanCmd.Length); $s.Flush()

    while ($pages.Count -lt 200) {
      # 60s while actively receiving a page; 5 min while waiting at printer's "Next Page? Yes/No" prompt
      $s.ReadTimeout = if ($jpgMs.Length -gt 0 -or $pages.Count -eq 0) { 60000 } else { 300000 }
      try {
        $b0 = $s.ReadByte()
      } catch [IO.IOException] {
        if ($pages.Count -gt 0 -and $jpgMs.Length -eq 0) {
          Write-Log "tcp54921 wait timed out after $($pages.Count) page(s), finalizing"
          break
        }
        throw
      }

      if ($b0 -lt 0) {
        if ($pages.Count -gt 0) { Write-Log "tcp54921 EOF after $($pages.Count) page(s)"; break }
        throw 'TCP 54921 closed before any page was received'
      }

      if ($b0 -eq 0x64) {
        # JPEG chunk: uint16 LE subLen, subLen bytes, uint16 LE payloadLen, payload bytes
        $subLenBytes = Read-TcpExact $s 2
        $subLen = [BitConverter]::ToUInt16($subLenBytes, 0)
        if ($subLen -gt 0) { [void](Read-TcpExact $s $subLen) }
        $payLenBytes = Read-TcpExact $s 2
        $payLen = [BitConverter]::ToUInt16($payLenBytes, 0)
        if ($payLen -gt 0) {
          $payload = Read-TcpExact $s $payLen
          $jpgMs.Write($payload, 0, $payLen)
        }
      } elseif ($b0 -eq 0x82) {
        # Page End (printer now prompts "Next Page? Yes / No" while TCP remains open)
        $subLenBytes = Read-TcpExact $s 2
        $subLen = [BitConverter]::ToUInt16($subLenBytes, 0)
        if ($subLen -gt 0) { [void](Read-TcpExact $s $subLen) }
        if ($jpgMs.Length -gt 0) {
          $p = '{0}_p{1}.jpg' -f $BasePath, ($pages.Count + 1)
          [IO.File]::WriteAllBytes($p, $jpgMs.ToArray())
          $pages.Add($p)
          Write-Log "tcp54921 page $($pages.Count) saved ($($jpgMs.Length) bytes), waiting for Next Page..."
          $jpgMs.Dispose()
          $jpgMs = New-Object IO.MemoryStream
        }
      } elseif ($b0 -eq 0x80) {
        # Job End (user pressed "No" on printer LCD, or single-page / ADF finished)
        if ($jpgMs.Length -gt 0) {
          $p = '{0}_p{1}.jpg' -f $BasePath, ($pages.Count + 1)
          [IO.File]::WriteAllBytes($p, $jpgMs.ToArray())
          $pages.Add($p)
        }
        Write-Log "tcp54921 job complete (0x80), $($pages.Count) page(s)"
        break
      } elseif ($b0 -eq 0x81) {
        # Alternate page boundary marker on some Brother models
        if ($jpgMs.Length -gt 0) {
          $p = '{0}_p{1}.jpg' -f $BasePath, ($pages.Count + 1)
          [IO.File]::WriteAllBytes($p, $jpgMs.ToArray())
          $pages.Add($p)
          $jpgMs.Dispose()
          $jpgMs = New-Object IO.MemoryStream
        }
      } elseif ($b0 -in @(0x83, 0x84, 0xC2, 0xC3, 0xC4)) {
        Write-Log ("tcp54921 stop/cancel marker 0x{0:X2} after {1} page(s)" -f $b0, $pages.Count)
        if ($pages.Count -gt 0) { break }
        throw ("TCP 54921 scanner stopped (0x{0:X2})" -f $b0)
      } else {
        throw ("TCP 54921 unexpected marker 0x{0:X2}" -f $b0)
      }
    }
  } catch {
    foreach ($f in $pages) { Remove-Item -Force -ErrorAction SilentlyContinue $f }
    throw
  } finally {
    if ($jpgMs) { $jpgMs.Dispose() }
    if ($client) { try { $client.Close() } catch { } }
  }

  if ($pages.Count -eq 0) { throw 'TCP 54921 completed with 0 pages' }
  return , $pages
}

# Minimal streaming PDF writer: one JPEG per page, page size from pixels and DPI.
# Writes to a temporary file first and renames atomically (OneDrive-safe).
function ConvertTo-Pdf([string[]]$Jpegs, [string]$PdfPath, [int]$Dpi) {
  $enc = [Text.Encoding]::GetEncoding('iso-8859-1')
  $inv = [Globalization.CultureInfo]::InvariantCulture
  $tmpPath = "$PdfPath.tmp"
  $fs = New-Object IO.FileStream($tmpPath, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
  try {
    $hdr = $enc.GetBytes("%PDF-1.4`n%" + [char]0xE2 + [char]0xE3 + [char]0xCF + [char]0xD3 + "`n")
    $fs.Write($hdr, 0, $hdr.Length)
    $offs = New-Object System.Collections.Generic.List[long]
    $offs.Add(0L)

    $writeObj = {
      param([int]$id, [byte[]]$prefix, [byte[]]$rawStream, [byte[]]$suffix)
      $offs.Add($fs.Position)
      $h = $enc.GetBytes("$id 0 obj`n")
      $fs.Write($h, 0, $h.Length)
      if ($prefix) { $fs.Write($prefix, 0, $prefix.Length) }
      if ($rawStream) { $fs.Write($rawStream, 0, $rawStream.Length) }
      if ($suffix) { $fs.Write($suffix, 0, $suffix.Length) }
      $e = $enc.GetBytes("`nendobj`n")
      $fs.Write($e, 0, $e.Length)
    }

    $kids = (0..($Jpegs.Count - 1) | ForEach-Object { '{0} 0 R' -f (3 + $_ * 3) }) -join ' '
    & $writeObj 1 ($enc.GetBytes('<< /Type /Catalog /Pages 2 0 R >>')) $null $null
    & $writeObj 2 ($enc.GetBytes("<< /Type /Pages /Kids [$kids] /Count $($Jpegs.Count) >>")) $null $null

    for ($i = 0; $i -lt $Jpegs.Count; $i++) {
      $d = [IO.File]::ReadAllBytes($Jpegs[$i])
      $p = 2; $pxW = 0; $pxH = 0; $comps = 3
      while ($p + 9 -lt $d.Length) {
        while ($p -lt $d.Length -and $d[$p] -ne 0xFF) { $p++ }
        while ($p -lt $d.Length -and $d[$p] -eq 0xFF) { $p++ }
        if ($p + 7 -ge $d.Length) { break }
        $mk = $d[$p]
        if ($mk -eq 0xD8 -or $mk -eq 0xD9 -or ($mk -ge 0xD0 -and $mk -le 0xD7) -or $mk -eq 0x01) { $p++; continue }
        $len = $d[$p + 1] * 256 + $d[$p + 2]
        if ($mk -ge 0xC0 -and $mk -le 0xCF -and $mk -ne 0xC4 -and $mk -ne 0xC8 -and $mk -ne 0xCC) {
          $pxH = $d[$p + 4] * 256 + $d[$p + 5]; $pxW = $d[$p + 6] * 256 + $d[$p + 7]; $comps = $d[$p + 8]; break
        }
        $p += 1 + $len
      }
      $n = 3 + $i * 3
      $ptW = ($pxW * 72.0 / $Dpi).ToString('0.##', $inv); $ptH = ($pxH * 72.0 / $Dpi).ToString('0.##', $inv)
      $cs = if ($comps -eq 1) { '/DeviceGray' } else { '/DeviceRGB' }
      & $writeObj $n ($enc.GetBytes("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 $ptW $ptH] /Resources << /XObject << /Im0 $($n + 1) 0 R >> >> /Contents $($n + 2) 0 R >>")) $null $null
      & $writeObj ($n + 1) ($enc.GetBytes("<< /Type /XObject /Subtype /Image /Width $pxW /Height $pxH /ColorSpace $cs /BitsPerComponent 8 /Filter /DCTDecode /Length $($d.Length) >>`nstream`n")) $d ($enc.GetBytes("`nendstream"))
      $c = "q $ptW 0 0 $ptH 0 0 cm /Im0 Do Q"
      & $writeObj ($n + 2) ($enc.GetBytes("<< /Length $($c.Length) >>`nstream`n$c`nendstream")) $null $null
    }

    $xref = $fs.Position
    $objCount = $offs.Count
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append("xref`n0 $objCount`n0000000000 65535 f `n")
    for ($i = 1; $i -lt $objCount; $i++) { [void]$sb.Append(("{0:D10} 00000 n `n" -f $offs[$i])) }
    [void]$sb.Append("trailer`n<< /Size $objCount /Root 1 0 R >>`nstartxref`n$xref`n%%EOF`n")
    $t = $enc.GetBytes($sb.ToString()); $fs.Write($t, 0, $t.Length)
  } catch {
    $fs.Close()
    if (Test-Path $tmpPath) { Remove-Item -Force -ErrorAction SilentlyContinue $tmpPath }
    throw
  }
  $fs.Close()
  if (Test-Path $PdfPath) { Remove-Item -Force $PdfPath }
  [IO.File]::Move($tmpPath, $PdfPath)
}

# Worker entry: scans and prints "RESULT:<path>" (runs in its own process)
function Invoke-ScanWorker {
  $base = $Out
  $pages = $null
  if ($Protocol -eq 'wia') {
    $pages = Invoke-WiaScan $PrinterIp $Model $base $Dpi ([bool]$Color) $Source
  } elseif ($Protocol -eq 'tcp') {
    $pages = Invoke-BrotherTcpScan $PrinterIp $base $Dpi ([bool]$Color)
  } else {
    try {
      $pages = Invoke-BrotherTcpScan $PrinterIp $base $Dpi ([bool]$Color)
    } catch {
      Write-Log "tcp54921 failed ($($_.Exception.Message)), falling back to WIA"
      $pages = Invoke-WiaScan $PrinterIp $Model $base $Dpi ([bool]$Color) $Source
    }
  }
  if ($Format -eq 'pdf') {
    $result = "$base.pdf"
    ConvertTo-Pdf $pages.ToArray() $result $Dpi
    foreach ($p in $pages) { Remove-Item -Force -ErrorAction SilentlyContinue $p }
  } elseif ($pages.Count -eq 1) {
    $result = "$base.jpg"
    Move-Item -Force $pages[0] $result
  } else {
    $result = $pages[0]
  }
  Write-Output "PAGES:$($pages.Count)"
  Write-Output "RESULT:$result"
}

# ---------------------------------------------------------------- listener
function Start-Listener {
  $script:Cfg = Get-Config
  $mutex = New-Object Threading.Mutex($false, 'Local\BrotherScanKey')
  if (-not $mutex.WaitOne(0)) { Write-Log 'already running'; return }

  $script:Udp = New-Object Net.Sockets.UdpClient($script:SKeyPort)
  $script:NextRegister = Get-Date
  $script:LastState = ''
  $script:Worker = $null
  $script:LastSeq = @{}
  $script:LastResult = $null
  $script:Tray = $null
  $script:LastTick = Get-Date
  $script:LastNetCheck = [DateTime]::MinValue
  $script:NetSig = ''
  $script:ForceDiscover = $false
  $script:ManualRegister = $false
  Write-Log ("listening on UDP {0} as '{1}', printers: {2}" -f $script:SKeyPort, $script:Cfg.pcName,
    (($script:Cfg.printers | ForEach-Object { "$($_.model) ($($_.ip))" }) -join ', '))

  if ($Console) {
    while ($true) {
      try { Step-Listener } catch { Write-Log "error: $($_.Exception.Message)" }
      Start-Sleep -Milliseconds 250
    }
  }

  Add-Type -AssemblyName System.Windows.Forms, System.Drawing
  $script:Tray = New-Object Windows.Forms.NotifyIcon
  try { $script:Tray.Icon = [Drawing.Icon]::ExtractAssociatedIcon("$env:windir\System32\wiaacmgr.exe") }
  catch { $script:Tray.Icon = [Drawing.SystemIcons]::Application }
  $script:Tray.Text = 'Brother Scan Key'
  $menu = New-Object Windows.Forms.ContextMenuStrip
  [void]$menu.Items.Add((T 'OpenFolder'), $null, { Open-OutDir })
  [void]$menu.Items.Add((T 'Register'), $null, { $script:ManualRegister = $true; $script:NextRegister = Get-Date })
  [void]$menu.Items.Add('-')
  [void]$menu.Items.Add((T 'Exit'), $null, { $script:Tray.Visible = $false; [Windows.Forms.Application]::Exit() })
  $script:Tray.ContextMenuStrip = $menu
  $script:Tray.add_DoubleClick({ Open-OutDir })
  $script:Tray.add_BalloonTipClicked({ if ($script:LastResult) { Open-Result $script:LastResult 'folder' } })
  $script:Tray.Visible = $true
  $timer = New-Object Windows.Forms.Timer
  $timer.Interval = 250
  $timer.add_Tick({ try { Step-Listener } catch { Write-Log "error: $($_.Exception.Message)" } })
  $timer.Start()
  [Windows.Forms.Application]::Run()
  $timer.Stop(); $script:Tray.Dispose(); $script:Udp.Close()
}

function Show-Note([string]$Title, [string]$Text, [string]$Kind = 'Info') {
  if ($script:Tray) { $script:Tray.ShowBalloonTip(4000, $Title, $Text, [Windows.Forms.ToolTipIcon]::$Kind) }
}
function Open-OutDir {
  if (-not (Test-Path $script:Cfg.outDir)) { New-Item -ItemType Directory -Force $script:Cfg.outDir | Out-Null }
  Start-Process explorer.exe $script:Cfg.outDir
}
function Open-Result([string]$Path, [string]$How) {
  if ($How -eq 'file') { Start-Process $Path }
  elseif ($How -eq 'folder') { Start-Process explorer.exe "/select,`"$Path`"" }
}

function Step-Listener {
  $now = Get-Date
  # woke up from sleep: registrations have expired, redo them now
  if (($now - $script:LastTick).TotalSeconds -gt 30) { $script:NextRegister = $now }
  $script:LastTick = $now
  # moved to another network (home <-> office): look for printers there
  if (($now - $script:LastNetCheck).TotalSeconds -ge 5) {
    $script:LastNetCheck = $now
    $sig = Get-NetworkSignature
    if ($sig -ne $script:NetSig) {
      if ($script:NetSig) { Write-Log "network changed: $sig" }
      $script:NetSig = $sig; $script:ForceDiscover = $true
      $script:NextRegister = $now.AddSeconds(3)   # let DHCP/routes settle
    }
  }

  # periodic registration (printer drops it after DURATION=360 s)
  if ($now -ge $script:NextRegister) {
    $script:NextRegister = $now.AddSeconds($script:Cfg.registerEverySec)
    $manual = $script:ManualRegister
    $r = Register-All $script:Cfg ($script:ForceDiscover -or $manual)
    $script:ForceDiscover = $false; $script:ManualRegister = $false
    $desc = ($r.State.GetEnumerator() | ForEach-Object { '{0}={1}' -f $_.Name, $_.Value }) -join ', '
    if ($desc -ne $script:LastState) { Write-Log "registration $desc"; $script:LastState = $desc }
    $okList = @($r.State.GetEnumerator() | Where-Object { $_.Value -gt 0 } | ForEach-Object { $_.Name })
    if ($script:Tray) {
      $tip = if ($okList.Count) { "Brother Scan Key: $($okList -join ', ')" } else { "Brother Scan Key - $(T 'NotRegistered')" }
      $script:Tray.Text = $tip.Substring(0, [Math]::Min(63, $tip.Length))
    }
    if ($r.Added.Count) {
      Show-Note (T 'NewPrinter') (($r.Added | ForEach-Object { "Brother $($_.model) ($($_.ip))" }) -join "`n")
    } elseif ($manual) {
      if ($okList.Count) { Show-Note (T 'Registered') ($okList -join "`n") }
      else { Show-Note 'Brother Scan Key' (T 'NotRegistered') 'Warning' }
    }
  }

  # button events
  while ($script:Udp.Available -gt 0) {
    $ep = New-Object Net.IPEndPoint([Net.IPAddress]::Any, 0)
    $data = $script:Udp.Receive([ref]$ep)
    [void]$script:Udp.Send($data, $data.Length, $ep)   # ack = echo, as BrNetSti does
    if ($data.Length -lt 5 -or $data[0] -ne 2) { continue }
    $text = [Text.Encoding]::ASCII.GetString($data, 4, $data.Length - 4).TrimEnd([char]0)
    Write-Log "event from $($ep.Address): $text"
    $kv = @{}
    foreach ($part in $text.Split(';')) { $i = $part.IndexOf('='); if ($i -gt 0) { $kv[$part.Substring(0, $i)] = $part.Substring($i + 1).Trim('"') } }
    $from = $ep.Address.ToString()
    $key = "$from|$($kv['REGID'])|$($kv['SEQ'])"
    if ($script:LastSeq.ContainsKey($key)) { continue }   # retransmission
    $script:LastSeq[$key] = $true
    $f = $script:Cfg.functions.PSObject.Properties[[string]$kv['APPNUM']]
    if (-not $f) { Write-Log "unknown APPNUM $($kv['APPNUM'])"; continue }
    if ($script:Worker -and -not $script:Worker.Proc.HasExited) { Write-Log 'scan already running, ignored'; continue }
    $pr = $script:Cfg.printers | Where-Object { $_.ip -eq $from } | Select-Object -First 1
    Start-ScanWorker $f.Value $from $(if ($pr) { $pr.model } else { '' })
  }

  # finished scan
  if ($script:Worker -and $script:Worker.Proc.HasExited) {
    $w = $script:Worker; $script:Worker = $null
    $out = $w.Proc.StandardOutput.ReadToEnd() + $w.Proc.StandardError.ReadToEnd()
    $res = ([regex]::Match($out, 'RESULT:(.+)')).Groups[1].Value.Trim()
    $pgMatch = [regex]::Match($out, 'PAGES:(\d+)')
    $pgCount = if ($pgMatch.Success) { [int]$pgMatch.Groups[1].Value } else { 1 }
    if ($w.Proc.ExitCode -eq 0 -and $res -and (Test-Path $res)) {
      Write-Log "saved $res ($pgCount page(s))"
      $script:LastResult = $res
      $label = [IO.Path]::GetFileName($res)
      if ($pgCount -gt 1) { $label = "$label ($pgCount pages)" }
      Show-Note (T 'Saved') $label
      Open-Result $res $w.Func.open
    } else {
      $msg = ($out -split "`n" | Where-Object { $_ -match '\S' } | Select-Object -First 3) -join ' '
      Write-Log "scan failed: $msg"
      Show-Note (T 'Failed') $msg 'Error'
    }
  }
}

function Start-ScanWorker($Func, [string]$Ip, [string]$Mdl) {
  if (-not (Test-Path $script:Cfg.outDir)) { New-Item -ItemType Directory -Force $script:Cfg.outDir | Out-Null }
  $base = Join-Path $script:Cfg.outDir ('Scan_{0:yyyyMMdd_HHmmss}' -f (Get-Date))
  $color = if ($Func.color) { 1 } else { 0 }
  $src = if ($Func.PSObject.Properties['source']) { $Func.source } else { 'auto' }
  $proto = if ($Func.PSObject.Properties['protocol']) { $Func.protocol } elseif ($script:Cfg.PSObject.Properties['protocol']) { $script:Cfg.protocol } else { 'auto' }
  $psi = New-Object Diagnostics.ProcessStartInfo
  $psi.FileName = "$env:windir\System32\WindowsPowerShell\v1.0\powershell.exe"
  $psi.Arguments = ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -ScanWorker -ConfigPath "{1}" -PrinterIp "{2}" -Model "{3}" -Out "{4}" -Dpi {5} -Color {6} -Format {7} -Source {8} -Protocol {9}' -f `
      $PSCommandPath, $ConfigPath, $Ip, $Mdl, $base, $Func.dpi, $color, $Func.format, $src, $proto)
  $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
  $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
  Write-Log "scan $($Func.func): $($Func.format) $($Func.dpi)dpi $(if ($color) { 'colour' } else { 'grey' }) proto=$proto"
  $script:Worker = @{ Proc = [Diagnostics.Process]::Start($psi); Func = $Func }
  Show-Note 'Brother Scan Key' "$(T 'Scanning') ($($Func.func))"
}

# ---------------------------------------------------------------- entry point
if ($MyInvocation.InvocationName -eq '.') { return }   # dot-sourced: functions only

if ($ScanWorker) {
  try { Invoke-ScanWorker; exit 0 } catch { [Console]::Error.WriteLine($_.Exception.Message); exit 1 }
}
if ($Discover) { Find-BrotherPrinters | Format-Table -AutoSize; return }
Start-Listener
