<#
.SYNOPSIS
    指示ファイル（request.json）を読み込み、デスクトップ上でクリックやスクリーンショットを実行します。

.DESCRIPTION
    タスクスケジューラ（/IT 付きで登録した "RemoteAction" タスク）から起動される前提のスクリプトです。
    SSH や Claude Code は Session 0 で動くためデスクトップを操作できません。
    そこで、このスクリプトをログイン中ユーザーの画面上で動かして操作を代行します。

    request.json の例:
    {
      "id": "任意の識別子",
      "actions": [
        { "action": "click", "x": 1858, "y": 228 },
        { "action": "wait", "ms": 500 },
        { "action": "screenshot" }
      ]
    }

    actions を省略して、1つの操作をトップレベルに直接書くこともできます。
    { "action": "screenshot" }

    アクション:
      click      x, y（必須。全モニター撮影の画像上の座標） / button: left|right|middle（既定 left） / double: true|false
                 delayMs: クリック前の待ち時間 / returnCursor: クリック後にマウスを元の位置に戻す
      drag       x, y（開始）と toX, toY（終了）が必須 / button（既定 left）
                 steps: 途中の移動回数（既定 20） / durationMs: 移動にかける時間（既定 500）
                 holdMs: 押してから動き始めるまでの待ち時間（既定 200） / delayMs / returnCursor
      type      text: 入力する文字列（日本語可。改行は Enter、タブは Tab として送る）
                 intervalMs: 1文字ごとの間隔（既定 10）
      key        keys: "Enter" "Tab" "Esc" "Ctrl+A" "Shift+Tab" などのキー指定
                 ImeOff / ImeOn: 日本語入力をオフ / オンにする
      wait       ms: 待ち時間（既定 1000）
      screenshot mode: All|Primary（既定 All）
      ocr        全モニターを撮影し、文字と座標を CSV に書き出す（PC の中だけで処理する）
                 unit: Line|Word（既定 Line）
      find       画面から文字か見本の画像を探し、見つかった数を確かめる（違えば失敗し、残りの操作をしない）
                 findText: 探す文字 / match: exact|contains|regex（既定 exact。全角・半角と空白の違いは無視）
                 findTemplate: 見本の画像（PNG）のパス。名前だけなら templates フォルダーから探す / minScore: 一致度の下限（既定 0.8）
                 region: 探す範囲 { x, y, width, height } / rowOf: この文字と同じ高さだけを探す
                 waitMs: 見つかるまで待つ時間（既定 0） / expect: 期待する数（既定 1）
                 optional: true なら、数が違っても失敗にしない（結果の found で分かる）
      find_click find で1件に決まったら、その中心をクリックする（0件や複数なら押さない）
                 find の項目 + offsetX, offsetY / button / double / holdMs / returnCursor
      ink        region の中の暗い画素を数え、min 未満か max 超なら失敗する
                 nearText, match: region を、この文字の左上からの相対位置にする / darkness: 明るさの上限（既定 90）
      focused    フォーカスがある部品を調べる / assertName: 名前に含む文字 / assertType: Edit, Button など
                 assertWindow: 最前面のウィンドウのタイトルに含む文字

    実行結果は result.json に、履歴は remote-action.log に書き出します。
    読み込んだ request.json は二重実行を防ぐため last-request.json に移動します。

    設定（config.json。指示のたびに読み直す）:
      retentionDays    screenshots の画像と CSV を残す日数。常駐の開始時に古いものを削除する（既定 30。0 で削除しない）
      cursorRetryCount カーソルを動かせず、まだ押していないときに再試行する回数（既定 5）
      requestExpireSec 書かれてからこの秒数を過ぎた指示は実行しない（既定 60。0 で無効）
      clearTypedText   last-request.json に残る入力文字を伏せる（既定 true）

    常駐:
      起動すると、すぐには終了せず次の request.json を待ち続けます（起動とフォーカス移動の待ちをなくすため）。
      request.json の出現はファイル監視で即座に検知し、念のため一定間隔でも確認します。
        - 速いモード: FastIntervalMs（既定 1秒）おきに確認。FastCount 回（既定 10回）続けて指示がなければ遅いモードへ
        - 遅いモード: SlowIntervalMs（既定 10秒）おきに確認。SlowCount 回（既定 10回）続けて指示がなければ終了
        - 指示が来たら速いモードに戻る
      動いている間は data\resident.lock を開いたままにします。Invoke-RemoteAction.ps1 はこれを見て、
      止まっているときだけタスクを起動します。-Once を付けると、従来どおり1回だけ処理して終了します。
#>
param(
    [string]$RequestPath = (Join-Path $PSScriptRoot 'data\request.json'),
    [string]$ScreenshotDir = (Join-Path $PSScriptRoot 'screenshots'),
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.json'),

    # 1回だけ処理して終了する（常駐しない）
    [switch]$Once,

    # 常駐中の確認間隔と回数
    [int]$FastIntervalMs = 1000,
    [int]$FastCount = 10,
    [int]$SlowIntervalMs = 10000,
    [int]$SlowCount = 10
)

$ErrorActionPreference = 'Stop'

$workDir         = Split-Path $RequestPath -Parent
$resultPath      = Join-Path $workDir 'result.json'
$lastRequestPath = Join-Path $workDir 'last-request.json'
$logPath         = Join-Path $workDir 'remote-action.log'
$lockPath        = Join-Path $workDir 'resident.lock'
$screenshotScript = Join-Path $PSScriptRoot 'Take-Screenshot.ps1'
$ocrScript        = Join-Path $PSScriptRoot 'Get-OcrCsv.ps1'
$searchDir        = Join-Path $workDir 'work'
$templateDir      = Join-Path $PSScriptRoot 'templates'
. (Join-Path $PSScriptRoot 'Screen-Search.ps1')

