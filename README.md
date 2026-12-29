# Remote-Action の使い方（リモートからのクリック・文字入力・スクリーンショット・OCR）

SSH や Claude Code から、ログイン中のデスクトップを操作するための仕組みです。
指定した座標のマウスクリック、文字やキーの入力、スクリーンショットの撮影、画面の文字の読み取り（OCR）ができます。

## なぜタスクスケジューラを使うのか

SSH（Windows の OpenSSH サーバー）や Claude Code から実行したコマンドは **Session 0** で動きます。
Session 0 からはログイン中のデスクトップ画面にアクセスできないため、クリックも撮影もできません。

そこで、ログイン中ユーザーの画面上で動くタスク（`/IT` 付き）を登録しておきます。
操作の内容は **指示ファイル（request.json）** で渡します。
`schtasks /Run` では実行のたびに引数を渡せないためです。

## ファイル構成

| ファイル | 役割 |
|---|---|
| `Install-RemoteAction.ps1` | タスクの登録・削除。スクリプトの置き場所（絶対パス）は自動で調べる |
| `Invoke-RemoteAction.ps1` | 呼び出し側（SSH / Claude Code）で使う。指示ファイルを作り、タスクを起動し、結果を表示する |
| `Remote-Action.ps1` | タスクから起動される。しばらく常駐して指示ファイルを待ち、クリックや撮影を実際に行う |
| `Take-Screenshot.ps1` | スクリーンショットの撮影処理（`Remote-Action.ps1` から呼ばれる） |
| `Get-OcrCsv.ps1` | 画像の文字と座標を CSV に書き出す処理（`Remote-Action.ps1` から呼ばれる。単独でも使える） |
| `Screen-Search.ps1` | 文字や見本の画像を探す関数群（`Remote-Action.ps1` と `Get-OcrCsv.ps1` から読み込まれる） |
| `New-Template.ps1` | 撮影した画像を切り抜いて、見本の画像を作る |
| `Take-Screenshot.md` | `Take-Screenshot.ps1` を単独で使うときの説明 |
| `config.json` | 設定（画像の保持日数など。[設定](#設定configjson) を参照） |
| `.gitignore` | `data\`、`screenshots\`、`templates\` を git の管理から外す |
| `data\request.json` | 指示ファイル。読み込まれると `last-request.json` に移動される |
| `data\result.json` | 最後に実行した操作の結果 |
| `data\remote-action.log` | 実行履歴（常駐の開始・終了も記録） |
| `data\resident.lock` | 常駐中の目印。常駐プロセスが開いたままにしている |
| `screenshots\` | 撮影した画像と、OCR の結果（CSV）の保存先 |
| `templates\` | 見本の画像の保存先（`New-Template.ps1` で名前だけを指定したとき） |

`data\` と `screenshots\` は実行時に、`templates\` は見本を保存したときに自動で作られます。入力した文字列や画面の画像が含まれるため、git では管理しません。

以下の説明に出てくる `<配置先>` は、このフォルダー（スクリプト一式）を置いた場所の絶対パスに置き換えてください（例: `C:\Tools\remote-action`）。

## 1. タスクを登録する（最初の1回だけ）

操作される側の PC に、操作するユーザーとしてログインした状態で、`Install-RemoteAction.ps1` を実行します。SSH 経由で実行してもかまいません。スクリプトが自分の置かれたフォルダーの絶対パスを調べて、タスクに設定します。

```powershell
cd <配置先>
powershell -ExecutionPolicy Bypass -File .\Install-RemoteAction.ps1
```

- ログイン中のユーザーの画面上で動くタスク（対話型ログオン、schtasks の `/IT` と同じ）として登録します。パスワードは保存しません
- トリガー（自動実行の設定）は付けません。`Invoke-RemoteAction.ps1` が起動したときだけ動きます
- 起動したタスクはしばらく常駐し、使われなくなると自分で終了します（[常駐の動き](#常駐の動き) を参照）。実行時間の上限は 8 時間で、同じタスクが二重に起動することはありません
- すでに同じ名前のタスクがあれば上書きします。フォルダーを移動したときは、もう一度実行してください
- `-WhatIf` を付けると、登録せずに、何が行われるかだけを表示します
- `Take-Screenshot.ps1` を単独で動かすタスクも必要なら `-Task RemoteAction,TakeScreenshot` を付けます（[Take-Screenshot.md](Take-Screenshot.md) を参照）

不要になったら削除します。

```powershell
powershell -ExecutionPolicy Bypass -File .\Install-RemoteAction.ps1 -Uninstall
```

<details>
<summary>スクリプトを使わずに schtasks で登録する場合</summary>

`<配置先>` を、このフォルダーの絶対パスに置き換えて実行します。絶対パスは、このフォルダーで次のコマンドを実行すると分かります。

```powershell
(Get-Location).Path
```

```
schtasks /Create /TN "RemoteAction" /SC ONCE /ST 00:00 /IT /F /TR "powershell -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File <配置先>\Remote-Action.ps1"
schtasks /Delete /TN "RemoteAction" /F
```

- `/IT` を付けると、ログイン中のユーザーの画面上でタスクが動きます
- `/SC ONCE /ST 00:00` は登録に必要なだけの指定です。この設定で自動実行されることはありません
- パスに空白が含まれる場合は引用符の扱いが難しくなるので、`Install-RemoteAction.ps1` を使ってください

</details>

## 2. 操作を実行する

`<配置先>` で実行します。SSH から実行する場合は、先頭に `powershell -ExecutionPolicy Bypass -File` を付けてください。

```powershell
# スクリーンショットだけを撮る
.\Invoke-RemoteAction.ps1 -Screenshot

# (1858, 228) を左クリックする
.\Invoke-RemoteAction.ps1 -X 1858 -Y 228

# クリックして、1秒後にスクリーンショットを撮る（結果の確認用）
.\Invoke-RemoteAction.ps1 -X 1858 -Y 228 -Screenshot

# 右クリック
.\Invoke-RemoteAction.ps1 -X 500 -Y 300 -Button right

# ダブルクリックして、マウスを元の位置に戻す
.\Invoke-RemoteAction.ps1 -X 500 -Y 300 -Double -ReturnCursor

# (300, 200) から (800, 450) へドラッグして、撮影する
.\Invoke-RemoteAction.ps1 -X 300 -Y 200 -ToX 800 -ToY 450 -Screenshot

# 入力欄をクリックして、文字を入力する
.\Invoke-RemoteAction.ps1 -X 700 -Y 147 -Text "hello"

# 入力欄をクリックし、中身を消してから入力し、Enter を押して撮影する
.\Invoke-RemoteAction.ps1 -X 700 -Y 147 -ClearFirst -Text "サンプル" -PressEnter -Screenshot

# クリックせずに、今フォーカスがある場所に入力する
.\Invoke-RemoteAction.ps1 -Text "abc" -PressEnter
```

`-Text` は日本語入力（IME）をオフにしません。IME がオンだと文字が崩れることがあるので（[注意点](#注意点) を参照）、オンのおそれがあるときは `-Json` を使い、入力欄に移った後、`type` の前に `ImeOff` を送ってください。

```powershell
.\Invoke-RemoteAction.ps1 -Json '{"actions":[
  {"action":"click","x":700,"y":147},
  {"action":"wait","ms":300},
  {"action":"key","keys":"ImeOff"},
  {"action":"wait","ms":300},
  {"action":"type","text":"サンプル"}
]}'
```

`-X`/`-Y` と `-Text` を両方指定すると、次の順に実行します。

1. クリック
2. 0.3 秒待つ（入力欄にフォーカスが移るのを待つ）
3. `-ClearFirst` があれば Ctrl+A → Delete
4. `-Text` の文字を入力
5. `-PressEnter` があれば Enter
6. `-Screenshot` または `-Ocr` があれば `-WaitMs` だけ待って撮影（`-Ocr` は続けて文字を読み取る）

Enter 以外のキー（Tab、Esc、Ctrl+S など）を押したいときは、`-Json` で `key` を指定します。

### Invoke-RemoteAction.ps1 のパラメーター

| パラメーター | 既定値 | 説明 |
|---|---|---|
| `-X`, `-Y` | なし | クリックする座標（全モニター撮影のスクリーンショット画像上のピクセル座標） |
| `-Button` | `left` | `left` / `right` / `middle` |
| `-Double` | なし | ダブルクリックする |
| `-ReturnCursor` | なし | クリック（ドラッグ）後にマウスを元の位置に戻す |
| `-HoldMs` | `80` | クリックでボタンを押し続ける時間（ミリ秒）。短いと反応しないボタンでは長くする（例: `1000`）。ドラッグでは使わない |
| `-ToX`, `-ToY` | なし | ドラッグの終了座標。指定すると `-X`/`-Y` をクリックする代わりに、そこから `-ToX`/`-ToY` までドラッグする（`-Button` で使うボタンを選べる。`-Double` とは同時に使えない） |
| `-DurationMs` | `500` | ドラッグの移動にかける時間（ミリ秒） |
| `-Text` | なし | 入力する文字列（日本語可）。クリックしない場合は、今フォーカスがある場所に入力する |
| `-ClearFirst` | なし | 入力の前に Ctrl+A → Delete で既存の文字を消す |
| `-PressEnter` | なし | 入力の後に Enter を押す |
| `-Screenshot` | なし | スクリーンショットを撮る。ほかの操作と一緒に指定すると、最後に撮る |
| `-Ocr` | なし | 最後に全モニターを撮影し、文字と座標を CSV に書き出す（[OCR](#画面の文字と座標を-csv-に書き出すocr) を参照）。画像も保存するので `-Screenshot` は不要 |
| `-OcrUnit` | `Line` | CSV に書き出す単位。`Line`（行ごと）/ `Word`（単語ごと） |
| `-WaitMs` | `1000` | 最後の操作から撮影（`-Screenshot` / `-Ocr`）までの待ち時間（ミリ秒） |
| `-Json` | なし | 操作の並びを JSON で直接指定する（指定すると上のパラメーターは無視） |
| `-TimeoutSec` | `30` | 結果を待つ最大秒数。指示に含まれる待ち時間（`wait` の `ms`、`click` の `delayMs` と `holdMs` など）の合計は自動で上乗せされる |

## 画面の文字と座標を CSV に書き出す（OCR）

Windows 標準の OCR で画面の文字を読み取り、文字列と座標を CSV に書き出します。処理は PC の中だけで行い、画像や文字を外部に送りません。

```powershell
# 今の画面を読み取る
.\Invoke-RemoteAction.ps1 -Ocr

