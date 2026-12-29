<#
.SYNOPSIS
    画像の文字を Windows 標準の OCR で読み取り、文字列と座標を CSV に書き出します。

.DESCRIPTION
    処理は PC の中だけで行い、画像や文字を外部に送りません。
    CSV の列は Text, X, Y, Width, Height です。座標は画像の左上を (0, 0) とするピクセル値です。
    Windows PowerShell 5.1 で動かしてください（PowerShell 7 では Windows の OCR を呼び出せません）。

.PARAMETER Path
    読み取る画像ファイル（png / jpg / bmp）

.PARAMETER OutCsv
    CSV の保存先（既定: 画像と同じ場所・同じ名前で、拡張子を .csv にしたもの）。すでにあれば上書きする

.PARAMETER Unit
    Line : 1行ごとに書き出す（既定）。文字の間の空白は詰める
    Word : 単語ごとに書き出す（日本語は、ほぼ1文字ずつになる）

.PARAMETER Language
    OCR の言語（既定: ja）

.PARAMETER PassThru
    CSV のパスと件数を、オブジェクトとして出力する（他スクリプトからの呼び出し用）

.EXAMPLE
    .\Get-OcrCsv.ps1 -Path .\screenshots\screenshot_20260101_120000_000.png

.EXAMPLE
    .\Get-OcrCsv.ps1 -Path C:\temp\a.png -OutCsv C:\temp\a_word.csv -Unit Word
#>
param(
    [Parameter(Mandatory)]
    [string]$Path,

    [string]$OutCsv,

    [ValidateSet('Line', 'Word')]
    [string]$Unit = 'Line',

    [string]$Language = 'ja',

    [switch]$PassThru
)

$ErrorActionPreference = 'Stop'

if ($PSVersionTable.PSVersion.Major -ge 6) {
    throw 'Windows PowerShell 5.1（powershell.exe）で実行してください'
}

$imagePath = (Resolve-Path -LiteralPath $Path).ProviderPath
if (-not $OutCsv) { $OutCsv = [System.IO.Path]::ChangeExtension($imagePath, '.csv') }
$OutCsv = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutCsv)
if ($OutCsv -eq $imagePath) { throw "保存先が画像ファイルと同じです: $OutCsv" }

# Windows ランタイムの型を読み込む
Add-Type -AssemblyName System.Runtime.WindowsRuntime
$null = [Windows.Media.Ocr.OcrEngine, Windows.Foundation, ContentType = WindowsRuntime]
$null = [Windows.Storage.StorageFile, Windows.Storage, ContentType = WindowsRuntime]
$null = [Windows.Graphics.Imaging.BitmapDecoder, Windows.Graphics, ContentType = WindowsRuntime]
$null = [Windows.Globalization.Language, Windows.Globalization, ContentType = WindowsRuntime]

# 非同期の処理を、終わるまで待って結果を受け取る
$asTask = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
    $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and
    $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
} | Select-Object -First 1

function Wait-Operation($Operation, [type]$ResultType) {
    $task = $asTask.MakeGenericMethod($ResultType).Invoke($null, @($Operation))
    $task.Wait()
    $task.Result
}

$engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage([Windows.Globalization.Language]::new($Language))
if ($null -eq $engine) {
    throw "OCR の言語 '$Language' が使えません。Windows の「設定」で、言語と光学式文字認識の機能を追加してください"
}

$file = Wait-Operation ([Windows.Storage.StorageFile]::GetFileFromPathAsync($imagePath)) ([Windows.Storage.StorageFile])
$stream = Wait-Operation ($file.OpenAsync([Windows.Storage.FileAccessMode]::Read)) ([Windows.Storage.Streams.IRandomAccessStream])
$bitmap = $null
try {
    $decoder = Wait-Operation ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($stream)) ([Windows.Graphics.Imaging.BitmapDecoder])
    $max = [Windows.Media.Ocr.OcrEngine]::MaxImageDimension
    if ($decoder.PixelWidth -gt $max -or $decoder.PixelHeight -gt $max) {
        throw "画像が大きすぎて読み取れません: $($decoder.PixelWidth)x$($decoder.PixelHeight)（上限: 縦横それぞれ $max）"
    }
    $bitmap = Wait-Operation ($decoder.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
    $result = Wait-Operation ($engine.RecognizeAsync($bitmap)) ([Windows.Media.Ocr.OcrResult])
} finally {
    if ($null -ne $bitmap) { $bitmap.Dispose() }
    $stream.Dispose()
}

# 単語の四角形をすべて含む範囲を求める（OCR の行には座標がないため）
function New-Row([string]$Text, $Words) {
    $left = [double]::MaxValue; $top = [double]::MaxValue; $right = 0; $bottom = 0
    foreach ($w in $Words) {
        $r = $w.BoundingRect
        $left   = [Math]::Min($left, $r.X)
        $top    = [Math]::Min($top, $r.Y)
        $right  = [Math]::Max($right, $r.X + $r.Width)
        $bottom = [Math]::Max($bottom, $r.Y + $r.Height)
    }
    [pscustomobject]@{
        Text = $Text; X = [int]$left; Y = [int]$top
        Width = [int]($right - $left); Height = [int]($bottom - $top)
    }
}

# Lines と Words は、一度パイプラインに流して1件ずつに分ける（そのまま foreach に渡すと分かれない）
$rows = @($result.Lines | ForEach-Object { $_ } | ForEach-Object {
    $words = @($_.Words | ForEach-Object { $_ })
    if ($Unit -eq 'Word') {
        foreach ($w in $words) { New-Row $w.Text @($w) }
    } else {
        New-Row (-join ($words | ForEach-Object { $_.Text })) $words
    }
})

if ($rows.Count -gt 0) {
    $rows | Export-Csv -LiteralPath $OutCsv -NoTypeInformation -Encoding UTF8
} else {
    # 文字がなくても、見出しだけの CSV を作る
    '"Text","X","Y","Width","Height"' | Out-File -LiteralPath $OutCsv -Encoding utf8
}

Write-Host "保存しました: $OutCsv ($($rows.Count) 件)"
if ($PassThru) { [pscustomobject]@{ Csv = $OutCsv; Count = $rows.Count } }
