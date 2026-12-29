<#
.SYNOPSIS
    RemoteAction タスク経由で、デスクトップ上のクリックやスクリーンショットを実行します。
    SSH や Claude Code など、デスクトップに直接アクセスできない環境から使います。

.DESCRIPTION
    1. 指示ファイル（data\request.json）を作成
    2. RemoteAction タスクが常駐していなければ schtasks /Run で起動（常駐中なら起動しない）
    3. result.json が書き出されるのを待って、結果を表示
       指示が数秒拾われないとき（常駐が終了する瞬間に書いた場合など）は、タスクを起動し直す

.EXAMPLE
    # スクリーンショットだけを撮る
    .\Invoke-RemoteAction.ps1 -Screenshot

.EXAMPLE
    # (1858, 228) を左クリックし、1秒後にスクリーンショットを撮る
    .\Invoke-RemoteAction.ps1 -X 1858 -Y 228 -Screenshot

.EXAMPLE
    # 右クリック / ダブルクリック / クリック後にマウスを元の位置に戻す
    .\Invoke-RemoteAction.ps1 -X 500 -Y 300 -Button right
    .\Invoke-RemoteAction.ps1 -X 500 -Y 300 -Double -ReturnCursor

.EXAMPLE
    # (300, 200) から (800, 450) へドラッグし、1秒後にスクリーンショットを撮る
    .\Invoke-RemoteAction.ps1 -X 300 -Y 200 -ToX 800 -ToY 450 -Screenshot

.EXAMPLE
    # 入力欄をクリックし、中身を消してから文字を入力し、Enter を押して撮影する
    .\Invoke-RemoteAction.ps1 -X 700 -Y 147 -ClearFirst -Text "サンプル" -PressEnter -Screenshot

.EXAMPLE
    # 画面の文字と座標を CSV に書き出す（結果には CSV の場所と件数だけが入る）
    .\Invoke-RemoteAction.ps1 -Ocr

.EXAMPLE
    # JSON で操作の並びを直接指定する
    .\Invoke-RemoteAction.ps1 -Json '{"actions":[{"action":"click","x":100,"y":200},{"action":"wait","ms":500},{"action":"screenshot"}]}'
#>
param(
    [Nullable[int]]$X,
    [Nullable[int]]$Y,

    [ValidateSet('left', 'right', 'middle')]
    [string]$Button = 'left',

    [switch]$Double,
    [switch]$ReturnCursor,

    # クリックでボタンを押し続ける時間（ミリ秒）。ドラッグでは使わない
    [ValidateRange(0, 60000)]
    [int]$HoldMs = 80,

    # ドラッグの終了座標（指定すると、-X/-Y から -ToX/-ToY へドラッグする）
    [Nullable[int]]$ToX,
    [Nullable[int]]$ToY,

    # ドラッグの移動にかける時間（ミリ秒）
    [int]$DurationMs = 500,

    # クリックの後に入力する文字列（クリックしない場合は、今フォーカスがある場所に入力）
    [string]$Text,

    # 入力の前に Ctrl+A → Delete で既存の文字を消す
    [switch]$ClearFirst,

    # 入力の後に Enter を押す
    [switch]$PressEnter,

    # クリックの後（クリックしない場合は単独で）スクリーンショットを撮る
    [switch]$Screenshot,

    # 最後に画面を撮影し、文字と座標を CSV に書き出す（画像も保存するので、-Screenshot は不要）
    [switch]$Ocr,

    # CSV に書き出す単位（Line: 行ごと / Word: 単語ごと）
    [ValidateSet('Line', 'Word')]
    [string]$OcrUnit = 'Line',

    # 最後の操作から撮影（-Screenshot / -Ocr）までの待ち時間（ミリ秒）
    [int]$WaitMs = 1000,

    # 操作の並びを JSON で直接指定する（指定すると上のパラメーターは無視）
    [string]$Json,

    [string]$TaskName = 'RemoteAction',
    [string]$WorkDir = (Join-Path $PSScriptRoot 'data'),
    [int]$TimeoutSec = 30
)

$ErrorActionPreference = 'Stop'

$requestPath = Join-Path $WorkDir 'request.json'
$resultPath  = Join-Path $WorkDir 'result.json'
$lockPath    = Join-Path $WorkDir 'resident.lock'

# 指示が拾われないまま、この時間が過ぎたらタスクを起動し直す（ミリ秒）
$retryKickMs = 3000

# 常駐プロセスは resident.lock を排他で開いたままにしている。開けなければ常駐中と判断する
function Test-ResidentRunning {
    if (-not (Test-Path -LiteralPath $lockPath)) { return $false }
    try {
        $fs = [System.IO.File]::Open($lockPath, 'Open', 'ReadWrite', 'None')
        $fs.Dispose()
        return $false
    } catch {
        return $true
    }
}

function Start-RemoteActionTask {
    schtasks /Run /TN $TaskName | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "タスク '$TaskName' を起動できませんでした（登録されているか確認してください）"
    }
}

if (-not (Test-Path $WorkDir)) {
    New-Item -ItemType Directory -Path $WorkDir | Out-Null
}

$id = [guid]::NewGuid().ToString()