# クリックして、1秒後の画面を読み取る
.\Invoke-RemoteAction.ps1 -X 1858 -Y 228 -Ocr

# 保存済みの画像を読み取る（タスクは不要。CSV は画像と同じ場所にできる）
.\Get-OcrCsv.ps1 -Path .\screenshots\screenshot_20260101_120000_000.png
```

画像と CSV は、同じ名前（拡張子だけ違う）で `screenshots\` に保存されます。`result.json` とログに残るのは CSV の場所（`csv`）と件数（`count`）だけで、読み取った文字は残りません。

```csv
"Text","X","Y","Width","Height"
"ファイル名","120","200","70","14"
"保存する","400","300","56","14"
```

- `X`, `Y` は文字の範囲の左上です。`click` と同じ座標の基準なので、変換せずに使えます。クリックするときは中心（`X + Width / 2`, `Y + Height / 2`）を指定します
- 既定は行ごとです。`-OcrUnit Word`（`Get-OcrCsv.ps1` では `-Unit Word`）で単語ごとになります。日本語は、ほぼ1文字ずつに分かれます
- 行ごとの出力では、文字の間の空白を詰めます。英文の単語の間の空白もなくなります

AI に渡す情報を減らすには、CSV 全体を読ませず、PC の中で探して必要な行だけを取り出します。

```powershell
$r = .\Invoke-RemoteAction.ps1 -Ocr | ConvertFrom-Json
$hit = @(Import-Csv -LiteralPath $r.steps[-1].csv -Encoding UTF8 | Where-Object Text -eq '保存する')
if ($hit.Count -ne 1) { throw "1件に決まりません: $($hit.Count) 件" }
$x = [int]$hit[0].X + [int]([int]$hit[0].Width / 2)
$y = [int]$hit[0].Y + [int]([int]$hit[0].Height / 2)
.\Invoke-RemoteAction.ps1 -X $x -Y $y
```

注意点:

- 読み間違いや読み落としがあります（例: 「請求」が「畴求」、「ダウンロード」が「タウンロ-ド」）。確からしさの値は得られないので、クリックの後に画面が想定どおり変わったかを確認してください
- 分かるのは文字の位置だけです。チェックの有無、フォーカスの位置、ボタンの範囲は分かりません
- CSV には、画面に出ていた氏名や番号などが平文で残ります。画像と CSV は既定で30日を過ぎると自動で削除されますが（[設定](#設定configjson)）、早く消したいときは `screenshots\` から削除してください
- Windows に日本語の OCR が入っている必要があります。`Get-OcrCsv.ps1` は Windows PowerShell 5.1 で動かしてください

## 文字や見本の画像を探して操作する

座標を指定する代わりに、画面の文字や見本の画像を探して操作します。撮影から照合、クリックまでを PC の中で行い、結果には座標や件数だけを返します（画面の文字は返しません）。ウィンドウの位置や画面の大きさが変わっても使えます。

```powershell
# 「保存する」が1か所に決まればクリックし、「保存しました」が出るまで最大10秒待つ
.\Invoke-RemoteAction.ps1 -Json '{"actions":[
  {"action":"find_click","findText":"保存する","waitMs":3000},
  {"action":"find","findText":"保存しました","match":"contains","waitMs":10000}
]}'

