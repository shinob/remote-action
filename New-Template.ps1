<#
.SYNOPSIS
    保存済みの画像から指定した範囲を切り抜き、find / find_click で使う見本の画像（PNG）を作ります。

.DESCRIPTION
    見本は、探すときと同じ表示倍率の画面から作ってください。
    氏名や番号などが写らないように、必要な部分だけを切り抜いてください。
    -Out にファイル名だけを指定すると、このスクリプトと同じ場所の templates フォルダーに保存します。
    find / find_click の findTemplate にも、同じ名前だけを指定できます。

.EXAMPLE
    .\New-Template.ps1 -Path .\screenshots\screenshot_20260101_120000_000.png -X 100 -Y 200 -Width 27 -Height 27 -Out check_empty.png
#>
param(
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][int]$X,
    [Parameter(Mandatory)][int]$Y,
    [Parameter(Mandatory)][ValidateRange(4, 2000)][int]$Width,
    [Parameter(Mandatory)][ValidateRange(4, 2000)][int]$Height,

    # 保存先（.png）。ファイル名だけなら templates フォルダーに保存する。すでにあるときは -Force を付けないとエラーにする
    [Parameter(Mandatory)][string]$Out,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

# 名前だけなら templates フォルダーに置く（フォルダーの指定があれば、その場所のまま）
if ($Out -notmatch '[\\/:]') { $Out = Join-Path (Join-Path $PSScriptRoot 'templates') $Out }
$Out = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Out)
if ([System.IO.Path]::GetExtension($Out) -ne '.png') { throw "保存先は .png にしてください: $Out" }
if ((Test-Path -LiteralPath $Out) -and -not $Force) { throw "すでにあります（上書きするには -Force）: $Out" }

$source = New-Object System.Drawing.Bitmap (Resolve-Path -LiteralPath $Path).ProviderPath
try {
    if ($X -lt 0 -or $Y -lt 0 -or $X + $Width -gt $source.Width -or $Y + $Height -gt $source.Height) {
        throw "範囲が画像からはみ出しています（画像: $($source.Width)x$($source.Height)）"
    }
    $dir = Split-Path $Out -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    $area = New-Object System.Drawing.Rectangle $X, $Y, $Width, $Height
    $part = $source.Clone($area, [System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
    try { $part.Save($Out, [System.Drawing.Imaging.ImageFormat]::Png) } finally { $part.Dispose() }
} finally {
    $source.Dispose()
}
Write-Host "保存しました: $Out (${Width}x${Height})"
