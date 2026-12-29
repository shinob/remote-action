<#
.SYNOPSIS
    画面の画像から、文字や見本の画像を探すための関数群です。

.DESCRIPTION
    Remote-Action.ps1 と Get-OcrCsv.ps1 から読み込んで使います（単独では実行しません）。
    処理は PC の中だけで行い、画像や文字を外部に送りません。
    座標は、すべて画像の左上を (0, 0) とするピクセル値です。
#>

if (-not ('ScreenSearchNative' -as [type])) {
    Add-Type -AssemblyName System.Drawing
    Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;

public static class ScreenSearchNative {
    // 画像を明るさ（0〜255）の配列にする
    public static double[,] LoadGray(string path) {
        using (Bitmap b = new Bitmap(path)) {
            int w = b.Width, h = b.Height;
            BitmapData d = b.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
            byte[] a = new byte[d.Stride * h];
            int stride = d.Stride;
            try { Marshal.Copy(d.Scan0, a, 0, a.Length); } finally { b.UnlockBits(d); }
            double[,] g = new double[h, w];
            for (int y = 0; y < h; y++)
                for (int x = 0; x < w; x++) {
                    int i = y * stride + x * 3;
                    g[y, x] = 0.114 * a[i] + 0.587 * a[i + 1] + 0.299 * a[i + 2];
                }
            return g;
        }
    }

    // 範囲内の暗い画素を数える
    public static int CountDark(double[,] g, int x0, int y0, int w, int h, double limit) {
        int c = 0;
        for (int y = Math.Max(0, y0); y < Math.Min(g.GetLength(0), y0 + h); y++)
            for (int x = Math.Max(0, x0); x < Math.Min(g.GetLength(1), x0 + w); x++)
                if (g[y, x] < limit) c++;
        return c;
    }

    // 正規化相互相関で見本を探す。結果は { 一致度, x, y }（x, y は左上）で、一致度の高い順
    public static List<double[]> Find(double[,] g, double[,] t, int rx, int ry, int rw, int rh, double min) {
        int H = g.GetLength(0), W = g.GetLength(1), th = t.GetLength(0), tw = t.GetLength(1), n = th * tw;
        int x0 = Math.Max(0, rx), y0 = Math.Max(0, ry), x1 = Math.Min(W, rx + rw), y1 = Math.Min(H, ry + rh);
        List<double[]> hits = new List<double[]>();
        double mean = 0, tv = 0;
        foreach (double v in t) mean += v;
        mean /= n;
        double[,] z = new double[th, tw];
        for (int y = 0; y < th; y++)
            for (int x = 0; x < tw; x++) { z[y, x] = t[y, x] - mean; tv += z[y, x] * z[y, x]; }
        if (tv < 1) throw new ArgumentException("template has no pattern");
        if (x1 - x0 < tw || y1 - y0 < th) return hits;

        int cw = x1 - x0, ch = y1 - y0;
        double[,] s1 = new double[ch + 1, cw + 1], s2 = new double[ch + 1, cw + 1];
        for (int y = 0; y < ch; y++)
            for (int x = 0; x < cw; x++) {
                double v = g[y0 + y, x0 + x];
                s1[y + 1, x + 1] = v + s1[y, x + 1] + s1[y + 1, x] - s1[y, x];
                s2[y + 1, x + 1] = v * v + s2[y, x + 1] + s2[y + 1, x] - s2[y, x];
            }
        for (int y = 0; y + th <= ch; y++)
            for (int x = 0; x + tw <= cw; x++) {
                double s = s1[y + th, x + tw] - s1[y, x + tw] - s1[y + th, x] + s1[y, x];
                double q = s2[y + th, x + tw] - s2[y, x + tw] - s2[y + th, x] + s2[y, x];
                double v = q - s * s / n;
                // 濃淡の差が見本と大きく違う場所は、計算せずに飛ばす
                if (v < tv * 0.2 || v > tv * 5) continue;
                double c = 0;
                for (int j = 0; j < th; j++)
                    for (int i = 0; i < tw; i++) c += z[j, i] * g[y0 + y + j, x0 + x + i];
                c /= Math.Sqrt(v * tv);
                if (c >= min) hits.Add(new double[] { c, x0 + x, y0 + y });
            }
        hits.Sort(delegate(double[] a, double[] b) { return b[0].CompareTo(a[0]); });
        // 同じ場所の重なりは、最も一致度の高いものだけを残す
        List<double[]> kept = new List<double[]>();
        foreach (double[] a in hits) {
            bool near = false;
            foreach (double[] b in kept)
                if (Math.Abs(a[1] - b[1]) < tw / 2.0 && Math.Abs(a[2] - b[2]) < th / 2.0) { near = true; break; }
            if (!near) kept.Add(a);
        }
        return kept;
    }
}
"@
}

