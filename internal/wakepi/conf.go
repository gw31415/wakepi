// Package wakepi は Pi Zero W を Mac の USB キーボードにして、Mac をスリープから起こす部品をまとめる。
//
// パスはすべて Root の下に置く。本番は "/"。テストや Mac での確認では一時フォルダを Root にして、
// /dev/hidg0 などを普通のファイルや FIFO で置き換える。
package wakepi

import (
	"bufio"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
)

// Paths は wakepi が触る場所。
type Paths struct {
	Root string
}

func (p Paths) join(rel string) string { return filepath.Join(p.root(), rel) }

func (p Paths) root() string {
	if p.Root == "" {
		return "/"
	}
	return p.Root
}

func (p Paths) Conf() string      { return p.join("etc/wakepi/wakepi.conf") }
func (p Paths) Keyboard() string  { return p.join("dev/hidg0") }
func (p Paths) Report() string    { return p.join("dev/hidg1") }
func (p Paths) WakeCount() string { return p.join("run/wakepi/wake-count") }
func (p Paths) MacState() string  { return p.join("run/wakepi/mac.json") }
func (p Paths) Uptime() string    { return p.join("proc/uptime") }
func (p Paths) Gadget() string    { return p.join("sys/kernel/config/usb_gadget/wakepi") }
func (p Paths) UDC() string       { return p.join("sys/class/udc") }

// IsReal は本物の / を相手にしているか (modprobe などを動かしてよいか)。
func (p Paths) IsReal() bool { return filepath.Clean(p.root()) == "/" }

// Conf は /etc/wakepi/wakepi.conf の KEY=VALUE。
type Conf map[string]string

// ReadConf は KEY=VALUE を読む。# から後ろは捨て、値を囲む引用符は外す。無ければ空。
// 以前は sh で `. wakepi.conf` していたので、その範囲の書き方 (代入だけ) を読めればよい。
func ReadConf(path string) (Conf, error) {
	c := Conf{}
	f, err := os.Open(path)
	if errors.Is(err, fs.ErrNotExist) {
		return c, nil
	}
	if err != nil {
		return nil, err
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line := sc.Text()
		k, v, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		k = strings.TrimSpace(k)
		if strings.HasPrefix(k, "#") || k == "" {
			continue
		}
		v = strings.TrimSpace(v)
		if q := v[:min(1, len(v))]; q == `"` || q == `'` {
			// 引用符の中の # はコメントではない
			if end := strings.Index(v[1:], q); end >= 0 {
				c[k] = v[1 : 1+end]
				continue
			}
		}
		v, _, _ = strings.Cut(v, "#")
		c[k] = strings.Trim(strings.TrimSpace(v), `"'`)
	}
	return c, sc.Err()
}

// Get は値を返す。無いか空なら def。
func (c Conf) Get(key, def string) string {
	if v := c[key]; v != "" {
		return v
	}
	return def
}
