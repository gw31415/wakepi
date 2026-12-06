// wakepi: Pi Zero W を Mac の USB キーボードにして、Mac をスリープから起こす。1 つのバイナリで全部入り。
//
//	wakepi wake      # Mac を起こす (Shift を 1 回)。root で動かす
//	wakepi status    # 常駐: 疎通を見て、結果を USB で Mac に送り続ける
//	wakepi gadget    # 起動時に 1 回: USB ガジェット (キーボードと状態レポートの口) を作る
//	wakepi check     # 疎通の判定を 1 回だけ (終了コード 0 = OK)
//	wakepi version
//
// wake-mac という名前で呼ぶと (シンボリックリンク) `wakepi wake` と同じ。sudoers で許すのはこの名前だけにする。
// そのとき引数は受け付けない (-root で書き込み先を変えられないように)。
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"

	"github.com/gw31415/wakepi/internal/wakepi"
)

var version = "dev"

const usage = `usage: wakepi {wake,status,gadget,check,version} [-root DIR]

  wake      Mac を起こす (左 Shift を押して離す)。成功すると "wake-mac: sent"
  status    常駐: 疎通を判定し、結果を /dev/hidg1 で Mac に送り続ける
  gadget    USB ガジェット (キーボード hidg0 と状態レポート hidg1) を作る
  check     疎通の判定を 1 回だけする (終了コード 0 = OK)
  version   版を出す

  -root DIR   /dev・/etc・/run・/sys・/proc をこの下に読み替える (確認用)
  設定: /etc/wakepi/wakepi.conf (READY_TARGET、READY_CHECK、USB_VENDOR_ID など)
`

// usageError は引数の間違い (終了コード 2)。
type usageError string

func (e usageError) Error() string { return string(e) }

func main() {
	prog := "wakepi"
	var err error
	if filepath.Base(os.Args[0]) == "wake-mac" {
		prog = "wake-mac"
		if len(os.Args) > 1 {
			err = usageError("wake-mac は引数を取らない")
		} else {
			err = wake(wakepi.Paths{})
		}
	} else {
		err = run(os.Args[1:])
	}
	if err != nil {
		var ue usageError
		if errors.As(err, &ue) {
			fmt.Fprint(os.Stderr, usage)
			fmt.Fprintf(os.Stderr, "%s: error: %s\n", prog, ue)
			os.Exit(2)
		}
		fmt.Fprintf(os.Stderr, "%s: %v\n", prog, err)
		os.Exit(1)
	}
}

func run(args []string) error {
	if len(args) == 0 {
		return usageError("サブコマンドが要る")
	}
	sub := args[0]
	switch sub {
	case "version", "--version", "-v":
		fmt.Println(version)
		return nil
	case "help", "-h", "--help":
		fmt.Print(usage)
		return nil
	}
	fs := flag.NewFlagSet(sub, flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	root := fs.String("root", "/", "")
	fs.Usage = func() { fmt.Fprint(os.Stderr, usage) }
	if err := fs.Parse(args[1:]); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return nil
		}
		return usageError(err.Error())
	}
	if fs.NArg() > 0 {
		return usageError(fmt.Sprintf("%s は引数を取らない: %v", sub, fs.Args()))
	}
	p := wakepi.Paths{Root: *root}
	switch sub {
	case "wake":
		return wake(p)
	case "status":
		check, err := checker(p)
		if err != nil {
			return err
		}
		c, err := wakepi.ReadConf(p.Conf())
		if err != nil {
			return err
		}
		ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
		defer stop()
		return wakepi.Status(ctx, p, check, c.Get("SCREEN_REQUEST", ""), os.Stdout)
	case "gadget":
		c, err := wakepi.ReadConf(p.Conf())
		if err != nil {
			return err
		}
		return wakepi.Gadget(p, c)
	case "check":
		check, err := checker(p)
		if err != nil {
			return err
		}
		ctx, cancel := context.WithTimeout(context.Background(), wakepi.CheckTimeout)
		defer cancel()
		if err := check(ctx); err != nil {
			return fmt.Errorf("疎通なし: %w", err)
		}
		fmt.Println("ok")
		return nil
	}
	return usageError("知らないサブコマンド: " + sub)
}

func wake(p wakepi.Paths) error {
	if err := wakepi.Wake(p); err != nil {
		return err
	}
	fmt.Println("wake-mac: sent")
	return nil
}

func checker(p wakepi.Paths) (wakepi.Checker, error) {
	c, err := wakepi.ReadConf(p.Conf())
	if err != nil {
		return nil, err
	}
	return wakepi.NewChecker(c)
}