if ($Json) {
    $request = $Json | ConvertFrom-Json
    $request | Add-Member -NotePropertyName id -NotePropertyValue $id -Force
} else {
    $actions = @()
    if (($null -ne $X) -xor ($null -ne $Y)) {
        throw '-X と -Y は両方指定してください'
    }
    if (($null -ne $ToX) -xor ($null -ne $ToY)) {
        throw '-ToX と -ToY は両方指定してください'
    }
    $isDrag = $null -ne $ToX
    if ($isDrag -and $null -eq $X) {
        throw 'ドラッグには開始座標 -X/-Y が必要です'
    }
    if ($isDrag -and $Double) {
        throw '-Double と -ToX/-ToY は同時に指定できません'
    }
    if ($isDrag) {
        $actions += [ordered]@{
            action       = 'drag'
            x            = $X
            y            = $Y
            toX          = $ToX
            toY          = $ToY
            button       = $Button
            durationMs   = $DurationMs
            returnCursor = [bool]$ReturnCursor
        }
    } elseif ($null -ne $X) {
        $actions += [ordered]@{
            action       = 'click'
            x            = $X
            y            = $Y
            button       = $Button
            double       = [bool]$Double
            holdMs       = $HoldMs
            returnCursor = [bool]$ReturnCursor
        }
    }
    $hasInput = $Text -or $ClearFirst -or $PressEnter
    if ($hasInput -and $null -ne $X) {
        # クリックで入力欄にフォーカスが移るのを待つ
        $actions += [ordered]@{ action = 'wait'; ms = 300 }
    }
    if ($ClearFirst) {
        $actions += [ordered]@{ action = 'key'; keys = 'Ctrl+A' }
        $actions += [ordered]@{ action = 'key'; keys = 'Delete' }
    }
    if ($Text) {
        $actions += [ordered]@{ action = 'type'; text = $Text }
    }
    if ($PressEnter) {
        $actions += [ordered]@{ action = 'key'; keys = 'Enter' }
    }
    if (($Screenshot -or $Ocr) -and $actions.Count -gt 0) {
        $actions += [ordered]@{ action = 'wait'; ms = $WaitMs }
    }
    if ($Ocr) {
        # ocr は画像も保存するので、screenshot は重ねて行わない
        $actions += [ordered]@{ action = 'ocr'; unit = $OcrUnit }
    } elseif ($Screenshot) {
        $actions += [ordered]@{ action = 'screenshot' }
    }
    if ($actions.Count -eq 0) {
        throw '操作がありません。-X/-Y（-ToX/-ToY）、-Text、-Screenshot、-Ocr、-Json のいずれかを指定してください'
    }
    $request = [ordered]@{ id = $id; actions = $actions }
}

# 前回の結果を消してから、指示ファイルを書き出す
if (Test-Path $resultPath) { Remove-Item $resultPath -Force }
$tmp = "$requestPath.tmp"
$request | ConvertTo-Json -Depth 5 | Out-File -FilePath $tmp -Encoding utf8
Move-Item -Path $tmp -Destination $requestPath -Force

if (-not (Test-ResidentRunning)) {
    Start-RemoteActionTask
}
$lastKick = Get-Date

# 指示に含まれる待ち時間（wait の ms、click の delayMs と holdMs、find の waitMs など）の合計を、待つ時間に上乗せする
$plannedMs = 0
$plannedActions = @(if ($request.actions) { $request.actions } else { $request })
foreach ($a in $plannedActions) {
    if ($a.action -eq 'wait') { $plannedMs += $(if ($null -ne $a.ms) { [int]$a.ms } else { 1000 }) }
    if ($a.action -in 'find', 'find_click', 'ink') {
        # 探す時間（撮影と読み取り）の目安
        $plannedMs += 3000
        if ($null -ne $a.waitMs) { $plannedMs += [int]$a.waitMs }
        if ($null -ne $a.holdMs) { $plannedMs += [int]$a.holdMs }
    }
    if ($a.action -eq 'click') {
        $clickHoldMs = $(if ($null -ne $a.holdMs) { [int]$a.holdMs } else { 80 })
        $plannedMs += $clickHoldMs * $(if ($a.double) { 2 } else { 1 })
        if ($null -ne $a.delayMs) { $plannedMs += [int]$a.delayMs }
    }
    if ($a.action -eq 'drag') {
        $plannedMs += $(if ($null -ne $a.durationMs) { [int]$a.durationMs } else { 500 })
        $plannedMs += $(if ($null -ne $a.holdMs) { [int]$a.holdMs } else { 200 })
        if ($null -ne $a.delayMs) { $plannedMs += [int]$a.delayMs }
    }
}
$deadline = (Get-Date).AddSeconds($TimeoutSec).AddMilliseconds($plannedMs)
$result = $null
while ((Get-Date) -lt $deadline) {
    if (Test-Path $resultPath) {
        try {
            $candidate = Get-Content -Path $resultPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($candidate.id -eq $id) { $result = $candidate; break }
        } catch {
            # 書き込み途中の場合は次の周回で読み直す
        }
    }
    # 指示ファイルが残ったまま = まだ誰にも拾われていない。常駐が終了した直後などなので、起動し直す
    # （常駐中ならタスクスケジューラが二重起動を無視し、起動した側も resident.lock を見てすぐ終了する）
    if ((Test-Path $requestPath) -and ((Get-Date) - $lastKick).TotalMilliseconds -ge $retryKickMs) {
        Start-RemoteActionTask
        $lastKick = Get-Date
    }
    Start-Sleep -Milliseconds 300
}

if ($null -eq $result) {
    throw "$TimeoutSec 秒以内に結果が返りませんでした。画面がロックされていないか、ユーザーがログインしているか確認してください"
}

$result | ConvertTo-Json -Depth 5
if (-not $result.success) { exit 1 }
