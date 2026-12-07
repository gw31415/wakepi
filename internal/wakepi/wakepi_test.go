package wakepi

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

func fakeRoot(t *testing.T) Paths {
	t.Helper()
	p := Paths{Root: t.TempDir()}
	for _, d := range []string{"dev", "etc/wakepi", "run", "proc", "sys/kernel/config/usb_gadget"} {
		if err := os.MkdirAll(p.join(d), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	return p
}

func TestReadConf(t *testing.T) {
	p := fakeRoot(t)
	os.WriteFile(p.Conf(), []byte(strings.Join([]string{
		"# comment",
		"READY_TARGET=my-vps    # 後ろのコメント",
		`USB_PRODUCT_NAME="wakepi # keyboard"`,
		"# USB_VENDOR_ID=0x1234",
		"  READY_CHECK = '/bin/true' ",
		"garbage",
	}, "\n")), 0o644)
	c, err := ReadConf(p.Conf())
	if err != nil {
		t.Fatal(err)
	}
	want := Conf{"READY_TARGET": "my-vps", "USB_PRODUCT_NAME": "wakepi # keyboard", "READY_CHECK": "/bin/true"}
	if len(c) != len(want) {
		t.Fatalf("got %v, want %v", c, want)
	}
	for k, v := range want {
		if c[k] != v {
			t.Errorf("%s = %q, want %q", k, c[k], v)
		}
	}
	if c, err := ReadConf(filepath.Join(p.Root, "nope")); err != nil || len(c) != 0 {
		t.Errorf("無いファイルは空: %v %v", c, err)
	}
}

func TestWakeWritesShiftAndCounts(t *testing.T) {
	p := fakeRoot(t)
	os.WriteFile(p.Keyboard(), nil, 0o644)
	os.MkdirAll(filepath.Dir(p.WakeCount()), 0o755)
	os.WriteFile(p.WakeCount(), []byte("255\n"), 0o644)
	if err := Wake(p); err != nil {
		t.Fatal(err)
	}
	got, _ := os.ReadFile(p.Keyboard())
	if want := append(append([]byte{}, shiftTap[0]...), shiftTap[1]...); !bytes.Equal(got, want) {
		t.Errorf("hidg0 = % x, want % x", got, want)
	}
	if n := ReadWakeCount(p.WakeCount()); n != 0 {
		t.Errorf("255 の次は 0: %d", n)
	}
	if err := Wake(p); err != nil {
		t.Fatal(err)
	}
	if n := ReadWakeCount(p.WakeCount()); n != 1 {
		t.Errorf("count = %d, want 1", n)
	}
}

func TestWakeCountConcurrent(t *testing.T) {
	p := fakeRoot(t)
	var wg sync.WaitGroup
	for range 50 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if _, err := bumpWakeCount(p.WakeCount()); err != nil {
				t.Error(err)
			}
		}()
	}
	wg.Wait()
	if n := ReadWakeCount(p.WakeCount()); n != 50 {
		t.Errorf("count = %d, want 50", n)
	}
}

func TestWakeTimesOutWhenNobodyReads(t *testing.T) {
	p := fakeRoot(t)
	// 読み手のいない FIFO は open が返らない (Mac が読まないキーボードの代わり)
	if err := syscall.Mkfifo(p.Keyboard(), 0o644); err != nil {
		t.Fatal(err)
	}
	defer func(d time.Duration) { WakeTimeout = d }(WakeTimeout)
	WakeTimeout = 200 * time.Millisecond
	err := Wake(p)
	if err == nil || !strings.Contains(err.Error(), "failed to send key") {
		t.Fatalf("err = %v", err)
	}
	// 読み手を付けて、詰まっていた goroutine を終わらせる
	if f, err := os.OpenFile(p.Keyboard(), os.O_RDONLY|syscall.O_NONBLOCK, 0); err == nil {
		f.Close()
	}
}

func TestWakeFailsWithoutDevice(t *testing.T) {
	p := fakeRoot(t)
	if err := Wake(p); err == nil {
		t.Fatal("hidg0 が無いのに成功した")
	}
}

func shortTimes(t *testing.T) {
	t.Helper()
	tick, interval, prep := Tick, Interval, PrepareWindow
	t.Cleanup(func() { Tick, Interval, PrepareWindow = tick, interval, prep })
	Tick, Interval = 10*time.Millisecond, 50*time.Millisecond
}

// reports は hidg1 の代わりの普通のファイルから 8 バイトずつ取り出す。
func reports(t *testing.T, p Paths) [][]byte {
	t.Helper()
	b, _ := os.ReadFile(p.Report())
	var out [][]byte
	for len(b) >= 8 {
		out = append(out, b[:8])
		b = b[8:]
	}
	return out
}

