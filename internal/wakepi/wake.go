package wakepi

import (
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// 左 Shift を押して離す (ブートキーボードの 8 バイトの入力レポート)。
var shiftTap = [][]byte{
	{0x02, 0, 0, 0, 0, 0, 0, 0},
	{0, 0, 0, 0, 0, 0, 0, 0},
}

// WakeTimeout は Mac がレポートを読むのを待つ時間。つながっていなければ書き込みが返らない。
var WakeTimeout = 5 * time.Second

// Wake は Mac を起こす。パッチ済み usb_f_hid の wakeup_on_write=1 により、/dev/hidg0 に書くと
// スリープ中のホストにリモートウェイクが飛ぶ。
//
// 起こした回数を先に増やしておく。Status がそれを状態レポートに載せ、Mac 側は起きた直後に回数が
// 増えていれば「wakepi が起こした」と判断して画面を暗くする。
func Wake(p Paths) error {
	if _, err := bumpWakeCount(p.WakeCount()); err != nil {
		return fmt.Errorf("起こした回数を書けない: %w", err)
	}
	return tapShift(p)
}

// tapShift は Shift を 1 回送る (起こした回数は増やさない)。WakeTimeout 待っても書けなければ失敗。
func tapShift(p Paths) error {
	done := make(chan error, 1)
	go func() {
		f, err := os.OpenFile(p.Keyboard(), os.O_WRONLY, 0)
		if err != nil {
			done <- err
			return
		}
		defer f.Close()
		for _, r := range shiftTap {
			if _, err := f.Write(r); err != nil {
				done <- err
				return
			}
		}
		done <- nil
	}()
	// 書き込みが詰まったままの goroutine は残るが、呼ぶ側はすぐ終了するので構わない。
	select {
	case err := <-done:
		if err != nil {
			return fmt.Errorf("failed to send key (Mac not connected?): %w", err)
		}
		return nil
	case <-time.After(WakeTimeout):
		return fmt.Errorf("failed to send key (Mac not connected?): %s 待っても書けない", WakeTimeout)
	}
}

// bumpWakeCount は path の数を 1 増やして (256 で 0 に戻る) 新しい値を返す。
// 同時に呼ばれても数えもらさないよう path.lock で排他し、書き換えは rename で行う。
func bumpWakeCount(path string) (int, error) {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return 0, err
	}
	lock, err := os.OpenFile(path+".lock", os.O_RDWR|os.O_CREATE, 0o644)
	if err != nil {
		return 0, err
	}
	defer lock.Close()
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX); err != nil {
		return 0, err
	}
	n := (ReadWakeCount(path) + 1) % 256
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, []byte(strconv.Itoa(n)+"\n"), 0o644); err != nil {
		return 0, err
	}
	return n, os.Rename(tmp, path)
}

// ReadWakeCount は起こした回数 (0–255)。読めなければ 0。
func ReadWakeCount(path string) int {
	b, err := os.ReadFile(path)
	if err != nil {
		return 0
	}
	n, err := strconv.Atoi(strings.TrimSpace(string(b)))
	if err != nil || n < 0 {
		return 0
	}
	return n % 256
}