if (-not (Test-Path $workDir)) {
    New-Item -ItemType Directory -Path $workDir | Out-Null
}

Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

public static class RemoteActionNative {
    [StructLayout(LayoutKind.Sequential)]
    struct MOUSEINPUT {
        public int dx;
        public int dy;
        public uint mouseData;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct KEYBDINPUT {
        public ushort wVk;
        public ushort wScan;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Explicit)]
    struct InputUnion {
        [FieldOffset(0)] public MOUSEINPUT mi;
        [FieldOffset(0)] public KEYBDINPUT ki;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct INPUT {
        public uint type;
        public InputUnion u;
    }

    const uint INPUT_MOUSE = 0;
    const uint INPUT_KEYBOARD = 1;
    const uint KEYEVENTF_EXTENDEDKEY = 0x0001;
    const uint KEYEVENTF_KEYUP = 0x0002;
    const uint KEYEVENTF_UNICODE = 0x0004;

    static void Send(INPUT[] inputs) {
        uint sent = SendInput((uint)inputs.Length, inputs, Marshal.SizeOf(typeof(INPUT)));
        if (sent != inputs.Length) {
            throw new Win32Exception(Marshal.GetLastWin32Error());
        }
    }

    static INPUT VkInput(ushort vk, bool up, bool extended) {
        INPUT i = new INPUT();
        i.type = INPUT_KEYBOARD;
        i.u.ki.wVk = vk;
        i.u.ki.dwFlags = (up ? KEYEVENTF_KEYUP : 0) | (extended ? KEYEVENTF_EXTENDEDKEY : 0);
        return i;
    }

    // 仮想キーを押す／離す
    public static void Key(ushort vk, bool up, bool extended) {
        Send(new INPUT[] { VkInput(vk, up, extended) });
    }

    // 1文字（UTF-16 の1単位）を Unicode で入力する
    public static void UnicodeChar(char c) {
        INPUT down = new INPUT();
        down.type = INPUT_KEYBOARD;
        down.u.ki.wScan = c;
        down.u.ki.dwFlags = KEYEVENTF_UNICODE;
        INPUT up = down;
        up.u.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
        Send(new INPUT[] { down, up });
    }

    [DllImport("user32.dll")]
    static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern int GetWindowText(IntPtr hWnd, System.Text.StringBuilder text, int maxCount);

    // 最前面のウィンドウのタイトル
    public static string ForegroundTitle() {
        System.Text.StringBuilder s = new System.Text.StringBuilder(512);
        GetWindowText(GetForegroundWindow(), s, s.Capacity);
        return s.ToString();
    }

    [DllImport("user32.dll")]
    public static extern bool SetProcessDPIAware();

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetCursorPos(int x, int y);

    [DllImport("user32.dll", SetLastError = true)]
    static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);

    // ボタンを押す、または離すだけの入力を1つ送る
    public static void MouseButton(uint flag) {
        INPUT[] inputs = new INPUT[1];
        inputs[0].type = INPUT_MOUSE;
        inputs[0].u.mi.dwFlags = flag;
        Send(inputs);
    }

    const uint MOUSEEVENTF_MOVE = 0x0001;
    const uint MOUSEEVENTF_VIRTUALDESK = 0x4000;
    const uint MOUSEEVENTF_ABSOLUTE = 0x8000;

    // 画面座標 (x, y) へ、実際のマウスに近い移動イベントで動かす
    // 座標は仮想スクリーン（全モニター）基準の 0〜65535 に正規化して送る
    public static void MoveTo(int x, int y, int vsX, int vsY, int vsW, int vsH) {
        INPUT[] inputs = new INPUT[1];
        inputs[0].type = INPUT_MOUSE;
        inputs[0].u.mi.dx = (int)Math.Round((x - vsX) * 65535.0 / Math.Max(vsW - 1, 1));
        inputs[0].u.mi.dy = (int)Math.Round((y - vsY) * 65535.0 / Math.Max(vsH - 1, 1));
        inputs[0].u.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
        Send(inputs);
    }
}
'@

# スクリーンショット画像のピクセル座標と、クリック座標を一致させる
[void][RemoteActionNative]::SetProcessDPIAware()
Add-Type -AssemblyName System.Windows.Forms

$buttonFlags = @{
    left   = @(0x0002, 0x0004)
    right  = @(0x0008, 0x0010)
    middle = @(0x0020, 0x0040)
}

function Write-Log([string]$Message) {
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff') $Message"
    $line | Out-File -FilePath $logPath -Append -Encoding utf8
}

# 設定ファイル（config.json）の既定値と範囲
$configDefaults = [ordered]@{ retentionDays = 30; cursorRetryCount = 5; requestExpireSec = 60; clearTypedText = $true }
$configMax      = @{ retentionDays = 36500; cursorRetryCount = 20; requestExpireSec = 86400 }
$script:LastConfigWarning = ''

