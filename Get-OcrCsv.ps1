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

. (Join-Path $PSScriptRoot 'Screen-Search.ps1')

function New-Row([string]$Text, $Words) {
    $b = Get-WordBounds $Words
    [pscustomobject]@{ Text = $Text; X = $b.X; Y = $b.Y; Width = $b.Width; Height = $b.Height }
}

$rows = @(Get-OcrLine $imagePath $Language | ForEach-Object {
    $words = $_.Words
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
