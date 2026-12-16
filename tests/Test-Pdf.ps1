# Self-check for ConvertTo-Pdf: the image dictionary must carry the JPEG's pixel size,
# the page size must follow the DPI, and every xref offset must point at its object.
# Run: powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-Pdf.ps1
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('bsk-pdf-' + [guid]::NewGuid())
New-Item -ItemType Directory $tmp | Out-Null
. (Join-Path $root 'src\BrotherScanKey.ps1') -ConfigPath (Join-Path $tmp 'config.json')

Add-Type -AssemblyName System.Drawing
$jpg = Join-Path $tmp 'a.jpg'
$bm = New-Object Drawing.Bitmap 850, 1100
[Drawing.Graphics]::FromImage($bm).Clear([Drawing.Color]::White)
$bm.Save($jpg, [Drawing.Imaging.ImageFormat]::Jpeg); $bm.Dispose()

$pdf = Join-Path $tmp 'two.pdf'
ConvertTo-Pdf @($jpg, $jpg) $pdf 100
$s = [Text.Encoding]::GetEncoding(28591).GetString([IO.File]::ReadAllBytes($pdf))

$fail = @()
if (([regex]::Matches($s, '/Width 850 /Height 1100 ')).Count -ne 2) { $fail += 'image /Width /Height is not the pixel size' }
if (([regex]::Matches($s, '/MediaBox \[0 0 612 792\]')).Count -ne 2) { $fail += 'page size does not follow DPI (850x1100 px @100 dpi = 612x792 pt)' }
$x = $s.LastIndexOf("`nxref") + 1
$i = 1
foreach ($m in [regex]::Matches($s.Substring($x), '(\d{10}) 00000 n')) {
  if (-not $s.Substring([int]$m.Groups[1].Value).StartsWith("$i 0 obj")) { $fail += "xref entry $i is wrong" }
  $i++
}
Remove-Item -Recurse -Force $tmp
if ($fail) { $fail | ForEach-Object { Write-Host "FAIL: $_" -ForegroundColor Red }; exit 1 }
Write-Host 'PASS' -ForegroundColor Green