# 設定を読み込む。ファイルや項目がなければ既定値を使う。
# 不正な値も既定値にするが、retentionDays だけは $null（自動削除をしない）にする。
function Read-Config {
    $config = @{}
    foreach ($k in $configDefaults.Keys) { $config[$k] = $configDefaults[$k] }
    $warnings = @()

    if (Test-Path -LiteralPath $ConfigPath) {
        $json = $null
        try {
            $json = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        } catch { }
        if ($json -isnot [System.Management.Automation.PSCustomObject]) {
            $warnings += '設定ファイルを読み取れません。自動削除はせず、ほかは既定値を使います'
            $config.retentionDays = $null
        } else {
            foreach ($p in $json.PSObject.Properties) {
                $k = $p.Name
                if (-not $configDefaults.Contains($k)) {
                    $warnings += "不明な設定項目です: $k"
                    continue
                }
                $valid = if ($k -eq 'clearTypedText') {
                    $p.Value -is [bool]
                } else {
                    ($p.Value -is [int] -or $p.Value -is [long]) -and $p.Value -ge 0 -and $p.Value -le $configMax[$k]
                }
                if ($valid) {
                    $config[$k] = $p.Value
                } elseif ($k -eq 'retentionDays') {
                    $warnings += "$k の値が不正です。自動削除はしません"
                    $config[$k] = $null
                } else {
                    $warnings += "$k の値が不正です。既定値（$($configDefaults[$k])）を使います"
                }
            }
        }
    }

    # 指示のたびに読むので、同じ警告は繰り返し記録しない
    $text = $warnings -join ' / '
    if ($text -and $text -ne $script:LastConfigWarning) { Write-Log "設定の警告: $text" }
    $script:LastConfigWarning = $text
    return $config
}

# 保持日数を過ぎた画像と CSV を削除する。失敗しても操作は続ける
function Remove-OldCapture($Days) {
    if ($null -eq $Days -or $Days -le 0 -or -not (Test-Path -LiteralPath $ScreenshotDir)) { return }
    $limit = (Get-Date).AddDays(-$Days)
    $deleted = 0; $failed = 0
    try {
        # Take-Screenshot.ps1 が付ける名前のファイルだけを対象にする（サブフォルダーは見ない）
        $old = @(Get-ChildItem -LiteralPath $ScreenshotDir -File | Where-Object {
            $_.Name -match '^screenshot_\d{8}_\d{6}_\d{3}\.(png|jpg|bmp|csv)$' -and $_.LastWriteTime -lt $limit
        })
        foreach ($f in $old) {
            try { Remove-Item -LiteralPath $f.FullName -Confirm:$false; $deleted++ } catch { $failed++ }
        }
    } catch {
        Write-Log "自動削除のエラー: $($_.Exception.Message)"
    }
    if ($deleted -or $failed) { Write-Log "自動削除: ${Days}日を過ぎたファイル 削除=$deleted 失敗=$failed" }
}

# last-request.json に残る入力文字（text）を文字数に置き換える。$Raw が JSON でなければ中身を残さない
function Hide-TypedText([string]$Raw) {
    try {
        try {
            $copy = $Raw | ConvertFrom-Json
            $items = @(if ($copy.PSObject.Properties.Name -contains 'actions') { $copy.actions } else { $copy })
            $hidden = $false
            foreach ($a in $items) {
                if ($null -ne $a -and $a.PSObject.Properties.Name -contains 'text') {
                    $a.text = "（$(([string]$a.text).Length) 文字）"
                    $hidden = $true
                }
            }
            if (-not $hidden) { return }
            $safe = $copy | ConvertTo-Json -Depth 5
        } catch {
            $safe = '{ "note": "JSON として読み取れない指示だったため、中身を残していません" }'
        }
        $safe | Out-File -LiteralPath $lastRequestPath -Encoding utf8
    } catch {
        # 書き換えられないときは、平文を残さないようにファイルごと消す
        Write-Log "last-request.json を書き換えられないため削除します: $($_.Exception.Message)"
        Remove-Item -LiteralPath $lastRequestPath -Force -Confirm:$false
    }
}

function Get-Prop($Obj, [string]$Name, $Default) {
    if ($Obj.PSObject.Properties.Name -contains $Name -and $null -ne $Obj.$Name) {
        return $Obj.$Name
    }
    return $Default
}

# x, y は全モニター撮影（mode=All）の画像上の座標。
# 画像の左上 (0,0) は仮想スクリーンの左上（メインより左・上にモニターがあると負の座標）に当たるので、
# その分を足して実際の画面座標に変換する。
function Convert-ImageToScreen($ImgX, $ImgY) {
    $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $ix = [int]$ImgX
    $iy = [int]$ImgY
    if ($ix -lt 0 -or $iy -lt 0 -or $ix -ge $vs.Width -or $iy -ge $vs.Height) {
        throw "座標 ($ix, $iy) が画像の範囲外です（全モニター画像: $($vs.Width)x$($vs.Height)）"
    }
    return [pscustomobject]@{ ImgX = $ix; ImgY = $iy; X = $ix + $vs.X; Y = $iy + $vs.Y }
}

function Get-Button($A) {
    $button = ([string](Get-Prop $A 'button' 'left')).ToLower()
    if (-not $buttonFlags.ContainsKey($button)) {
        throw "button の値が不正です: $button（left / right / middle）"
    }
    return $button
}

function Test-CursorAt([int]$X, [int]$Y) {
    $c = [System.Windows.Forms.Cursor]::Position
    return ($c.X -eq $X -and $c.Y -eq $Y)
}