# 「ファイルA」と同じ行にある、空のチェックボックスをクリックする
.\Invoke-RemoteAction.ps1 -Json '{"actions":[
  {"action":"find_click","findTemplate":"check_empty.png","rowOf":"ファイルA"}
]}'
```

| action | 項目 | 説明 |
|---|---|---|
| `find` | `findText` | 探す文字。全角・半角の違いと空白の有無は無視する |
| | `match` | `exact`（行全体が一致、既定）/ `contains`（一部が一致）/ `regex`（正規表現） |
| | `findTemplate` | 見本の画像（PNG）。ファイル名だけなら `templates\` から探す。別の場所なら絶対パスで指定する。`findText` とどちらか一方を指定する |
| | `minScore` | 見本との一致度の下限（0〜1、既定 `0.8`） |
| | `region` | 探す範囲 `{ x, y, width, height }`（画像上の座標） |
| | `rowOf` | この文字と同じ高さだけを探す。文字は行全体の一致で、1件に決まる必要がある |
| | `waitMs` | 期待する数になるまで待つ最大時間（ミリ秒、既定 0） |
| | `expect` | 期待する数（既定 1）。`0` で「ないこと」を確かめる。違えば失敗し、残りの操作をしない |
| | `optional` | `true` なら、数が違っても失敗にしない。結果の `found` で判断する |
| `find_click` | `find` の項目 | 1件に決まったら、その中心をクリックする。0件や複数なら押さずに失敗する |
| | `offsetX`, `offsetY` | 中心からずらす量 |
| | `button`, `double`, `holdMs`, `returnCursor` | `click` と同じ |
| `ink` | `region` | 暗い画素を数える範囲（必須）。入力欄が空かどうかの確認などに使う |
| | `nearText`, `match` | 指定すると、`region` はこの文字の左上からの相対位置になる |
| | `min`, `max` | 画素の数がこの範囲を外れたら失敗する |
| | `darkness` | 暗いとみなす明るさの上限（0〜255、既定 90） |
| `focused` | `assertWindow` | 最前面のウィンドウのタイトルに含まれる文字。違えば失敗する。文字入力の前に確かめると、別のウィンドウへの誤入力を防げる |
| | `assertName`, `assertType` | フォーカスがある部品の名前（一部）と種類（`Edit`、`Button` など）。違えば失敗する。アプリによっては取得できない |

- `find` / `find_click` の結果は `found`、`count`、1件のときは `x`, `y`, `width`, `height`（見本なら `score` も）、複数のときは `matches`（`x,y,幅,高さ`）です
- 探すための画像は `data\work\` に置き、終わると消します。**失敗したときだけ** `screenshots\` に残し、結果の `file` に場所を返します
- OCR は読み間違えることがあります。`TOP` が `T0P` になる、URL のハイフンが抜けるなどです。`regex` で許す場合は、別のものと取り違えないか確かめてください

見本の画像は、撮影した画像から切り抜いて作ります。

```powershell
.\New-Template.ps1 -Path .\screenshots\screenshot_20260101_120000_000.png -X 100 -Y 200 -Width 27 -Height 27 -Out check_empty.png
```

- `-Out` と `findTemplate` にファイル名だけを指定すると、`templates\` フォルダーを使います（なければ自動で作られます）。別の場所に置くときは、絶対パスで指定してください
- `templates\` は、実際の画面の一部が含まれるため、git では管理しません。自動削除の対象にもなりません
- 見本は、**表示倍率と部品の大きさごとに**必要です。倍率が 100% の見本は、125% の画面では見つかりません
- 周りに少し余白を入れ、氏名や番号などが写らないようにしてください

## 常駐の動き

`Remote-Action.ps1` は、1つの指示を処理しても終了せず、次の指示を待ち続けます。
指示のたびに PowerShell を起動しないので、2回目以降の指示はすぐに実行されます（起動待ちの数秒がなくなる）。
また、起動のたびにアプリのフォーカスが外れることもなくなるので、開いたメニューが次の指示まで開いたままになります。

```
[停止中] ──指示（タスクを起動）──▶ [速いモード: 1秒おきに確認]
                                     │ 10回続けて指示なし（約10秒）
                                     ▼
                              [遅いモード: 10秒おきに確認] ──指示──▶ 速いモードへ
                                     │ 10回続けて指示なし（約100秒）
                                     ▼
                                  [終了]
