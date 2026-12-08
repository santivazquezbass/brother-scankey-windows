# Brother Scan Key for Windows

Makes the **Scan → File / Image / OCR / E-mail** button of networked Brother printers
send scans to your PC **without Brother's drivers** — useful on **Windows on ARM**
(Surface, Snapdragon laptops), where Brother's ControlCenter and scan drivers don't work,
and on any PC where you only want the in-box Windows drivers.

- Your PC shows up in the printer's panel list, like with ControlCenter.
- Scans are saved as PDF or JPEG (multi-page PDF with the document feeder or the printer's "Next Page?" flatbed prompt).
- No dependencies: plain PowerShell 5.1 + WIA, both included in Windows 10/11 (ARM64 and x64).
- Small tray icon with notifications; starts automatically at logon.

> Not affiliated with or endorsed by Brother Industries. "Brother" is a trademark of its owner.

## Requirements

1. The printer is connected to the **network** (Wi‑Fi or Ethernet), not USB.
2. Windows already sees its scanner: *Settings → Bluetooth & devices → Printers & scanners*,
   and scanning works from the **Windows Scan** app (WSD or eSCL driver, added automatically
   by Windows for most models).

## Install

1. Download the ZIP from *Releases* (or *Code → Download ZIP*) and extract it.
2. Double-click **`Install.cmd`**.
   - It finds Brother printers on your network (or asks for the IP).
   - Windows asks **once** for administrator permission to open UDP port 54925 in the firewall.
3. On the printer press **Scan → File** and choose your PC's name.

Scans go to `Documents\Scans`. Options:

```
Install.cmd -PrinterIp 192.168.1.50 -OutDir "D:\Scans" -PcName OFFICE-PC
```

**Several printers / several places** (e.g. a laptop used at home and at the office):
the PC is registered on every Brother printer it knows, and each button press is
scanned on the printer it came from. New printers are found automatically when the PC
joins another network, or with the tray menu **Register again / find printers**.
Printers are identified by MAC address, so an IP change (DHCP) is followed and printers
on other networks are kept. You can also pass IPs: `Install.cmd -PrinterIp 192.168.1.50,10.0.0.20`.
One scan runs at a time.

To remove it: **`Uninstall.cmd`** (add `-Purge` to also delete settings and logs).

## Configuration

`%APPDATA%\BrotherScanKey\config.json` (created by the installer). Each printer button
(`APPNUM`) maps to an action:

| Button | Default |
|--------|---------|
| Image (1) | JPEG, colour, 300 dpi, opens the file |
| E-mail (2) | PDF, colour, 200 dpi, opens the folder |
| OCR (3) | PDF, greyscale, 300 dpi, opens the file (no text recognition) |
| File (4) | PDF, colour, 300 dpi, opens the folder |

Per function: `format` (`pdf`/`jpg`), `color` (`true`/`false`), `dpi`, `open`
(`file`/`folder`/`none`), optional `source` (`auto`/`flatbed`) and `protocol`
(`auto`/`tcp`/`wia`). Top-level `protocol` defaults to `auto` (native Brother TCP 54921
first, with automatic fallback to WIA). Restart the app
(tray icon → Exit, then run `Install.cmd` again or log off/on) after editing.

Log: `%APPDATA%\BrotherScanKey\BrotherScanKey.log`.

## How it works

Brother's own driver (`BrNetSti.dll`) registers the PC on the printer with an SNMP
`Set` and then waits for a UDP datagram when the button is pressed. This project
reimplements that protocol (documented in [docs/PROTOCOL.md](docs/PROTOCOL.md)) and pulls
the scan over Brother's native TCP 54921 scan port (which keeps the printer's
**"Next Page? Yes / No"** prompt active for multi-page flatbed PDFs), falling back
automatically to Windows' WIA in-box scanner driver if TCP 54921 is unavailable.

Tested with **DCP-J132W** and **DCP-L2560DW** on Windows 11 ARM64. The protocol is shared across Brother's
network models, so others should work too — reports for other models are welcome.

## Troubleshooting

- **PC not listed on the printer**: check the log; the printer must answer SNMP
  (`public`/`internal` communities, Brother default) and be on the same network.
- **Listed but nothing happens**: firewall — check that the rule
  *Brother Scan Key (UDP 54925)* exists, or reinstall.
- **"No WIA scanner found"**: add the printer in Windows settings and try the Windows Scan app.

## Licence

MIT — see [LICENSE](LICENSE).

---

### Galego / Español

Fai funcionar o botón **Escanear → Arquivo** das impresoras Brother en rede sen os drivers
de Brother (ideal para Windows ARM). Executa `Install.cmd`; os escaneos gárdanse en
`Documentos\Scans`.

Hace funcionar el botón **Escanear → Archivo** de las impresoras Brother en red sin los
drivers de Brother (ideal para Windows ARM). Ejecuta `Install.cmd`; los escaneos se guardan
en `Documentos\Scans`.