# カーソルを動かし、本当に目的の位置へ移ったことを確かめる。
# SetCursorPos は、成功を返しても実際には動いていないことがある（リモート接続中など）。
function Move-CursorVerified([int]$X, [int]$Y) {
    $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
    foreach ($try in 1..3) {
        [void][RemoteActionNative]::SetCursorPos($X, $Y)
        Start-Sleep -Milliseconds 50
        if (Test-CursorAt $X $Y) { return }
        # 別の方式（移動イベント）でも試す
        [RemoteActionNative]::MoveTo($X, $Y, $vs.X, $vs.Y, $vs.Width, $vs.Height)
        Start-Sleep -Milliseconds 50
        if (Test-CursorAt $X $Y) { return }
    }
    $c = [System.Windows.Forms.Cursor]::Position
    throw "カーソルを ($X, $Y) へ動かせませんでした（現在位置: $($c.X), $($c.Y)）。クリックはしていません"
}

# 押す → holdMs 待つ → 離す
function Send-Click($Flags, [int]$HoldMs) {
    [RemoteActionNative]::MouseButton($Flags[0])
    try {
        if ($HoldMs -gt 0) { Start-Sleep -Milliseconds $HoldMs }
    } finally {
        # 途中で失敗しても、ボタンが押されたままにならないように必ず離す
        [RemoteActionNative]::MouseButton($Flags[1])
    }
}

function Invoke-Click($A) {
    if ($null -eq (Get-Prop $A 'x' $null) -or $null -eq (Get-Prop $A 'y' $null)) {
        throw 'click には x と y が必要です'
    }
    $p = Convert-ImageToScreen $A.x $A.y
    $imgX = $p.ImgX; $imgY = $p.ImgY
    $x = $p.X; $y = $p.Y

    $button = Get-Button $A
    $double       = [bool](Get-Prop $A 'double' $false)
    $holdMs       = [Math]::Max(0, [int](Get-Prop $A 'holdMs' 80))
    $delayMs      = [int](Get-Prop $A 'delayMs' 0)
    $returnCursor = [bool](Get-Prop $A 'returnCursor' $false)

    # 1回目に押してから2回目に押すまでが判定時間を超えると、ダブルクリックにならない
    $doubleClickMs = [System.Windows.Forms.SystemInformation]::DoubleClickTime
    if ($double -and $holdMs + 100 -ge $doubleClickMs) {
        throw "holdMs が長すぎてダブルクリックになりません: $holdMs（Windows の判定時間: $doubleClickMs ミリ秒）"
    }

    if ($delayMs -gt 0) { Start-Sleep -Milliseconds $delayMs }

    $original = [System.Windows.Forms.Cursor]::Position

    # 押す前の失敗だけを再試行する。押した後の失敗は、二重クリックになるおそれがあるので再試行しない
    $maxRetries = [int]$script:Config.cursorRetryCount
    $retries = 0
    while ($true) {
        try {
            Move-CursorVerified $x $y
            break
        } catch {
            if ($retries -ge $maxRetries) { throw }
            $retries++
            Start-Sleep -Milliseconds 300
        }
    }

    $flags = $buttonFlags[$button]
    Send-Click $flags $holdMs
    if ($double) {
        Start-Sleep -Milliseconds 50
        Send-Click $flags $holdMs
    }
    if (-not (Test-CursorAt $x $y)) {
        $c = [System.Windows.Forms.Cursor]::Position
        throw "クリック中にカーソルが ($x, $y) から ($($c.X), $($c.Y)) へ動きました。クリックが効いたかどうかは画面で確認してください"
    }

    if ($returnCursor) {
        Start-Sleep -Milliseconds 100
        [void][RemoteActionNative]::SetCursorPos($original.X, $original.Y)
    }

    return [ordered]@{ x = $imgX; y = $imgY; screenX = $x; screenY = $y; button = $button; double = $double; holdMs = $holdMs; retries = $retries }
}

function Invoke-Drag($A) {
    foreach ($n in 'x', 'y', 'toX', 'toY') {
        if ($null -eq (Get-Prop $A $n $null)) { throw 'drag には x, y, toX, toY が必要です' }
    }
    $from = Convert-ImageToScreen $A.x $A.y
    $to   = Convert-ImageToScreen $A.toX $A.toY
    $button = Get-Button $A

    $steps        = [Math]::Max(1, [int](Get-Prop $A 'steps' 20))
    $durationMs   = [Math]::Max(0, [int](Get-Prop $A 'durationMs' 500))
    $holdMs       = [Math]::Max(0, [int](Get-Prop $A 'holdMs' 200))
    $delayMs      = [int](Get-Prop $A 'delayMs' 0)
    $returnCursor = [bool](Get-Prop $A 'returnCursor' $false)

    if ($delayMs -gt 0) { Start-Sleep -Milliseconds $delayMs }

    $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $original = [System.Windows.Forms.Cursor]::Position
    $flags = $buttonFlags[$button]

    [RemoteActionNative]::MoveTo($from.X, $from.Y, $vs.X, $vs.Y, $vs.Width, $vs.Height)
    Start-Sleep -Milliseconds 50

    [RemoteActionNative]::MouseButton($flags[0])
    try {
        if ($holdMs -gt 0) { Start-Sleep -Milliseconds $holdMs }

        $dx = $to.X - $from.X
        $dy = $to.Y - $from.Y
        $dist = [Math]::Sqrt($dx * $dx + $dy * $dy)
        # ドラッグ開始のしきい値（数ピクセル）を超えるため、まず目的の方向へ少しだけ動かす
        if ($dist -gt 8) {
            $nx = $from.X + [int][Math]::Round($dx * 4 / $dist)
            $ny = $from.Y + [int][Math]::Round($dy * 4 / $dist)
            [RemoteActionNative]::MoveTo($nx, $ny, $vs.X, $vs.Y, $vs.Width, $vs.Height)
            Start-Sleep -Milliseconds 30
        }

        $stepMs = [int]($durationMs / $steps)
        for ($i = 1; $i -le $steps; $i++) {
            $px = $from.X + [int][Math]::Round($dx * $i / $steps)
            $py = $from.Y + [int][Math]::Round($dy * $i / $steps)
            [RemoteActionNative]::MoveTo($px, $py, $vs.X, $vs.Y, $vs.Width, $vs.Height)
            if ($stepMs -gt 0) { Start-Sleep -Milliseconds $stepMs }
        }
        # 正規化の丸めで1ピクセルずれることがあるので、最後は SetCursorPos で正確に合わせる
        [void][RemoteActionNative]::SetCursorPos($to.X, $to.Y)
        Start-Sleep -Milliseconds 100
    } finally {
        # 途中で失敗しても、ボタンが押されたままにならないように必ず離す
        [RemoteActionNative]::MouseButton($flags[1])
    }

    if ($returnCursor) {
        Start-Sleep -Milliseconds 100
        [void][RemoteActionNative]::SetCursorPos($original.X, $original.Y)
    }

    return [ordered]@{
        x = $from.ImgX; y = $from.ImgY; toX = $to.ImgX; toY = $to.ImgY
        screenX = $from.X; screenY = $from.Y; screenToX = $to.X; screenToY = $to.Y
        button = $button; steps = $steps; durationMs = $durationMs
    }
}

