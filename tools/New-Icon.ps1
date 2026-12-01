#requires -Version 5.1
<#
    Generates app\assets\FrameLab.ico from code.
    Design: rounded square with the FrameLab violet -> cyan gradient and a
    white "F". Frames are PNG-compressed at 16..256 px.
#>
param(
    [string]$OutPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'app\assets\FrameLab.ico')
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

function New-RoundedPath {
    param([System.Drawing.RectangleF]$Rect, [float]$Radius)
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = $Radius * 2
    $path.AddArc($Rect.X, $Rect.Y, $d, $d, 180, 90)
    $path.AddArc($Rect.Right - $d, $Rect.Y, $d, $d, 270, 90)
    $path.AddArc($Rect.Right - $d, $Rect.Bottom - $d, $d, $d, 0, 90)
    $path.AddArc($Rect.X, $Rect.Bottom - $d, $d, $d, 90, 90)
    $path.CloseFigure()
    return $path
}

$sizes = @(16, 20, 24, 32, 40, 48, 64, 128, 256)
$frames = New-Object System.Collections.ArrayList

foreach ($size in $sizes) {
    $bmp = New-Object System.Drawing.Bitmap($size, $size, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    try {
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
        $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
        $g.Clear([System.Drawing.Color]::Transparent)

        $pad = [Math]::Max(0.5, $size * 0.035)
        $rect = New-Object System.Drawing.RectangleF($pad, $pad, ($size - 2 * $pad), ($size - 2 * $pad))
        $radius = [Math]::Max(2.0, $size * 0.23)
        $path = New-RoundedPath -Rect $rect -Radius $radius

        $brush = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
            $rect,
            [System.Drawing.Color]::FromArgb(255, 124, 92, 255),
            [System.Drawing.Color]::FromArgb(255, 34, 211, 238),
            40.0)
        $g.FillPath($brush, $path)
        $brush.Dispose()

        # Thin dark edge keeps the icon crisp on light backgrounds.
        $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(70, 6, 9, 14), [Math]::Max(1.0, $size * 0.02))
        $g.DrawPath($pen, $path)
        $pen.Dispose()
        $path.Dispose()

        # White F, optically centered.
        $fontSize = [Math]::Max(8.0, $size * 0.56)
        $font = New-Object System.Drawing.Font('Segoe UI', $fontSize, [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
        $fmt = New-Object System.Drawing.StringFormat
        $fmt.Alignment = [System.Drawing.StringAlignment]::Center
        $fmt.LineAlignment = [System.Drawing.StringAlignment]::Center
        $textRect = New-Object System.Drawing.RectangleF(0, (-$size * 0.02), $size, $size)
        $g.DrawString('F', $font, [System.Drawing.Brushes]::White, $textRect, $fmt)
        $fmt.Dispose()
        $font.Dispose()

        $ms = New-Object System.IO.MemoryStream
        $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
        [void]$frames.Add([pscustomobject]@{ Size = $size; Data = $ms.ToArray() })
        $ms.Dispose()
    } finally {
        $g.Dispose()
        $bmp.Dispose()
    }
}

$dir = Split-Path -Parent $OutPath
if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

$fs = [System.IO.File]::Create($OutPath)
$bw = New-Object System.IO.BinaryWriter($fs)
try {
    $bw.Write([UInt16]0)
    $bw.Write([UInt16]1)
    $bw.Write([UInt16]$frames.Count)
    $offset = 6 + (16 * $frames.Count)
    foreach ($frame in $frames) {
        $dim = $frame.Size
        if ($dim -ge 256) { $dim = 0 }
        $bw.Write([byte]$dim)
        $bw.Write([byte]$dim)
        $bw.Write([byte]0)
        $bw.Write([byte]0)
        $bw.Write([UInt16]1)
        $bw.Write([UInt16]32)
        $bw.Write([UInt32]$frame.Data.Length)
        $bw.Write([UInt32]$offset)
        $offset += $frame.Data.Length
    }
    foreach ($frame in $frames) {
        $bw.Write([byte[]]$frame.Data)
    }
} finally {
    $bw.Close()
    $fs.Close()
}

# Also emit a 256 px PNG for store pages / README.
$preview = [System.IO.Path]::ChangeExtension($OutPath, '.png')
$last = $frames[$frames.Count - 1]
[System.IO.File]::WriteAllBytes($preview, [byte[]]$last.Data)
Write-Host ("Icon written: {0} ({1:N0} bytes, {2} frames)" -f $OutPath, (Get-Item $OutPath).Length, $frames.Count)
Write-Host ("Preview PNG: {0}" -f $preview)
