---
name: wake-mac
description: ユーザーの Mac で computer use をする前に、スリープ中かもしれない Mac を wakepi で起こす。Mac の画面操作・スクリーンショットを頼まれたが Mac が応答しない、またはスリープしていそうなときに使う。Mac 上で動いている Claude Code 自身の作業には使わない。
---

# wake-mac

Mac には USB キーボードとして Pi Zero W (wakepi) が挿してあり、別のホストに置いた `wake-mac` コマンドが Tailscale 越しに Pi へ Shift を 1 回押させて Mac を起こす (https://github.com/gw31415/wakepi)。

## 起こす

次のどちらかで `wake-mac` を実行する。成功すると `wake-mac: sent` と出る。

- `wake-mac` が入っているホストのシェルを使える (そのホストで Claude Code を動かしている): `wake-mac`
- 使えない (Claude.ai など): そのホストにつながる MCP (dev-session-mcp など) で実行する。dev-session-mcp なら **host-network** プロファイルを指定する。isolated プロファイルでは名前解決できず失敗する。
- どのホストに `wake-mac` があるか分からなければ、ユーザーに聞く。

失敗したら (`ssh: …` や `failed to send key`)、Pi が Mac から外れているか Tailscale に出ていない。ユーザーに伝えて止める。何度も実行しない。

## 起こした後

- 5 秒ほど待ってから computer use を始める。
- 画面は真っ暗になるが仕様。液晶とバックライトを消しているだけで、スクリーンショットは普通に撮れる。ユーザーがキーボードかトラックパッドに触れると戻る。
- Pi が疎通 OK の間は、スリープから起きても画面ロックはかからない。ロック画面が出ていたら、Pi の疎通が切れていたということなので、ユーザーにロック解除を頼む。
- 作業が終わったら何もしなくてよい。Mac は放っておけば自分でスリープする。

## 起こさなくてよいとき

- Mac がすでに起きていて computer use が普通に動く。
- Claude Code をその Mac 自体で動かしている。