# キー名の別名（System.Windows.Forms.Keys の名前に変換する）
$keyAliases = @{
    esc = 'Escape'; backspace = 'Back'; bs = 'Back'; del = 'Delete'; ins = 'Insert'
    ctrl = 'ControlKey'; control = 'ControlKey'; shift = 'ShiftKey'; alt = 'Menu'; win = 'LWin'
    pgup = 'PageUp'; pgdn = 'PageDown'; return = 'Enter'
    imeon = '22'; imeoff = '26'   # 日本語入力のオン・オフ（VK_IME_ON / VK_IME_OFF）
}
# 拡張キー（正しく動かすために KEYEVENTF_EXTENDEDKEY が必要なキー）
$extendedKeys = @('Insert', 'Delete', 'Home', 'End', 'PageUp', 'PageDown', 'Up', 'Down', 'Left', 'Right', 'LWin', 'RWin')

function Resolve-Key([string]$Name) {
    $n = $Name.Trim()
    if ($keyAliases.ContainsKey($n.ToLower())) { $n = $keyAliases[$n.ToLower()] }
    elseif ($n -match '^[0-9]$') { $n = "D$n" }
    try {
        $k = [System.Windows.Forms.Keys]([Enum]::Parse([System.Windows.Forms.Keys], $n, $true))
    } catch {
        throw "不明なキー名です: '$Name'"
    }
    $name = $k.ToString()
    return [pscustomobject]@{ Vk = [uint16]([int]$k -band 0xFFFF); Extended = ($extendedKeys -contains $name) }
}

# "Ctrl+A" "Shift+Tab" "Enter" のような指定を押して離す
function Invoke-KeyCombo([string]$Combo) {
    $parts = $Combo -split '\+' | Where-Object { $_ -ne '' }
    if ($parts.Count -eq 0) { throw 'キーの指定が空です' }
    $keys = @($parts | ForEach-Object { Resolve-Key $_ })
    try {
        foreach ($k in $keys) {
            [RemoteActionNative]::Key($k.Vk, $false, $k.Extended)
            Start-Sleep -Milliseconds 20
        }
    } finally {
        # 押したキーは逆順で必ず離す（修飾キーが押されたままにならないように）
        for ($i = $keys.Count - 1; $i -ge 0; $i--) {
            [RemoteActionNative]::Key($keys[$i].Vk, $true, $keys[$i].Extended)
            Start-Sleep -Milliseconds 20
        }
    }
}

function Invoke-Type($A) {
    $text = [string](Get-Prop $A 'text' '')
    if ($text -eq '') { throw 'type には text が必要です' }
    $intervalMs = [int](Get-Prop $A 'intervalMs' 10)

    foreach ($c in $text.ToCharArray()) {
        switch ($c) {
            "`r" { continue }
            "`n" { Invoke-KeyCombo 'Enter' }
            "`t" { Invoke-KeyCombo 'Tab' }
            default { [RemoteActionNative]::UnicodeChar($c) }
        }
        if ($intervalMs -gt 0) { Start-Sleep -Milliseconds $intervalMs }
    }
    return [ordered]@{ length = $text.Length }
}

# 探すための一時的な撮影。成功したら Clear-WorkCapture で消し、失敗したときだけ screenshots に残す
function New-WorkCapture {
    return [string](& $screenshotScript -Mode All -OutDir $searchDir -PassThru 6>$null)
}

function Clear-WorkCapture([string]$File) {
    if ($File -and (Test-Path -LiteralPath $File)) { Remove-Item -LiteralPath $File -Confirm:$false -ErrorAction SilentlyContinue }
}

function Save-WorkCapture([string]$File) {
    if (-not (Test-Path -LiteralPath $ScreenshotDir)) { New-Item -ItemType Directory -Path $ScreenshotDir | Out-Null }
    $dest = Join-Path $ScreenshotDir (Split-Path $File -Leaf)
    Move-Item -LiteralPath $File -Destination $dest
    return $dest
}

