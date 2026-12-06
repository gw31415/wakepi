package wakepi

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"time"
)

// ブートキーボード (修飾 8 個・予約・LED 5 個・キー 6 個) のレポート記述子。
var keyboardReportDesc = []byte{
	0x05, 0x01, 0x09, 0x06, 0xa1, 0x01, 0x05, 0x07, 0x19, 0xe0, 0x29, 0xe7, 0x15, 0x00, 0x25, 0x01,
	0x75, 0x01, 0x95, 0x08, 0x81, 0x02, 0x95, 0x01, 0x75, 0x08, 0x81, 0x03, 0x95, 0x05, 0x75, 0x01,
	0x05, 0x08, 0x19, 0x01, 0x29, 0x05, 0x91, 0x02, 0x95, 0x01, 0x75, 0x03, 0x91, 0x03, 0x95, 0x06,
	0x75, 0x08, 0x15, 0x00, 0x25, 0x65, 0x05, 0x07, 0x19, 0x00, 0x29, 0x65, 0x81, 0x00, 0xc0,
}

// 状態レポートの口。ベンダー定義 (usage page 0xFF00) の 8 バイトの入力レポート (Pi → Mac) と
// 8 バイトの出力レポート (Mac → Pi、画面の状態)。出力は OUT エンドポイントを作らず (no_out_endpoint)、
// コントロール転送の SET_REPORT で受ける。Status が /dev/hidg1 から読む。
var statusReportDesc = []byte{
	0x06, 0x00, 0xff, 0x09, 0x01, 0xa1, 0x01, 0x15, 0x00, 0x26, 0xff, 0x00, 0x75, 0x08, 0x95, 0x08,
	0x09, 0x01, 0x81, 0x02, 0x09, 0x02, 0x91, 0x02, 0xc0,
}

// UDCWait は dwc2 (UDC) が現れるのを待つ時間。起動のごく早い段階で動くため。
var UDCWait = 10 * time.Second

// Gadget は configfs で USB ガジェット (キーボード hidg0 と状態レポート hidg1) を作り、Mac につなぐ。
// すでにあれば何もしない。USB の ID と名前は設定の USB_VENDOR_ID・USB_PRODUCT_ID・USB_PRODUCT_NAME
// (Mac 側の defaults の usbVendorID などと揃える)。
func Gadget(p Paths, c Conf) error {
	if p.IsReal() {
		for _, m := range []string{"libcomposite", "dwc2"} {
			if out, err := exec.Command("modprobe", m).CombinedOutput(); err != nil {
				return fmt.Errorf("modprobe %s: %v: %s", m, err, out)
			}
		}
	}
	udc, err := waitUDC(p.UDC(), UDCWait)
	if err != nil {
		return err
	}
	g := p.Gadget()
	if _, err := os.Stat(g); err == nil {
		return nil
	}
	w := &writer{dir: g}
	w.mkdir("")
	w.write("idVendor", c.Get("USB_VENDOR_ID", "0x1d6b"))
	w.write("idProduct", c.Get("USB_PRODUCT_ID", "0x0104"))
	w.write("bcdDevice", "0x0100")
	w.write("bcdUSB", "0x0200")
	w.mkdir("strings/0x409")
	w.write("strings/0x409/serialnumber", "wakepi")
	w.write("strings/0x409/manufacturer", "wakepi")
	w.write("strings/0x409/product", c.Get("USB_PRODUCT_NAME", "wakepi keyboard"))
	w.mkdir("configs/c.1/strings/0x409")
	w.write("configs/c.1/strings/0x409/configuration", "keyboard")
	w.write("configs/c.1/bmAttributes", "0xa0") // バス給電 + リモートウェイク
	w.write("configs/c.1/MaxPower", "100")

	// キーボード。パッチ済み usb_f_hid (wakemod) なら、書き込み時にスリープ中のホストを起こす
	w.mkdir("functions/hid.usb0")
	w.write("functions/hid.usb0/protocol", "1") // keyboard
	w.write("functions/hid.usb0/subclass", "1") // boot interface
	w.write("functions/hid.usb0/report_length", "8")
	w.writeIfExists("functions/hid.usb0/wakeup_on_write", "1")
	w.writeRaw("functions/hid.usb0/report_desc", keyboardReportDesc)
	w.link("functions/hid.usb0", "configs/c.1/hid.usb0")

	// 状態を Mac に伝える口 (Status が書く)。ここへの書き込みでは Mac を起こさない
	w.mkdir("functions/hid.usb1")
	w.write("functions/hid.usb1/protocol", "0")
	w.write("functions/hid.usb1/subclass", "0")
	w.write("functions/hid.usb1/report_length", "8")
	w.write("functions/hid.usb1/no_out_endpoint", "1")
	w.writeIfExists("functions/hid.usb1/wakeup_on_write", "0")
	w.writeRaw("functions/hid.usb1/report_desc", statusReportDesc)
	w.link("functions/hid.usb1", "configs/c.1/hid.usb1")

	w.write("UDC", udc)
	return w.err
}

func waitUDC(dir string, wait time.Duration) (string, error) {
	deadline := time.Now().Add(wait)
	for {
		if ents, err := os.ReadDir(dir); err == nil && len(ents) > 0 {
			names := make([]string, len(ents))
			for i, e := range ents {
				names[i] = e.Name()
			}
			sort.Strings(names)
			return names[0], nil
		}
		if time.Now().After(deadline) {
			return "", fmt.Errorf("%s に UDC が出ない (config.txt の dtoverlay=dwc2,dr_mode=peripheral は?)", dir)
		}
		time.Sleep(100 * time.Millisecond)
	}
}

// writer は configfs に順に書く。最初の失敗で止め、以後は何もしない。
type writer struct {
	dir string
	err error
}

func (w *writer) path(rel string) string { return filepath.Join(w.dir, rel) }

func (w *writer) mkdir(rel string) {
	if w.err == nil {
		w.err = os.MkdirAll(w.path(rel), 0o755)
	}
}

// write は echo と同じく改行を付けて書く。
func (w *writer) write(rel, v string) { w.writeRaw(rel, []byte(v+"\n")) }

func (w *writer) writeRaw(rel string, b []byte) {
	if w.err == nil {
		if err := os.WriteFile(w.path(rel), b, 0o644); err != nil {
			w.err = fmt.Errorf("%s: %w", rel, err)
		}
	}
}

// writeIfExists は属性があるときだけ書く (パッチ済みのカーネル部品にしか無いもの)。
func (w *writer) writeIfExists(rel, v string) {
	if w.err != nil {
		return
	}
	if _, err := os.Stat(w.path(rel)); errors.Is(err, fs.ErrNotExist) {
		return
	}
	w.write(rel, v)
}

// link は configfs のリンクを張る。configfs はリンク先をその場で引くので絶対パスで渡す。
func (w *writer) link(target, rel string) {
	if w.err == nil {
		w.err = os.Symlink(w.path(target), w.path(rel))
	}
}
