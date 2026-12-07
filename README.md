# wakepi

スリープ中の Mac を遠隔で起こす。Pi Zero W を Mac に USB キーボードとして挿し、Pi の `wake-mac` で Shift を 1 回押させる。

このリポジトリにあるのは Pi で動くプログラム (Go の 1 バイナリ `wakepi`) と Mac のアプリだけ。Pi への入れ方 (systemd の unit など) と、外 (AI など) からの呼び方は使う側で決める。作者の使い方は [gw31415/dotfiles の pi/](https://github.com/gw31415/dotfiles/tree/main/pi) にある。

```mermaid
flowchart LR
    C[呼ぶ側<br/>SSH など] --> P[Pi Zero W<br/>wake-mac]
    P -->|USB キーボード<br/>remote wakeup| M[Mac]
    P -.->|USB 状態レポート| A[WakepiScreenlock.app]
    A -.->|sysadminctl| L[画面ロック]
```

## しくみ

| 部分 | やること |
|---|---|
| Pi `wakepi wake` (`wake-mac`) | `/dev/hidg0` に Shift を書く。パッチ済みカーネルが Mac にリモートウェイクを送る |
| Pi `wakepi status` | 疎通の判定を 5 秒ごとに実行し、結果を `/dev/hidg1` で Mac に送る |
| Pi `wakepi gadget` | 起動時に USB ガジェット (キーボード `hidg0` と状態レポート `hidg1`) を作る |
| Mac `WakepiScreenlock.app` | 状態を読み、疎通 OK の間だけ画面ロックを外す。wakepi が起こしたときは画面を消す。ステータスバーと通知で知らせる |

### Mac 側の状態

```mermaid
stateDiagram-v2
    [*] --> 未接続
    未接続 --> 準備中: USB 挿入
    準備中 --> 疎通OK: 判定成功
    疎通OK --> 失敗: 失敗 / 20 秒無報告
    失敗 --> 疎通OK: 成功
    準備中 --> 未接続: 抜く
    疎通OK --> 未接続: 抜く
    失敗 --> 未接続: 抜く
    note right of 疎通OK: ロックを外す
    note left of 未接続: 疎通 OK 以外が 60 秒続いたら<br/>ロックを外す前の設定に戻す
```

| アイコン | 状態 |
|---|---|
| ⏳ `hourglass` | 準備中 |
| ✅ `checkmark.circle` | 疎通 OK |
| ⚠️ `exclamationmark.triangle` | 失敗 |
| (なし) | USB 未接続 |

### 遠隔で起こしたときは画面を消す

```mermaid
flowchart LR
    W[wake-mac] -->|回数 +1| R[状態レポート]
    R -->|起きた直後に回数が増えていた| D[液晶: ガンマ ≈ 0<br/>バックライト: 輝度 0]
    D -->|キーボード / トラックパッドに触れる<br/>輝度キー| B[元に戻す]
```

- スクリーンショット (computer use) には影響しない。
- 遠隔で起こしたとき以外にも、コマンドで同じように消せる (下)。
- 人の操作は入力監視なしで見分ける: 物理装置の操作は電源アサーション `UserIsActive` に `serviceID:` が付き、computer use などの合成イベントには付かない。wakepi 自身は USB の ID で除く。
- ガンマはアプリが落ちると OS が戻す。輝度は起動時に戻す。

### コマンドで画面を消す

常駐している WakepiScreenlock.app に分散通知で頼む (ガンマは設定したプロセスが終わると戻るので、常駐側が消す)。mise で入れていれば `wakepi-screenlock` が PATH にある。

```sh
wakepi-screenlock darken    # 消す。キーボード / トラックパッドに触れるか輝度キーで戻る
wakepi-screenlock restore   # 戻す
wakepi-screenlock status    # dark (requested) / dark (remote wake) / not dark
```

- 遠隔で起こしたときと違い、wakepi の疎通 (未接続・失敗) とは関係なく、人が触れるか `restore` まで消したまま。画面ロックの設定には触らない。
- `darkenOnRemoteWake` が false でも消せる。内蔵ディスプレイが無い (閉じて外部ディスプレイだけ) と `cannot darken` で終了コード 1。常駐が動いていないと終了コード 2。
- 手で打ったときの Return の離しなどで戻らないよう、消してから 1 秒は操作を見ない。

### USB の状態レポート (Pi → Mac)

ベンダー定義 HID (usage page `0xFF00`)、8 バイト、5 秒ごと。この口への書き込みでは Mac を起こさない。

| byte | 中身 |
|---|---|
| 0 | 形式の版 = 1 |
| 1 | 0 準備中 / 1 疎通 OK / 2 失敗 |
| 2 | 番号 (毎回 +1) |
| 3 | 起こした回数 (`wake-mac` のたびに +1。増えたらすぐ送る) |
| 4–7 | 0 |

### 画面の状態 (Mac → Pi)

同じ口の出力レポート (8 バイト、SET_REPORT) で、Mac は画面の状態を送る (Pi から状態レポートが届くたびと、変わったとき)。byte 0 = 1、byte 1 = 1 画面がつく / 2 消えている (ディスプレイのスリープか、wakepi が暗くした)。

Pi の `wakepi status` は疎通・USB の状態 (`/sys/class/udc/*/state`)・画面の状態を合わせて `/run/wakepi/mac.json` に書く (変わったときと 30 秒ごと)。gw31415/homectl の `homekit` はこれを読み、ホームに「Mac の画面」として出す。

| `mac` | いつ |
|---|---|
| `offline` | 疎通 OK でないか、USB で Mac に挿さっていない |
| `sleep` | Mac がスリープ中 (USB が suspended) |
| `screen-off` | 起きているが画面が消えている |
| `screen-on` | 起きていて画面がついている |
| `awake` | 起きているが、画面の状態が 15 秒届いていない (古いアプリなど) |

記述子を変えたので、Pi を入れ替えたら再起動してガジェットを作り直す (`wakepi gadget` はあれば作り直さない)。

### 画面の指示 (Pi → Mac)

wakepi.conf の `SCREEN_REQUEST` にファイルの場所を書くと、`wakepi status` はそこに書かれた要求 (`on <UnixNano>` / `off <UnixNano>`、30 秒より古いものは捨てる) を Mac に送る。homectl の `homekit` は「Mac の画面」スイッチを切り替えると、ここに書く。

- 送り方: 状態の口の入力レポートで byte 0 = 2、byte 1 = 1 戻す / 2 消す。Mac のアプリは `wakepi-screenlock restore` / `darken` と同じことをする (戻すときは、スリープしているディスプレイもつける)。
- `on` のとき Mac がスリープ中 (USB が suspended) か、画面がついていると知らされていなければ、先に Shift を送る。起こした回数は増やさないので、Mac は画面を暗くしない。Mac のアプリが「ユーザーの操作あり」を宣言するだけでは、消えていたディスプレイは約 10 秒でまた消えるため (本物のキーなら、いつものディスプレイのスリープの時間までつく)。
- Mac が 20 秒読まなければ捨てる (`off` でスリープ中のときなど)。

疎通の判定は Pi だけが持つ (既定は `READY_TARGET` への `tailscale ping`。`READY_CHECK` で差し替え、終了コード 0 = OK)。Mac は Tailscale もホスト名も知らない。

## セットアップ

### 1. Pi Zero W

Raspberry Pi OS Lite (32-bit)。データ用の **USB** 端子 (中央寄り) とデータ線のあるケーブルで Mac につなぐ。

ビルドは Mac などで (Go 1.24 以上):

```sh
make pi      # dist/wakepi-linux-armv6 (Pi Zero W)。64bit OS なら make arm64
make test
```

Pi に要るもの:

| もの | 中身 |
|---|---|
| `/boot/firmware/config.txt` | `dtoverlay=dwc2,dr_mode=peripheral` |
| `/usr/local/sbin/wakepi` | ビルドしたもの (root 所有、755) |
| `/usr/local/sbin/wake-mac` | `wakepi` へのシンボリックリンク。この名前で呼ぶと `wakepi wake` と同じで、引数は受け付けない |
| `/etc/wakepi/wakepi.conf` | 下の「設定」。最低限 `READY_TARGET` |
| 起動時に 1 回 | `wakepi gadget` (sysinit.target より前、ネットワークを待たない) |
| 常駐 | `wakepi status` |
| リモートウェイク用のカーネル部品 | `pi/kernel/build.sh <raspberrypi/linux の 40 桁 SHA>` (約 6 分)。カーネルは `apt-mark hold linux-image-rpi-v6 linux-headers-rpi-v6` で固定 |
| Tailscale | `tailscale up --hostname=wakepi` |

systemd の unit の例は gw31415/dotfiles の pi/files/etc/systemd/system/。

`/dev/hidg0` (Mac のキーボード) に書けると Mac に好きなキー入力を送れるので、root のままにする。ほかのユーザーに起こさせるときは sudo で `wake-mac` の名前だけを許す (`wakepi` を許すと `-root` で書き込み先を変えられる):

```
agent ALL=(root) NOPASSWD: /usr/local/sbin/wake-mac
```

確認: `sudo grep -c dwc2_hsotg_wakeup /proc/kallsyms` が `1`、`sudo wake-mac` で `wake-mac: sent`、`wakepi check` で `ok`。

### 2. Mac

```sh
mac/build.sh                       # /Applications/WakepiScreenlock.app
sed "s|HOME|$HOME|g" mac/dev.mise.wakepi-screenlock.plist > ~/Library/LaunchAgents/dev.mise.wakepi-screenlock.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/dev.mise.wakepi-screenlock.plist
```

ビルド済みの .app は Releases にもある (Developer ID 署名、公証はしていない)。mise なら下のように入れて、/Applications に写して使う:

```toml
"github:gw31415/wakepi" = { version = "0.7.0", strip_components = 0 }
```

> **/Applications に置く。** ほかの場所 (~/Applications も) だと、Dimble などのメニューバー管理アプリが何かを隠している間、macOS が wakepi のアイコンをバーから外す。

初回だけ:
- ログインパスワードを聞かれる → アプリ専用のキーチェーン項目に保存 (他のプログラムからは許可なしに読めない)
- 通知の許可
- 署名が変わったら (ad-hoc で作り直したとき、ad-hoc から Developer ID に移ったとき) キーチェーンの「常に許可」

パスワードを消す: メニューの「保存したパスワードを削除」か `/Applications/WakepiScreenlock.app/Contents/MacOS/wakepi-screenlock forget`。

## 設定

環境ごとの値はコードに書かず、ここに置く。

| どこ | ファイル / キー | 中身 |
|---|---|---|
| Pi | `/etc/wakepi/wakepi.conf` | `KEY=VALUE`。`READY_TARGET` 疎通を見る相手 (呼ぶ側のホストの tailnet 名)、`READY_CHECK` 判定コマンド (任意。シェルは通さない)、`USB_VENDOR_ID` `USB_PRODUCT_ID` `USB_PRODUCT_NAME` (任意。既定 `0x1d6b` `0x0104` `wakepi keyboard`)、`SCREEN_REQUEST` 画面の指示を読むファイル (任意。上の「画面の指示」) |
| Mac | `defaults write dev.mise.wakepi-screenlock …` | `restoreGrace` (既定 60 秒)、`statusStale` (既定 20 秒)、`darkenOnRemoteWake` (既定 true)、`usbVendorID` `usbProductID` `usbProductName` (Pi と揃える) |

Mac はロックを外す直前の設定 (秒数か「すぐ」) を覚えて、それに戻す。

## 注意

- Pi を挿して疎通 OK の間は、スリープから起きてもロックされない。
- Pi は Mac から給電。挿し直すとキーボードになるまで約 35 秒、疎通 OK まで約 2 分。
- カーネルを上げたら `pi/kernel/build.sh` をやり直す。
- Mac で確かめるときは `-root <フォルダ>` で `/dev` `/etc` `/run` `/sys` `/proc` をその下に読み替えられる (`/dev/hidg0` を FIFO にするなど)。`wake-mac` の名前では使えない。
- 確認済み: MacBook Air M3 (macOS 27) / Pi Zero W / Raspberry Pi OS trixie, kernel 6.18.65。

## クレジット

`pi/kernel/` のパッチは [PiKVM](https://github.com/pikvm/packages) の `1002-pikvm-hid-remote-wakeup-support.patch` (GPL-2.0) を 6.18 に合わせたもの。
