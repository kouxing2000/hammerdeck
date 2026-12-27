# Build windows/src/HammerdeckWin/Hammerdeck.ico from design/AppIcon.png, the icon of the
# macOS app. Run it again when that picture changes, and commit the result.
Add-Type -AssemblyName System.Drawing

$root = Split-Path (Split-Path $PSScriptRoot)
$target = Join-Path $root 'windows\src\HammerdeckWin\Hammerdeck.ico'

# A macOS icon keeps a wide margin, where Windows icons fill their square: only the blue tile,
# without the light rim that is left around it.
$tile = New-Object System.Drawing.RectangleF 118, 106, 790, 808
$radius = 0.215

$art = [System.Drawing.Image]::FromFile((Join-Path $root 'design\AppIcon.png'))
$images = foreach ($size in 16, 20, 24, 32, 40, 48, 64, 256) {
    # Drawn at four times the size first: that keeps the round corners smooth.
    $n = $size * 4
    $big = New-Object System.Drawing.Bitmap $n, $n
    $g = [System.Drawing.Graphics]::FromImage($big)
    $g.InterpolationMode = 'HighQualityBicubic'
    $g.PixelOffsetMode = 'HighQuality'
    $d = 2 * $radius * $n
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $path.AddArc(0, 0, $d, $d, 180, 90)
    $path.AddArc($n - $d, 0, $d, $d, 270, 90)
    $path.AddArc($n - $d, $n - $d, $d, $d, 0, 90)
    $path.AddArc(0, $n - $d, $d, $d, 90, 90)
    $path.CloseFigure()
    $g.SetClip($path)
    $whole = New-Object System.Drawing.RectangleF 0, 0, $n, $n
    $g.DrawImage($art, $whole, $tile, 'Pixel')
    $g.Dispose()

    $small = New-Object System.Drawing.Bitmap $size, $size
    $g = [System.Drawing.Graphics]::FromImage($small)
    $g.InterpolationMode = 'HighQualityBicubic'
    $g.PixelOffsetMode = 'HighQuality'
    $g.CompositingMode = 'SourceCopy'
    $g.DrawImage($big, 0, 0, $size, $size)
    $g.Dispose()
    $data = New-Object System.IO.MemoryStream
    if ($size -eq 256) { $small.Save($data, [System.Drawing.Imaging.ImageFormat]::Png) }
    else {
        # Not everything reads a small picture as PNG: a bitmap, bottom row first, and a mask
        # that says nothing, as the picture has its own transparency.
        $w = New-Object System.IO.BinaryWriter $data
        $w.Write([uint32]40); $w.Write([int32]$size); $w.Write([int32](2 * $size))
        $w.Write([uint16]1); $w.Write([uint16]32)
        foreach ($zero in 1..6) { $w.Write([uint32]0) }
        for ($y = $size - 1; $y -ge 0; $y--) {
            for ($x = 0; $x -lt $size; $x++) { $w.Write([int32]$small.GetPixel($x, $y).ToArgb()) }
        }
        $w.Write((New-Object byte[] ($size * 4 * [math]::Ceiling($size / 32))))
        $w.Flush()
    }
    [pscustomobject]@{ Size = $size; Bytes = $data.ToArray() }
}
$art.Dispose()

# The file: a header, one entry for each size, then the pictures.
$out = New-Object System.IO.BinaryWriter ([System.IO.File]::Create($target))
$out.Write([uint16]0); $out.Write([uint16]1); $out.Write([uint16]$images.Count)
$at = 6 + 16 * $images.Count
foreach ($i in $images) {
    $side = [byte]($i.Size % 256)   # 256 is written as 0
    $out.Write($side); $out.Write($side); $out.Write([byte]0); $out.Write([byte]0)
    $out.Write([uint16]1); $out.Write([uint16]32)
    $out.Write([uint32]$i.Bytes.Length); $out.Write([uint32]$at)
    $at += $i.Bytes.Length
}
foreach ($i in $images) { $out.Write([byte[]]$i.Bytes) }
$out.Dispose()
"$target ($at bytes)"
