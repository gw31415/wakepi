# wakepi

スリープ中の Mac を、Claude.ai から起こす。Pi Zero W を Mac に USB キーボードとして挿し、Tailscale 越しに Shift を 1 回押させる。

```mermaid
flowchart LR
    C[Claude.ai] -->|dev-session-mcp| V[VPS<br/>wake-mac]
    V -->|SSH / Tailscale| P[Pi Zero W<br/>wake-mac]
    P -->|USB キーボード<br/>remote wakeup| M[Mac]
    P -.->|USB 状態レポート| A[WakepiScreenlock.app]
    A -.->|sysadminctl| L[画面ロック]
```

## しくみ

| 部分 | やること |
|---|---|
| Pi `wake-mac` | `/dev/hidg0` に Shift を書く。パッチ済みカーネルが Mac にリモートウェイクを送る |
| Pi `wakepi-status` | `ready-check` を 5 秒ごとに実行し、結果を `/dev/hidg1` で Mac に送る |
| VPS `wake-mac` | Pi に SSH するだけ。鍵は `wake-mac` しか実行できない |
| Mac `WakepiScreenlock.app` | 状態を読み、疎通 OK の間だけ画面ロックを外す。ステータスバーと通知で知らせる |

### Mac 側の状態

```mermaid
stateDiagram-v2
    [*] --> 未接続
    未接続 --> 準備中: USB 挿入
    準備中 --> 疎通OK: ready-check 成功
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

### USB の状態レポート (Pi → Mac)

ベンダー定義 HID (usage page `0xFF00`)、8 バイト、5 秒ごと。この口への書き込みでは Mac を起こさない。

| byte | 中身 |
|---|---|
| 0 | 形式の版 = 1 |
| 1 | 0 準備中 / 1 疎通 OK / 2 失敗 |
| 2 | 番号 (毎回 +1) |
| 3–7 | 0 |

疎通の判定は Pi だけが持つ (`READY_CHECK`、終了コード 0 = OK)。Mac は Tailscale もホスト名も知らない。

## セットアップ

### 1. Pi Zero W

Raspberry Pi OS Lite (32-bit)。データ用の **USB** 端子 (中央寄り) とデータ線のあるケーブルで Mac につなぐ。

```sh
# USB ガジェット
echo 'dtoverlay=dwc2,dr_mode=peripheral' | sudo tee -a /boot/firmware/config.txt
sudo install -m755 pi/hidgadget.sh /usr/local/sbin/
sudo install -m755 pi/wake-mac pi/wakepi-status pi/wakepi-ready-check /usr/local/sbin/
sudo install -D -m644 pi/wakepi.conf.example /etc/wakepi/wakepi.conf   # READY_TARGET を書く
sudo install -m644 pi/systemd/*.service /etc/systemd/system/
sudo systemctl enable hidgadget wakepi-status

# リモートウェイク用のカーネル部品 (約 6 分)。カーネルは固定しておく
pi/kernel/build.sh <raspberrypi/linux の 40 桁 SHA>
sudo apt-mark hold linux-image-rpi-v6 linux-headers-rpi-v6

# Tailscale
curl -fsSL https://tailscale.com/install.sh | sh && sudo tailscale up --hostname=wakepi
sudo reboot
```

確認: `sudo grep -c dwc2_hsotg_wakeup /proc/kallsyms` が `1`、`sudo wake-mac` で `wake-mac: sent`。

### 2. VPS

```sh
ssh-keygen -t ed25519 -N "" -f ~/.ssh/wakepi_ed25519
ssh-keyscan -t ed25519 wakepi > ~/.ssh/known_hosts.wakepi
sudo install -m755 vps/wake-mac /usr/local/bin/
sudo install -D -m644 vps/wake-mac.conf.example /etc/wakepi/wake-mac.conf   # Pi の名前・ユーザー・鍵
```

Pi の `~/.ssh/authorized_keys` に:

```
restrict,command="sudo -n /usr/local/sbin/wake-mac" ssh-ed25519 AAAA... 
```

dev-session-mcp からは **host-network** プロファイルで `wake-mac` を実行する。

### 3. Mac

```sh
mac/build.sh /Applications          # 署名を Developer ID にするなら WAKEPI_SIGN_IDENTITY を渡す
sed "s|HOME|$HOME|g" mac/dev.mise.wakepi-screenlock.plist > ~/Library/LaunchAgents/dev.mise.wakepi-screenlock.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/dev.mise.wakepi-screenlock.plist
```

ビルド済みの wakepi.app (Developer ID 署名) は Releases にもある。mise なら:

```toml
"github:gw31415/wakepi" = { version = "0.3.0", strip_components = 0 }   # これを /Applications に写して使う
```

> **置き場所は /Applications。起動は launchd から open で。**
> それ以外 (~/Applications も) だとメニューバーがアイコンの持ち主をパスで記録し、Dimble などが何かを隠している間 macOS がアイコンを外す。
> 端末から起動すると、アイコンの持ち主がその端末アプリとして記録される。

初回だけ:
- ログインパスワードを聞かれる → アプリ専用のキーチェーン項目に保存 (他のプログラムからは許可なしに読めない)
- 通知の許可

パスワードを消す: メニューの「保存したパスワードを削除」か `/Applications/wakepi.app/Contents/MacOS/wakepi forget`。

## 設定

環境ごとの値はコードに書かず、ここに置く。

| どこ | ファイル / キー | 中身 |
|---|---|---|
| Pi | `/etc/wakepi/wakepi.conf` | `READY_TARGET` 疎通を見る相手、`READY_CHECK` 判定コマンド (任意) |
| VPS | `/etc/wakepi/wake-mac.conf` | `WAKEPI_HOST` `WAKEPI_USER` `WAKEPI_KEY` `WAKEPI_KNOWN_HOSTS` |
| Mac | `defaults write dev.mise.wakepi-screenlock …` | `restoreGrace` (既定 60 秒)、`statusStale` (既定 20 秒) |

Mac はロックを外す直前の設定 (秒数か「すぐ」) を覚えて、それに戻す。

## 注意

- Pi を挿して疎通 OK の間は、スリープから起きてもロックされない。
- Pi は Mac から給電。挿し直すとキーボードになるまで約 35 秒、疎通 OK まで約 2 分。
- カーネルを上げたら `pi/kernel/build.sh` をやり直す。
- 確認済み: MacBook Air M3 (macOS 27) / Pi Zero W / Raspberry Pi OS trixie, kernel 6.18.65。

## クレジット

`pi/kernel/` のパッチは [PiKVM](https://github.com/pikvm/packages) の `1002-pikvm-hid-remote-wakeup-support.patch` (GPL-2.0) を 6.18 に合わせたもの。