func TestStatusReportsStates(t *testing.T) {
	shortTimes(t)
	p := fakeRoot(t)
	os.WriteFile(p.Report(), nil, 0o644)
	os.WriteFile(p.Uptime(), []byte("10.00 5.00\n"), 0o644) // 起きたばかり
	var ok atomic.Bool
	check := func(ctx context.Context) error {
		if ok.Load() {
			return nil
		}
		return errors.New("down")
	}
	ctx, cancel := context.WithCancel(context.Background())
	var log bytes.Buffer
	done := make(chan error, 1)
	go func() { done <- Status(ctx, p, check, "", &log) }()

	waitFor(t, func() bool { return len(reports(t, p)) >= 2 })
	if r := reports(t, p)[0]; r[0] != 1 || r[1] != StatePreparing {
		t.Errorf("起動直後は準備中: % x", r)
	}

	ok.Store(true)
	waitFor(t, func() bool { r := reports(t, p); return r[len(r)-1][1] == StateOK })

	// 起こした回数が増えたら、待たずに載る
	os.MkdirAll(filepath.Dir(p.WakeCount()), 0o755)
	os.WriteFile(p.WakeCount(), []byte("7\n"), 0o644)
	waitFor(t, func() bool { r := reports(t, p); return r[len(r)-1][3] == 7 })

	// 一度通った後に落ちたら失敗
	ok.Store(false)
	waitFor(t, func() bool { r := reports(t, p); return r[len(r)-1][1] == StateFailed })

	cancel()
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	rs := reports(t, p)
	for i := 1; i < len(rs); i++ {
		if rs[i][2] != rs[i-1][2]+1 {
			t.Errorf("番号が続かない: %d → %d", rs[i-1][2], rs[i][2])
		}
		if !bytes.Equal(rs[i][4:], []byte{0, 0, 0, 0}) {
			t.Errorf("4–7 は 0: % x", rs[i])
		}
	}
	if !strings.Contains(log.String(), "state 0 -> 1") || !strings.Contains(log.String(), "state 1 -> 2") {
		t.Errorf("log = %q", log.String())
	}
}

func TestStatusFailsAfterPrepareWindow(t *testing.T) {
	shortTimes(t)
	p := fakeRoot(t)
	os.WriteFile(p.Report(), nil, 0o644)
	os.WriteFile(p.Uptime(), []byte("1000.00 5.00\n"), 0o644) // 起動から時間が経っている
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go Status(ctx, p, func(context.Context) error { return errors.New("down") }, "", &bytes.Buffer{})
	waitFor(t, func() bool { r := reports(t, p); return len(r) > 0 && r[len(r)-1][1] == StateFailed })
}

func TestStatusSurvivesMissingDevice(t *testing.T) {
	shortTimes(t)
	p := fakeRoot(t) // hidg1 はまだ無い (USB が抜けている)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go Status(ctx, p, func(context.Context) error { return nil }, "", &bytes.Buffer{})
	time.Sleep(50 * time.Millisecond)
	os.WriteFile(p.Report(), nil, 0o644) // 挿さった
	waitFor(t, func() bool { r := reports(t, p); return len(r) > 0 && r[len(r)-1][1] == StateOK })
}

func TestStatusDropsWhenNotRead(t *testing.T) {
	shortTimes(t)
	p := fakeRoot(t)
	// 読み手がいて、読まない FIFO (スリープ中の Mac)。書き込みが詰まらず、捨てて続けること
	if err := syscall.Mkfifo(p.Report(), 0o644); err != nil {
		t.Fatal(err)
	}
	r, err := os.OpenFile(p.Report(), os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	// FIFO のバッファを先に埋めておく
	fill, err := syscall.Open(p.Report(), syscall.O_WRONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		t.Fatal(err)
	}
	for {
		if _, err := syscall.Write(fill, make([]byte, 512)); err != nil {
			if !errors.Is(err, syscall.EAGAIN) {
				t.Fatal(err)
			}
			break
		}
	}
	syscall.Close(fill)
	ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer cancel()
	var log bytes.Buffer
	done := make(chan error, 1)
	go func() { done <- Status(ctx, p, func(context.Context) error { return nil }, "", &log) }()
	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(log.String(), "state 0 -> 1") {
			t.Errorf("書けない間も判定は続く: %q", log.String())
		}
	case <-time.After(2 * time.Second):
		t.Fatal("書き込みで止まった")
	}
}

func TestNewChecker(t *testing.T) {
	if _, err := NewChecker(Conf{}); err == nil {
		t.Error("READY_TARGET が無いのに作れた")
	}
	ok, _ := NewChecker(Conf{"READY_CHECK": "true"})
	if err := ok(context.Background()); err != nil {
		t.Error(err)
	}
	ng, _ := NewChecker(Conf{"READY_CHECK": "false"})
	if err := ng(context.Background()); err == nil {
		t.Error("false が通った")
	}
}