function Get-RegionProp($A) {
    $r = Get-Prop $A 'region' $null
    if ($null -eq $r) { return $null }
    foreach ($n in 'x', 'y', 'width', 'height') {
        if ($null -eq (Get-Prop $r $n $null)) { throw 'region には x, y, width, height が必要です' }
    }
    return [pscustomobject]@{ X = [int]$r.x; Y = [int]$r.y; Width = [int]$r.width; Height = [int]$r.height }
}

# 見本の画像の指定が名前だけなら、templates フォルダーのファイルとみなす
function Resolve-TemplatePath([string]$Path) {
    if ($Path -and $Path -notmatch '[\\/:]') { return (Join-Path $templateDir $Path) }
    return $Path
}

# 撮影した画像を1回調べる。RowOk は、rowOf の行が1件に決まったか（指定がなければ $true）
function Search-Capture($A, [string]$File) {
    $findText = [string](Get-Prop $A 'findText' '')
    $findTemplate = Resolve-TemplatePath ([string](Get-Prop $A 'findTemplate' ''))
    $rowOf = [string](Get-Prop $A 'rowOf' '')
    $region = Get-RegionProp $A

    $lines = @()
    if ($findText -or $rowOf) { $lines = @(Get-OcrLine $File) }

    if ($rowOf) {
        $row = @(Find-ScreenText $lines $rowOf 'exact' | Where-Object { Test-InRegion $_ $region })
        if ($row.Count -ne 1) { return @{ RowOk = $false; Hits = @() } }
        # 行の文字の中心から上下に帯を取る。見本の高さが収まるようにする
        $half = $row[0].Height * 1.5
        if ($findTemplate) {
            $img = [System.Drawing.Image]::FromFile((Resolve-Path -LiteralPath $findTemplate).ProviderPath)
            try { $half = [Math]::Max($half, $img.Height * 0.75) } finally { $img.Dispose() }
        }
        $half = [int]$half
        $center = $row[0].Y + [int]($row[0].Height / 2)
        $band = [pscustomobject]@{ X = 0; Y = $center - $half; Width = 100000; Height = $half * 2 }
        $region = Join-Region $band $region
    }

    if ($findTemplate) {
        $hits = @(Find-ScreenTemplate $File $findTemplate $region ([double](Get-Prop $A 'minScore' 0.8)))
    } else {
        $hits = @(Find-ScreenText $lines $findText ([string](Get-Prop $A 'match' 'exact')) | Where-Object { Test-InRegion $_ $region })
    }
    return @{ RowOk = $true; Hits = $hits }
}

# 文字（findText）または見本の画像（findTemplate）を探し、件数を確かめる。
# 結果は $Step に入れる（失敗したときも、件数と画像の場所を返せるように）。画面の文字は残さない。
function Invoke-Find($A, $Step, [switch]$MustBeOne) {
    if ([bool](Get-Prop $A 'findText' '') -eq [bool](Get-Prop $A 'findTemplate' '')) {
        throw 'findText か findTemplate の、どちらか一方を指定してください'
    }
    $expect = if ($MustBeOne) { 1 } else { [int](Get-Prop $A 'expect' 1) }
    $optional = (-not $MustBeOne) -and [bool](Get-Prop $A 'optional' $false)
    $deadline = (Get-Date).AddMilliseconds([int](Get-Prop $A 'waitMs' 0))

    $file = $null
    try {
        while ($true) {
            $file = New-WorkCapture
            $found = Search-Capture $A $file
            $hits = @($found.Hits)
            $ok = $found.RowOk -and $hits.Count -eq $expect
            if ($ok -or (Get-Date) -ge $deadline) { break }
            Clear-WorkCapture $file
            $file = $null
            Start-Sleep -Milliseconds 500
        }

        $Step.found = $ok
        $Step.count = $hits.Count
        if ($hits.Count -eq 1) {
            foreach ($n in 'X', 'Y', 'Width', 'Height') { $Step[$n.ToLower()] = $hits[0].$n }
            if ($null -ne $hits[0].PSObject.Properties['Score']) { $Step.score = $hits[0].Score }
        } elseif ($hits.Count -gt 1) {
            $Step.matches = @($hits | Select-Object -First 20 | ForEach-Object { "$($_.X),$($_.Y),$($_.Width),$($_.Height)" })
        }
        if (-not $ok -and -not $optional) {
            $Step.file = Save-WorkCapture $file
            if (-not $found.RowOk) { throw 'rowOf の行が1件に決まりません' }
            throw "見つかった数が違います: $($hits.Count) 件（期待: $expect 件）"
        }
        if ($hits.Count -eq 1) { return $hits[0] }
    } finally {
        Clear-WorkCapture $file
    }
}

function Invoke-FindClick($A, $Step) {
    $hit = Invoke-Find $A $Step -MustBeOne
    $click = [ordered]@{
        x = $hit.X + [int]($hit.Width / 2) + [int](Get-Prop $A 'offsetX' 0)
        y = $hit.Y + [int]($hit.Height / 2) + [int](Get-Prop $A 'offsetY' 0)
    }
    foreach ($n in 'button', 'double', 'holdMs', 'returnCursor') {
        $v = Get-Prop $A $n $null
        if ($null -ne $v) { $click[$n] = $v }
    }
    $info = Invoke-Click ([pscustomobject]$click)
    $Step.clickX = $info.x
    $Step.clickY = $info.y
    $Step.retries = $info.retries
}