# Windows ランタイムの非同期処理を、終わるまで待って結果を受け取る
function Wait-WinRtOperation($Operation, [type]$ResultType) {
    if ($null -eq $script:WinRtAsTask) {
        $script:WinRtAsTask = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
            $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and
            $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
        } | Select-Object -First 1
    }
    $task = $script:WinRtAsTask.MakeGenericMethod($ResultType).Invoke($null, @($Operation))
    $task.Wait()
    $task.Result
}

# 画像の文字を読み取り、行ごとに { Words = @({ Text, X, Y, Width, Height }, ...) } を返す
function Get-OcrLine([string]$ImagePath, [string]$Language = 'ja') {
    if ($PSVersionTable.PSVersion.Major -ge 6) {
        throw 'Windows PowerShell 5.1（powershell.exe）で実行してください'
    }
    Add-Type -AssemblyName System.Runtime.WindowsRuntime
    $null = [Windows.Media.Ocr.OcrEngine, Windows.Foundation, ContentType = WindowsRuntime]
    $null = [Windows.Storage.StorageFile, Windows.Storage, ContentType = WindowsRuntime]
    $null = [Windows.Graphics.Imaging.BitmapDecoder, Windows.Graphics, ContentType = WindowsRuntime]
    $null = [Windows.Globalization.Language, Windows.Globalization, ContentType = WindowsRuntime]

    $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage([Windows.Globalization.Language]::new($Language))
    if ($null -eq $engine) {
        throw "OCR の言語 '$Language' が使えません。Windows の「設定」で、言語と光学式文字認識の機能を追加してください"
    }

    $file = Wait-WinRtOperation ([Windows.Storage.StorageFile]::GetFileFromPathAsync($ImagePath)) ([Windows.Storage.StorageFile])
    $stream = Wait-WinRtOperation ($file.OpenAsync([Windows.Storage.FileAccessMode]::Read)) ([Windows.Storage.Streams.IRandomAccessStream])
    $bitmap = $null
    try {
        $decoder = Wait-WinRtOperation ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($stream)) ([Windows.Graphics.Imaging.BitmapDecoder])
        $max = [Windows.Media.Ocr.OcrEngine]::MaxImageDimension
        if ($decoder.PixelWidth -gt $max -or $decoder.PixelHeight -gt $max) {
            throw "画像が大きすぎて読み取れません: $($decoder.PixelWidth)x$($decoder.PixelHeight)（上限: 縦横それぞれ $max）"
        }
        $bitmap = Wait-WinRtOperation ($decoder.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
        $result = Wait-WinRtOperation ($engine.RecognizeAsync($bitmap)) ([Windows.Media.Ocr.OcrResult])
    } finally {
        if ($null -ne $bitmap) { $bitmap.Dispose() }
        $stream.Dispose()
    }

    # Lines と Words は、一度パイプラインに流して1件ずつに分ける（そのまま foreach に渡すと分かれない）
    $result.Lines | ForEach-Object { $_ } | ForEach-Object {
        $words = @($_.Words | ForEach-Object { $_ } | ForEach-Object {
            $r = $_.BoundingRect
            [pscustomobject]@{ Text = $_.Text; X = $r.X; Y = $r.Y; Width = $r.Width; Height = $r.Height }
        })
        [pscustomobject]@{ Words = $words }
    }
}

# 単語の四角形をすべて含む範囲を求める（OCR の行には座標がないため）
function Get-WordBounds($Words) {
    $left = [double]::MaxValue; $top = [double]::MaxValue; $right = 0; $bottom = 0
    foreach ($w in $Words) {
        $left   = [Math]::Min($left, $w.X)
        $top    = [Math]::Min($top, $w.Y)
        $right  = [Math]::Max($right, $w.X + $w.Width)
        $bottom = [Math]::Max($bottom, $w.Y + $w.Height)
    }
    [pscustomobject]@{ X = [int]$left; Y = [int]$top; Width = [int]($right - $left); Height = [int]($bottom - $top) }
}