func TestGadget(t *testing.T) {
	p := fakeRoot(t)
	os.MkdirAll(filepath.Join(p.UDC(), "20980000.usb"), 0o755)
	g := p.Gadget()
	c := Conf{"USB_PRODUCT_NAME": "test kbd"}
	if err := Gadget(p, c); err != nil {
		t.Fatal(err)
	}
	read := func(rel string) string {
		b, err := os.ReadFile(filepath.Join(g, rel))
		if err != nil {
			t.Fatal(err)
		}
		return string(b)
	}
	for rel, want := range map[string]string{
		"idVendor":                           "0x1d6b\n",
		"idProduct":                          "0x0104\n",
		"strings/0x409/product":              "test kbd\n",
		"configs/c.1/bmAttributes":           "0xa0\n",
		"functions/hid.usb0/protocol":        "1\n",
		"functions/hid.usb1/protocol":        "0\n",
		"functions/hid.usb1/no_out_endpoint": "1\n",
		"UDC":                                "20980000.usb\n",
	} {
		if got := read(rel); got != want {
			t.Errorf("%s = %q, want %q", rel, got, want)
		}
	}
	if got := read("functions/hid.usb0/report_desc"); got != string(keyboardReportDesc) {
		t.Errorf("report_desc が違う")
	}
	for _, f := range []string{"hid.usb0", "hid.usb1"} {
		target, err := os.Readlink(filepath.Join(g, "configs/c.1", f))
		if err != nil || target != filepath.Join(g, "functions", f) {
			t.Errorf("%s → %q (%v)", f, target, err)
		}
	}
	if _, err := os.Stat(filepath.Join(g, "functions/hid.usb0/wakeup_on_write")); err == nil {
		t.Error("無い wakeup_on_write を作った")
	}
	// もう 1 回呼んでも何もしない
	os.WriteFile(filepath.Join(g, "UDC"), []byte("kept\n"), 0o644)
	if err := Gadget(p, c); err != nil {
		t.Fatal(err)
	}
	if read("UDC") != "kept\n" {
		t.Error("あるのに作り直した")
	}
}

func TestGadgetWakeupOnWrite(t *testing.T) {
	p := fakeRoot(t)
	// 本物の configfs は mkdir で属性ができる。ここでは先に置いておく
	for _, f := range []string{"hid.usb0", "hid.usb1"} {
		d := filepath.Join(p.Gadget(), "functions", f)
		os.MkdirAll(d, 0o755)
		os.WriteFile(filepath.Join(d, "wakeup_on_write"), []byte("0\n"), 0o644)
	}
	// パッチ済みのカーネル部品があるときだけ出る属性。あれば書き、無ければ作らない
	w := &writer{dir: p.Gadget()}
	w.writeIfExists("functions/hid.usb0/wakeup_on_write", "1")
	w.writeIfExists("functions/hid.usb1/wakeup_on_write", "0")
	w.writeIfExists("functions/hid.usb2/wakeup_on_write", "1")
	if w.err != nil {
		t.Fatal(w.err)
	}
	b, _ := os.ReadFile(filepath.Join(p.Gadget(), "functions/hid.usb0/wakeup_on_write"))
	if string(b) != "1\n" {
		t.Errorf("wakeup_on_write = %q", b)
	}
}

func TestGadgetNoUDC(t *testing.T) {
	defer func(d time.Duration) { UDCWait = d }(UDCWait)
	UDCWait = 50 * time.Millisecond
	if err := Gadget(fakeRoot(t), Conf{}); err == nil {
		t.Fatal("UDC が無いのに成功した")
	}
}