# 範囲の中の暗い画素を数える（入力欄が空かどうかなどの確認用）。
# nearText を指定すると、region はその文字の左上からの相対位置になる
function Invoke-Ink($A, $Step) {
    $region = Get-RegionProp $A
    if ($null -eq $region) { throw 'ink には region が必要です' }
    $file = $null
    $ok = $false
    try {
        $file = New-WorkCapture
        $near = [string](Get-Prop $A 'nearText' '')
        if ($near) {
            $hits = @(Find-ScreenText @(Get-OcrLine $file) $near ([string](Get-Prop $A 'match' 'exact')))
            if ($hits.Count -ne 1) { throw "nearText が1件に決まりません: $($hits.Count) 件" }
            $region.X += $hits[0].X
            $region.Y += $hits[0].Y
        }
        $gray = [ScreenSearchNative]::LoadGray($file)
        if ($region.X -lt 0 -or $region.Y -lt 0 -or $region.X + $region.Width -gt $gray.GetLength(1) -or $region.Y + $region.Height -gt $gray.GetLength(0)) {
            throw '調べる範囲が画面からはみ出しています'
        }
        $pixels = [ScreenSearchNative]::CountDark($gray, $region.X, $region.Y, $region.Width, $region.Height, [double](Get-Prop $A 'darkness' 90))
        $Step.pixels = $pixels
        $min = [int](Get-Prop $A 'min' 0)
        $max = [int](Get-Prop $A 'max' ([int]::MaxValue))
        if ($pixels -lt $min -or $pixels -gt $max) { throw "暗い画素の数が範囲外です: $pixels（最小: $min / 最大: $max）" }
        $ok = $true
    } finally {
        if (-not $ok -and $file) { $Step.file = Save-WorkCapture $file }
        Clear-WorkCapture $file
    }
}

# フォーカスがある部品を UI Automation で調べる。名前や入力値そのものは返さない
function Invoke-Focused($A, $Step) {
    $window = [string](Get-Prop $A 'assertWindow' '')
    if ($window) {
        $title = ConvertTo-MatchText ([RemoteActionNative]::ForegroundTitle())
        $Step.windowMatched = $title.Contains((ConvertTo-MatchText $window))
        if (-not $Step.windowMatched) { throw '最前面のウィンドウが違います' }
        # ウィンドウだけを確かめるときは、部品は調べない
        if (-not (Get-Prop $A 'assertName' '') -and -not (Get-Prop $A 'assertType' '')) { return }
    }
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
    $e = [System.Windows.Automation.AutomationElement]::FocusedElement
    if ($null -eq $e) { throw 'フォーカスがある部品を取得できません' }
    $type = $e.Current.ControlType.ProgrammaticName -replace '^ControlType\.', ''
    $Step.type = $type
    $pattern = $null
    if ($e.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$pattern)) {
        $Step.empty = [string]::IsNullOrEmpty($pattern.Current.Value)
    }
    $name = [string](Get-Prop $A 'assertName' '')
    if ($name) {
        $actual = ConvertTo-MatchText ([string]$e.Current.Name)
        $Step.nameMatched = $actual.Contains((ConvertTo-MatchText $name))
        if (-not $Step.nameMatched) { throw 'フォーカスがある部品の名前が違います' }
    }
    $expectType = [string](Get-Prop $A 'assertType' '')
    if ($expectType -and $expectType -ne $type) { throw "フォーカスがある部品の種類が違います: $type（期待: $expectType）" }
}

function Save-Result($Result) {
    $tmp = "$resultPath.tmp"
    $Result | ConvertTo-Json -Depth 5 | Out-File -FilePath $tmp -Encoding utf8
    Move-Item -Path $tmp -Destination $resultPath -Force
}