# 全角と半角の違いと、空白の有無を無視して比べるための形にする
function ConvertTo-MatchText([string]$Text) {
    return ($Text.Normalize([System.Text.NormalizationForm]::FormKC) -replace '\s', '')
}

# OCR の結果から文字を探し、一致した範囲を返す
#   exact: 行全体が一致 / contains: 行の一部が一致 / regex: 正規表現（行の一部でもよい）
function Find-ScreenText($Lines, [string]$Text, [string]$Match = 'exact') {
    if ($Match -notin 'exact', 'contains', 'regex') { throw "match の値が不正です: $Match（exact / contains / regex）" }
    $target = if ($Match -eq 'regex') { $Text } else { ConvertTo-MatchText $Text }
    if ($target -eq '') { throw '探す文字が空です' }

    foreach ($line in $Lines) {
        # 1文字ごとに、どの単語のものかを覚えておく
        $joined = New-Object System.Text.StringBuilder
        $owner = New-Object System.Collections.Generic.List[int]
        for ($i = 0; $i -lt $line.Words.Count; $i++) {
            $t = ConvertTo-MatchText $line.Words[$i].Text
            [void]$joined.Append($t)
            for ($k = 0; $k -lt $t.Length; $k++) { $owner.Add($i) }
        }
        $full = $joined.ToString()
        if ($Match -eq 'exact') {
            if ($full -ceq $target) { Get-WordBounds $line.Words }
            continue
        }
        $pattern = if ($Match -eq 'regex') { $target } else { [regex]::Escape($target) }
        foreach ($m in [regex]::Matches($full, $pattern)) {
            if ($m.Length -eq 0) { continue }
            Get-WordBounds $line.Words[$owner[$m.Index]..$owner[$m.Index + $m.Length - 1]]
        }
    }
}

# 画像の中から見本を探し、一致した範囲と一致度を返す
function Find-ScreenTemplate([string]$ImagePath, [string]$TemplatePath, $Region, [double]$MinScore = 0.8) {
    if (-not (Test-Path -LiteralPath $TemplatePath -PathType Leaf)) { throw "見本の画像がありません: $TemplatePath" }
    $image = [ScreenSearchNative]::LoadGray($ImagePath)
    $template = [ScreenSearchNative]::LoadGray((Resolve-Path -LiteralPath $TemplatePath).ProviderPath)
    $w = $template.GetLength(1); $h = $template.GetLength(0)
    if ($null -eq $Region) {
        $Region = [pscustomobject]@{ X = 0; Y = 0; Width = $image.GetLength(1); Height = $image.GetLength(0) }
    }
    foreach ($hit in [ScreenSearchNative]::Find($image, $template, $Region.X, $Region.Y, $Region.Width, $Region.Height, $MinScore)) {
        [pscustomobject]@{ X = [int]$hit[1]; Y = [int]$hit[2]; Width = $w; Height = $h; Score = [Math]::Round($hit[0], 3) }
    }
}

# 2つの範囲の重なりを求める（$null は「画面全体」）
function Join-Region($A, $B) {
    if ($null -eq $A) { return $B }
    if ($null -eq $B) { return $A }
    $x = [Math]::Max($A.X, $B.X); $y = [Math]::Max($A.Y, $B.Y)
    $right = [Math]::Min($A.X + $A.Width, $B.X + $B.Width); $bottom = [Math]::Min($A.Y + $A.Height, $B.Y + $B.Height)
    [pscustomobject]@{ X = $x; Y = $y; Width = [Math]::Max(0, $right - $x); Height = [Math]::Max(0, $bottom - $y) }
}

# 中心が範囲に入っているか
function Test-InRegion($Rect, $Region) {
    if ($null -eq $Region) { return $true }
    $cx = $Rect.X + $Rect.Width / 2; $cy = $Rect.Y + $Rect.Height / 2
    return ($cx -ge $Region.X -and $cx -lt $Region.X + $Region.Width -and $cy -ge $Region.Y -and $cy -lt $Region.Y + $Region.Height)
}