```

- `request.json` ができたことはファイル監視で即座に検知します。上の間隔は、監視の通知を取りこぼしたときの保険です
- 常駐中は `data\resident.lock` を開いたままにします。`Invoke-RemoteAction.ps1` はこれを見て、常駐していないときだけタスクを起動します
- 常駐が終了する瞬間に指示を書いた場合など、指示が 3 秒拾われないときは、`Invoke-RemoteAction.ps1` がタスクを起動し直します
- 止まっている状態からの最初の指示だけは、起動を待つため数秒かかり、開いていたメニューも閉じます。久しぶりに操作するときは、まずスクリーンショットで画面を確認してください
- 常駐の開始と終了は `data\remote-action.log` に記録されます

`Remote-Action.ps1` のパラメーター（タスクの引数に追加して変更できます）:

| パラメーター | 既定値 | 説明 |
|---|---|---|
| `-FastIntervalMs` | `1000` | 速いモードの確認間隔（ミリ秒） |
| `-FastCount` | `10` | 速いモードで、続けて何回指示がなければ遅いモードにするか |
| `-SlowIntervalMs` | `10000` | 遅いモードの確認間隔（ミリ秒） |
| `-SlowCount` | `10` | 遅いモードで、続けて何回指示がなければ終了するか |
| `-Once` | なし | 常駐せず、1つの指示を処理して終了する（以前の動き） |
| `-ConfigPath` | `config.json` | 設定ファイルの場所 |

## 設定（config.json）

`config.json` で次の項目を変えられます。指示のたびに読み直すので、変更後にタスクを登録し直す必要はありません（`retentionDays` は、次に常駐が始まったときに反映されます）。

```json
{
  "retentionDays": 30,
  "cursorRetryCount": 5,
  "requestExpireSec": 60,
  "clearTypedText": true
}
```

| 項目 | 既定値 | 範囲 | 説明 |
|---|---|---|---|
| `retentionDays` | `30` | 0〜36500 | `screenshots\` の画像と CSV を残す日数。`0` で自動削除をしない |
| `cursorRetryCount` | `5` | 0〜20 | `click` でカーソルを動かせなかったときに再試行する回数。まだ押していないときだけ再試行する |
| `requestExpireSec` | `60` | 0〜86400 | 指示ファイルが書かれてからこの秒数を過ぎていたら、実行せずにエラーにする。`0` で期限なし |
| `clearTypedText` | `true` | `true` / `false` | `last-request.json` に残る入力文字（`text`）を文字数に置き換える |

- ファイルや項目がないときは既定値を使います。値が不正なときは、ログに警告を残して既定値を使います。ただし `retentionDays` が不正なときや、ファイル全体を読み取れないときは、自動削除をしません

自動削除について:

- 常駐の開始時に1回だけ行います。`remote-action` を使わない間は、日数を過ぎても残ります（`-Once` でも行いません）
- 対象は `screenshots\` の直下にある `screenshot_日時.png`（`jpg` / `bmp` / `csv` も）だけで、日数は更新日時で数えます。サブフォルダー、名前の形式が違うファイル、`data\`、別の場所に保存したファイルは削除しません
- **ごみ箱には入らず、元に戻せません。** 残したいファイルは、別の場所へ移すか名前を変えてください
- 削除した件数は `data\remote-action.log` に残ります

## 指示ファイル（request.json）の書式

`-Json` で渡す場合や、指示ファイルを直接書く場合の書式です。操作は上から順に実行し、途中で失敗するとそこで止まります。

```json
{
  "id": "任意の識別子",
  "actions": [
    { "action": "click", "x": 700, "y": 147 },
    { "action": "wait", "ms": 300 },
    { "action": "key", "keys": "ImeOff" },
    { "action": "wait", "ms": 300 },
    { "action": "key", "keys": "Ctrl+A" },
    { "action": "type", "text": "サンプル" },
    { "action": "key", "keys": "Tab" },
    { "action": "wait", "ms": 500 },
    { "action": "screenshot" }
  ]
}
```

| action | 項目 | 説明 |
|---|---|---|
| `click` | `x`, `y` | クリックする座標（必須。全モニター撮影の画像上の座標） |
| | `button` | `left` / `right` / `middle`（既定 `left`） |
| | `double` | `true` でダブルクリック |
| | `holdMs` | ボタンを押し続ける時間（ミリ秒、既定 80）。`double` と一緒に長い値を指定するとエラーになる |
| | `delayMs` | クリック前の待ち時間（ミリ秒） |
| | `returnCursor` | `true` でクリック後にマウスを元の位置に戻す |
| `drag` | `x`, `y` | ドラッグの開始座標（必須。全モニター撮影の画像上の座標） |
| | `toX`, `toY` | ドラッグの終了座標（必須） |
| | `button` | `left` / `right` / `middle`（既定 `left`） |
| | `steps` | 終了位置までの移動を何回に分けるか（既定 20） |
| | `durationMs` | 移動にかける時間（ミリ秒、既定 500） |
| | `holdMs` | ボタンを押してから動き始めるまでの待ち時間（ミリ秒、既定 200） |
| | `delayMs`, `returnCursor` | `click` と同じ |
| `type` | `text` | 入力する文字列（必須。日本語可。改行は Enter、タブは Tab として送る） |
| | `intervalMs` | 1文字ごとの間隔（ミリ秒、既定 10） |
| `key` | `keys` | 押すキー。`Enter` `Tab` `Esc` `Backspace` `Delete` `Home` `End` `Up` `Down` `Left` `Right` `F1`〜`F12` `Space` や英数字1文字。`+` でつなぐと同時押し（`Ctrl+A` `Ctrl+S` `Shift+Tab` `Alt+F4` など）。`ImeOff` / `ImeOn` で日本語入力をオフ / オンにする |
| `wait` | `ms` | 待ち時間（ミリ秒、既定 1000） |
| `screenshot` | `mode` | `All`（全モニター、既定）/ `Primary`（メインモニターのみ） |
| `ocr` | `unit` | `Line`（行ごと、既定）/ `Word`（単語ごと）。常に全モニターを撮影する。結果は `file`（画像）、`csv`、`count`（件数） |
| `find`, `find_click`, `ink`, `focused` | | [文字や見本の画像を探して操作する](#文字や見本の画像を探して操作する) を参照 |

## 結果（result.json）の例

```json
{
  "id": "…",
  "success": true,
  "startedAt": "2026-11-15T15:40:00.000+09:00",
  "finishedAt": "2026-11-15T15:40:01.300+09:00",
  "error": null,
  "steps": [
    { "action": "click", "success": true, "x": 1858, "y": 228, "screenX": 1858, "screenY": 228, "button": "left", "double": false, "holdMs": 80, "retries": 0 },
    { "action": "wait", "success": true, "ms": 1000 },
    { "action": "screenshot", "success": true, "file": "<配置先>\\screenshots\\screenshot_….png" }
  ]
}
```

## 座標の調べ方

1. `-Screenshot` でスクリーンショットを撮ります（全モニターを1枚に撮影します）
2. 画像をペイントなどで開き、クリックしたい位置のピクセル座標を読み取ります（ペイントでは左下に表示されます）
3. その座標をそのまま `-X` / `-Y` に指定します

スクリプトは高 DPI 対応にしてあるので、拡大率 125% などの環境でも画像の座標とクリック位置が一致します。

モニターが複数あっても、座標は常に「全モニター画像の左上を (0, 0) とした値」で指定します。メインモニターより左や上にモニターがある場合の画面座標への変換（負の座標になる分の補正）は、スクリプトが自動で行います。`result.json` の `screenX` / `screenY` が、実際にクリックした画面座標です。

## 注意点

- タスクを登録したユーザーが、その PC にログインしている必要があります
- 画面がロック中・スリープ中は操作できません。リモートデスクトップで入っていて、切断したままのセッションも同様です
- **管理者権限で動いているウィンドウ**はクリックできません（Windows のセキュリティ機能 UIPI による制限）
- ウィンドウの位置や大きさが変わると、同じ座標でも別の場所をクリックしてしまいます。クリックの直前にスクリーンショットで位置を確認してください
- 画像の範囲外の座標を指定すると、クリックせずにエラーになります
- `click` は、カーソルが目的の位置へ移ったことを確かめてから押します。リモート接続中などでカーソルを動かせないときは、`cursorRetryCount` の回数まで再試行し、それでもだめならクリックせずにエラーになります（再試行した回数は結果の `retries` に入ります）。押している間にカーソルが動いたときもエラーになりますが、この場合はクリックが効いている可能性があるので、画面で確認してください
- ドラッグがアプリに認識されないとき（選択されない、部品がつかめない など）は、`-Json` で `holdMs` を長くする、`durationMs` と `steps` を増やしてゆっくり動かす、を試してください。途中で失敗しても、マウスボタンは必ず離します
- 文字は Unicode として直接送ります。ただし、日本語入力（IME）がオンだと、半角ハイフンとかなが変換待ちになり、ほかの文字が先に入ります（`a-b-c` が `abcーー`、`サーバーの設定` が `設定さーばーの` になるなど）。最初の Enter は、その確定に使われます。オフなら、全角の `ー` を含む日本語も確定なしでそのまま入るので、日本語を入力するときも、`key` で `ImeOff` を送ってから `type` を使ってください。`ImeOff` は、入力欄にフォーカスを移した後に送ります（先に送ると効かないことがあります）。アプリによっては Unicode 入力を受け付けないこともあります
- キー入力は、その時点でフォーカスがあるウィンドウに送られます。クリックで目的の入力欄にフォーカスが移ったことを、スクリーンショットで確認してください
- SSH から日本語を `-Text` で渡すと、文字コードの違いで文字化けすることがあります。その場合は、指示ファイル（UTF-8）を直接書いてください
- `type` で入力した文字列は、ログ、`result.json`、`data\last-request.json` には文字数だけが残ります。ただし、`config.json` の `clearTypedText` を `false` にすると `last-request.json` に平文で残ります。また、処理されるまでの間は `request.json` に平文で書かれています
- `type` の入力にかかる時間（文字数 × `intervalMs`）は、結果を待つ時間に上乗せされません。数百文字を超える入力では `-TimeoutSec` を延ばしてください
- `key` の `keys` では `+` を区切りに使うため、`+` キーそのものは指定できません。`+` を入力したいときは `type` を使います
- **メニュー・ドロップダウン・右クリックメニューは、できるだけ開く操作と選ぶ操作を1回の指示（`-Json`）にまとめてください。** 常駐中なら、開いたメニューは次の指示まで開いたままです（FreeCAD のメニューで確認）。ただし、止まっている状態からタスクを起動するときは PowerShell の起動でアプリのフォーカスが外れ、開いたメニューが閉じます（OpenPLC Editor の Device 選択、ラダーの部品メニューなどで確認）。項目の上にマウスが動いてからでないと選択を受け付けないものは、見出しなど項目以外の場所を一度クリックしてから項目をクリックします

  ```json
  {"actions":[
    {"action":"click","x":660,"y":202},
    {"action":"wait","ms":600},
    {"action":"click","x":560,"y":280},
    {"action":"wait","ms":300},
    {"action":"click","x":583,"y":331}
  ]}
  ```
- `request.json` に書き込めるプロセスなら誰でもデスクトップを操作できます。常駐は使われなくなると約2分で終了しますが、それまでは指示を受け付けます。長く使わないときはタスクを削除してください
- 同時に複数の操作を実行しないでください（指示ファイルは1つだけです）
- スクリプトは BOM 付き UTF-8 で保存しています。編集するときもこの文字コードのまま保存してください