func waitFor(t *testing.T, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatal("待っても条件にならない")
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestMacState(t *testing.T) {
	for _, c := range []struct {
		ready       bool
		usb, screen string
		want        string
	}{
		{false, "configured", "on", MacOffline},
		{true, "not attached", "", MacOffline},
		{true, "suspended", "on", MacSleep},
		{true, "configured", "on", MacScreenOn},
		{true, "configured", "off", MacScreenOff},
		{true, "configured", "", MacAwake},
		{true, "", "on", MacScreenOn}, // UDC が読めないときは疎通と画面だけで決める
	} {
		if got := macState(c.ready, c.usb, c.screen).Mac; got != c.want {
			t.Errorf("macState(%v, %q, %q) = %s, want %s", c.ready, c.usb, c.screen, got, c.want)
		}
	}
}

func TestStatusWritesMacState(t *testing.T) {
	shortTimes(t)
	p := fakeRoot(t)
	os.MkdirAll(p.join("sys/class/udc/20980000.usb"), 0o755)
	os.WriteFile(p.join("sys/class/udc/20980000.usb/state"), []byte("configured\n"), 0o644)
	// Mac からの出力レポートの代わりに、普通のファイルの先頭に「画面が消えている」を置く
	// (読んだ後の書き込みはその後ろに続くので、読み返さない)
	os.WriteFile(p.Report(), []byte{1, 2, 0, 0, 0, 0, 0, 0}, 0o644)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	var log bytes.Buffer
	go Status(ctx, p, func(context.Context) error { return nil }, "", &log)
	read := func() MacState {
		var st MacState
		b, _ := os.ReadFile(p.MacState())
		json.Unmarshal(b, &st)
		return st
	}
	waitFor(t, func() bool { return read().Mac == MacScreenOff })
	if st := read(); !st.Ready || st.USB != "configured" || st.Screen != "off" {
		t.Errorf("mac.json = %+v", st)
	}
	os.WriteFile(p.join("sys/class/udc/20980000.usb/state"), []byte("suspended\n"), 0o644)
	waitFor(t, func() bool { return read().Mac == MacSleep })
}

func TestReadScreenRequest(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mac-screen")
	now := time.Now()
	if _, _, ok := readScreenRequest(path, now); ok {
		t.Error("無いときは ok=false")
	}
	os.WriteFile(path, []byte(fmt.Sprintf("off %d\n", now.UnixNano())), 0o644)
	if on, tok, ok := readScreenRequest(path, now); !ok || on || tok == "" {
		t.Errorf("off: %v %q %v", on, tok, ok)
	}
	os.WriteFile(path, []byte(fmt.Sprintf("on %d\n", now.Add(-time.Minute).UnixNano())), 0o644)
	if _, _, ok := readScreenRequest(path, now); ok {
		t.Error("古い要求は捨てる")
	}
	os.WriteFile(path, []byte("on soon\n"), 0o644)
	if _, _, ok := readScreenRequest(path, now); ok {
		t.Error("壊れた要求は捨てる")
	}
}

func TestScreenOnNeedsKey(t *testing.T) {
	cases := []struct {
		usb, screen string
		want        bool
	}{
		{"suspended", "", true},
		{"configured", "off", true}, // ディスプレイがスリープしているだけでも、本物のキーでつける
		{"configured", "", true},    // 画面の状態が届いていない
		{"configured", "on", false},
	}
	for _, c := range cases {
		if got := screenOnNeedsKey(c.usb, c.screen); got != c.want {
			t.Errorf("screenOnNeedsKey(%q, %q) = %v, want %v", c.usb, c.screen, got, c.want)
		}
	}
}

func TestStatusSendsScreenCommand(t *testing.T) {
	shortTimes(t)
	p := fakeRoot(t)
	os.MkdirAll(p.join("sys/class/udc/20980000.usb"), 0o755)
	os.WriteFile(p.join("sys/class/udc/20980000.usb/state"), []byte("configured\n"), 0o644)
	os.WriteFile(p.Report(), nil, 0o644)
	os.WriteFile(p.Keyboard(), nil, 0o644)
	request := filepath.Join(t.TempDir(), "mac-screen")
	// 起動前から残っている古い要求は送らない
	os.WriteFile(request, []byte(fmt.Sprintf("off %d\n", time.Now().Add(-time.Hour).UnixNano())), 0o644)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go Status(ctx, p, func(context.Context) error { return nil }, request, &bytes.Buffer{})
	commands := func() []byte {
		b, _ := os.ReadFile(p.Report())
		var out []byte
		for i := 0; i+8 <= len(b); i += 8 {
			if b[i] == 2 {
				out = append(out, b[i+1])
			}
		}
		return out
	}
	time.Sleep(100 * time.Millisecond)
	if c := commands(); len(c) != 0 {
		t.Fatalf("古い要求を送った: %v", c)
	}
	os.WriteFile(request, []byte(fmt.Sprintf("off %d\n", time.Now().UnixNano())), 0o644)
	waitFor(t, func() bool { return bytes.Equal(commands(), []byte{ScreenDarken}) })
	if b, _ := os.ReadFile(p.Keyboard()); len(b) != 0 {
		t.Errorf("消すときにキーを送った: % x", b)
	}
	os.WriteFile(request, []byte(fmt.Sprintf("on %d\n", time.Now().UnixNano())), 0o644)
	waitFor(t, func() bool { return bytes.Equal(commands(), []byte{ScreenDarken, ScreenShow}) })
	// 画面の状態が届いていない (消えているかもしれない) ので、つけるときは Shift も送る
	shift := append(append([]byte{}, shiftTap[0]...), shiftTap[1]...)
	waitFor(t, func() bool { b, _ := os.ReadFile(p.Keyboard()); return bytes.Equal(b, shift) })
	time.Sleep(100 * time.Millisecond)
	if c := commands(); len(c) != 2 {
		t.Errorf("同じ要求を 2 度送った: %v", c)
	}
}