# 指示ファイルを1つ処理して result.json を書き出す。結果（成功したか）は $script:LastRequestOk に入れる
function Invoke-Request {
    $startedAt = Get-Date
    $requestId = $null
    $steps     = New-Object System.Collections.ArrayList
    $allOk     = $true
    $topError  = $null

    try {
        $script:Config = Read-Config
        if (-not (Test-Path $RequestPath)) {
            throw "指示ファイルがありません: $RequestPath"
        }

        # 二重実行を防ぐため、先に移動してから読み込む（更新日時は、移動しても書かれたときのまま）
        Move-Item -Path $RequestPath -Destination $lastRequestPath -Force
        $raw       = Get-Content -Path $lastRequestPath -Raw -Encoding UTF8
        $writtenAt = (Get-Item -LiteralPath $lastRequestPath).LastWriteTime
        if ($script:Config.clearTypedText) { Hide-TypedText $raw }

        try {
            $request = $raw | ConvertFrom-Json
        } catch {
            # 元のエラーには指示の全文が入ることがあるので、そのまま記録しない
            throw '指示ファイルを JSON として読み取れません'
        }
        $requestId = Get-Prop $request 'id' $null

        # 時間切れになった指示が残っていて、後から実行されるのを防ぐ
        $ageSec = [int]($startedAt - $writtenAt).TotalSeconds
        $expireSec = $script:Config.requestExpireSec
        if ($expireSec -gt 0 -and $ageSec -gt $expireSec) {
            throw "指示が古いため実行しませんでした（$ageSec 秒前に作成。期限: $expireSec 秒）"
        }
        # 全体を @() で囲む（if 式の結果は要素1つの配列が単一の値に展開され、Count が取れなくなるため）
        $actions   = @(if ($request.PSObject.Properties.Name -contains 'actions') { $request.actions } else { $request })

        Write-Log "開始 id=$requestId 操作数=$($actions.Count)"

        foreach ($a in $actions) {
            $name = [string](Get-Prop $a 'action' '')
            $step = [ordered]@{ action = $name; success = $false }
            try {
                switch ($name) {
                    'click' {
                        $info = Invoke-Click $a
                        foreach ($k in $info.Keys) { $step[$k] = $info[$k] }
                    }
                    'drag' {
                        $info = Invoke-Drag $a
                        foreach ($k in $info.Keys) { $step[$k] = $info[$k] }
                    }
                    'type' {
                        $info = Invoke-Type $a
                        foreach ($k in $info.Keys) { $step[$k] = $info[$k] }
                    }
                    'key' {
                        $combo = [string](Get-Prop $a 'keys' '')
                        Invoke-KeyCombo $combo
                        $step.keys = $combo
                    }
                    'wait' {
                        $ms = [int](Get-Prop $a 'ms' 1000)
                        Start-Sleep -Milliseconds $ms
                        $step.ms = $ms
                    }
                    'screenshot' {
                        $mode = [string](Get-Prop $a 'mode' 'All')
                        $file = & $screenshotScript -Mode $mode -OutDir $ScreenshotDir -PassThru
                        $step.file = [string]$file
                    }
                    'ocr' {
                        $unit = [string](Get-Prop $a 'unit' 'Line')
                        # CSV の座標をそのままクリックに使えるように、必ず全モニターを撮影する
                        $file = [string](& $screenshotScript -Mode All -OutDir $ScreenshotDir -PassThru)
                        $step.file = $file
                        $ocr = & $ocrScript -Path $file -Unit $unit -PassThru
                        # 読み取った文字は結果やログに残さず、CSV の場所と件数だけを返す
                        $step.csv = [string]$ocr.Csv
                        $step.count = [int]$ocr.Count
                    }
                    'find' { [void](Invoke-Find $a $step) }
                    'find_click' { Invoke-FindClick $a $step }
                    'ink' { Invoke-Ink $a $step }
                    'focused' { Invoke-Focused $a $step }
                    default {
                        throw "不明なアクションです: '$name'（click / drag / type / key / wait / screenshot / ocr / find / find_click / ink / focused）"
                    }
                }
                $step.success = $true
            } catch {
                $step.error = $_.Exception.Message
                $allOk = $false
            }

            [void]$steps.Add([pscustomobject]$step)
            $detail = ($step.GetEnumerator() | Where-Object { $_.Key -ne 'action' } | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' '
            Write-Log "  $name $detail"

            # 失敗したら残りの操作は実行しない
            if (-not $step.success) { break }
        }
    } catch {
        $topError = $_.Exception.Message
        $allOk = $false
        Write-Log "エラー: $topError"
    }

    $result = [ordered]@{
        id         = $requestId
        success    = $allOk
        startedAt  = $startedAt.ToString('o')
        finishedAt = (Get-Date).ToString('o')
        error      = $topError
        steps      = @($steps)
    }
    Save-Result $result
    Write-Log "終了 id=$requestId success=$allOk"
    $script:LastRequestOk = $allOk
}

# 常駐の目印（resident.lock）を排他で開く。呼び出し側が確認のため一瞬開いていることがあるので、少し再試行する
function Open-ResidentLock {
    for ($i = 0; $i -lt 10; $i++) {
        try {
            return [System.IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None')
        } catch {
            Start-Sleep -Milliseconds 100
        }
    }
    return $null
}

if ($Once) {
    $script:LastRequestOk = $false
    Invoke-Request
    if (-not $script:LastRequestOk) { exit 1 }
    exit 0
}

$lock = Open-ResidentLock
if ($null -eq $lock) {
    # すでに別の常駐プロセスが動いている（そちらが指示を処理する）
    Write-Log "常駐: 別のプロセスが動いているため終了 pid=$PID"
    exit 0
}

$watcher = New-Object System.IO.FileSystemWatcher -ArgumentList $workDir, (Split-Path $RequestPath -Leaf)
# 呼び出し側は .tmp に書いてから名前を変えるので、作成と名前変更の両方を監視する
$changeTypes = [System.IO.WatcherChangeTypes]::Created -bor [System.IO.WatcherChangeTypes]::Renamed
$misses = 0
$limit  = $FastCount + $SlowCount
Write-Log "常駐開始 pid=$PID 速い=${FastIntervalMs}ms×$FastCount 遅い=${SlowIntervalMs}ms×$SlowCount"
Remove-OldCapture (Read-Config).retentionDays
# 前回、途中で終了して残った一時的な画像を消す
Get-ChildItem -Path (Join-Path $searchDir 'screenshot_*.png') -File -ErrorAction SilentlyContinue |
    Remove-Item -Confirm:$false -ErrorAction SilentlyContinue

try {
    while ($true) {
        if (Test-Path -LiteralPath $RequestPath) {
            try {
                Invoke-Request
            } catch {
                Write-Log "エラー（常駐は続行）: $($_.Exception.Message)"
            }
            $misses = 0
            continue
        }
        if ($misses -ge $limit) { break }

        $interval = if ($misses -lt $FastCount) { $FastIntervalMs } else { $SlowIntervalMs }
        # 通知が来ればすぐに戻る。来なければ $interval で戻って、念のため確認する
        $wait = $watcher.WaitForChanged($changeTypes, $interval)
        if ($wait.TimedOut) { $misses++ }
    }
} finally {
    $watcher.Dispose()
    $lock.Dispose()
    Write-Log "常駐終了 pid=$PID"
}
