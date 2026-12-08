# Brother "Scan to PC" (scan key) protocol

Recovered from `BrNetSti.dll` (x64 STI push driver, Brother DCP-J132W full driver
package `DCP-J132W-inst-A1-EU1.EXE`, `install\driver\netscan\SysDir\64`). The DLL is x64
and cannot load on Windows ARM64, so `src/BrotherScanKey.ps1` reimplements it.
Addresses below are virtual addresses in that DLL (x64, file version from Oct 2012).

Model discovery uses an SNMPv1 GetRequest (community `public`) for
`1.3.6.1.2.1.25.3.2.1.3.1` (hrDeviceDescr, e.g. `Brother DCP-J132W`), sent to the
broadcast address of every local IPv4 network.

## Registration (PC -> printer)

SNMPv1 SetRequest, community `internal`, OID `1.3.6.1.4.1.2435.2.3.9.2.11.1.1.0`,
OctetString value (built in `SendSnmpSkey`, VA 0x40A408):

    TYPE=BR;BUTTON=SCAN;USER="<pc name>";FUNC=<func>;HOST=<pc ip>:54925;APPNUM=<n>;DURATION=360;[BRID=<id>;]CC=<n>;

One Set per function (caller at VA 0x409FF0..0x40A36C):

| FUNC     | APPNUM |
|----------|--------|
| IMAGE    | 1      |
| EMAIL    | 2      |
| OCR      | 3      |
| FILE     | 4      |
| (FILE2)  | 5      |
| COPY, CLRCOPY, NCOPY, OCREMAIL, PCFAX | 6..11 |

`DURATION=360` (seconds): registration expires, so it is refreshed periodically.
UDP port 54925 = `0xD68D` (VA 0x4088AA). For language code 0x6A the string is converted to UTF-8.

## Button event (printer -> PC)

UDP datagram to port 54925 (parsed in `GetDeviceStatusFromNet`, VA 0x40AD00):

- byte 0: message type (1 = device starting, 2 = scan key)
- byte 3: body type (0x20 or 0x30 for scan key)
- byte 4..: ASCII `KEY=VALUE;` text containing `APPNUM=<n>` selecting the function.

Example observed from a DCP-J132W (Scan > File):

    02 00 00 30  TYPE=BR;BUTTON=SCAN;USER="MYPC";FUNC=FILE;HOST=192.168.1.119:54925;APPNUM=4;P1=0;P2=0;P3=0;P4=0;REGID=38204;SEQ=1;

`REGID`+`SEQ` are used to ignore a repeated datagram (in case the printer resends it).

The driver acknowledges by sending the same datagram back to the sender (VA 0x4070B8).

## Native scan & multi-page "Next Page? Yes/No" (TCP 54921)

After acknowledging the UDP 54925 button event, the printer waits on **TCP port 54921** for the PC to pull the scan:

1. Printer greets with `+OK 200\r\n`.
2. PC sends inquiry (`ESC I`): `1B 49 0A R=<dpi>,<dpi>\nM=<CGRAY|GRAY64>\n 80`.
   Printer replies with `00 <uint16 LE len> <dpiX>,<dpiY>,<src>,<wMm>,<wPx>,<hMm>,<hPx>,\0`.
3. PC starts scan (`ESC X`):
   `1B 58 0A R=<dpiX>,<dpiY>\nM=<mode>\nC=JPEG\nJ=MID\nB=50\nN=50\nA=0,0,<wPx>,<hPx>\nD=SIN\nL=128\n 80`.
4. Printer streams framed blocks on TCP 54921:
   - `0x64` `<uint16 LE subLen>` `<subLen bytes>` `<uint16 LE payloadLen>` `<JPEG chunk bytes>` — page image data.
   - `0x82` `<uint16 LE subLen>` `<subLen bytes>` — **Page End**. Keeping the TCP connection open causes the printer LCD to display **"Next Page? Yes / No"**.
     - Pressing **Yes** immediately streams the next page (`0x64` chunks ending in `0x82`, with incremented page counter in the subheader).
     - Pressing **No** sends a single `0x80` byte (**Job End**), after which the PC closes TCP 54921 and compiles all pages into one PDF.

If TCP 54921 is unavailable on a device, `BrotherScanKey.ps1` falls back automatically to Windows WIA (in-box WSD/eSCL scan driver).
