package wakepi

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// 状態レポートの「状態」。
const (
	StatePreparing = 0 // 起動から PrepareWindow 以内で、まだ一度も通っていない
	StateOK        = 1
	StateFailed    = 2
)

// Status の時間の決まり。テストで縮める。
var (
	Tick          = 500 * time.Millisecond
	Interval      = 5 * time.Second
	CheckTimeout  = 15 * time.Second
	PrepareWindow = 180 * time.Second
)

// Checker は疎通の判定を 1 回する。nil が疎通 OK。
type Checker func(ctx context.Context) error

// NewChecker は設定から判定を作る。READY_CHECK があればそのコマンド (終了コード 0 = OK) を
// シェルを通さずに動かす。無ければ READY_TARGET に tailscale ping する。
//
// Claude.ai からは VPS → Tailscale → wakepi の経路で起こすので、既定では VPS に Tailscale で
// 届くかを見る。中継 (DERP) 経由でも届けば十分なので、直接接続を待たない。
func NewChecker(c Conf) (Checker, error) {
	if cmd := c.Get("READY_CHECK", ""); cmd != "" {
		return commandChecker(cmd), nil
	}
	target := c.Get("READY_TARGET", "")
	if target == "" {
		return nil, errors.New("READY_TARGET (疎通を見る相手の tailnet 名) を /etc/wakepi/wakepi.conf に書く")
	}
	return commandChecker("tailscale", "ping", "--until-direct=false", "-c", "1", "--timeout", "5s", target), nil
}

func commandChecker(name string, args ...string) Checker {
	return func(ctx context.Context) error {
		cmd := exec.CommandContext(ctx, name, args...)
		cmd.Stdout, cmd.Stderr = io.Discard, io.Discard
		return cmd.Run()
	}
}

// Report は Mac に送る 8 バイト: [版=1, 状態, 番号, 起こした回数, 0...]
func Report(state, seq, wakeCount int) []byte {
	return []byte{1, byte(state), byte(seq), byte(wakeCount), 0, 0, 0, 0}
}

// 画面の指示 (CommandReport の 2 バイト目)。
const (
	ScreenShow   = 1 // 戻す (wakepi-screenlock restore と同じ。消えているディスプレイもつける)
	ScreenDarken = 2 // 消す (wakepi-screenlock darken と同じ)
)

// CommandReport は Mac への画面の指示: [種類=2, 指示, 番号, 0...]。古い Mac アプリは 1 バイト目が 1 でないので読み捨てる。
func CommandReport(cmd, seq int) []byte {
	return []byte{2, byte(cmd), byte(seq), 0, 0, 0, 0, 0}
}

// ScreenRequestMaxAge より古い要求は捨てる (起動したときに残っていた要求で画面を変えないため)。
// CommandWait はスリープから起こすときなど、Mac が読めるようになるまで指示を持っておく長さ。
var (
	ScreenRequestMaxAge = 30 * time.Second
	CommandWait         = 20 * time.Second
)

// readScreenRequest は要求ファイル「on <UnixNano>」「off <UnixNano>」を読む。
// 戻り値の token は中身そのもの (同じ要求を 2 度実行しないため)。古い・壊れているときは ok=false。
func readScreenRequest(path string, now time.Time) (on bool, token string, ok bool) {
	b, err := os.ReadFile(path)
	if err != nil {
		return false, "", false
	}
	f := strings.Fields(string(b))
	if len(f) != 2 || (f[0] != "on" && f[0] != "off") {
		return false, "", false
	}
	ns, err := strconv.ParseInt(f[1], 10, 64)
	if err != nil {
		return false, "", false
	}
	if age := now.Sub(time.Unix(0, ns)); age > ScreenRequestMaxAge || age < -ScreenRequestMaxAge {
		return false, "", false
	}
	return f[0] == "on", strings.Join(f, " "), true
}

// screenOnNeedsKey は「つける」の要求で Shift を送るか。Mac がスリープ中か、画面がついていると知らされていないとき。
//
// Mac のアプリが「ユーザーの操作あり」を宣言するだけでは、消えていたディスプレイは約 10 秒でまた消える
// (キーやトラックパッドの操作が無いため)。USB キーボードの本物のキーなら人が触れたのと同じ扱いになり、
// 画面はいつものディスプレイのスリープの時間までついている。
func screenOnNeedsKey(usb, screen string) bool {
	return usb == "suspended" || screen != "on"
}

// Mac の様子 (Mac の状態ファイル mac.json の "mac")。
const (
	MacOffline   = "offline"    // 疎通なし、または USB で Mac に挿さっていない
	MacSleep     = "sleep"      // Mac がスリープ中 (USB が suspended)
	MacScreenOff = "screen-off" // 起きているが画面が消えている (ディスプレイのスリープ、wakepi が暗くした)
	MacScreenOn  = "screen-on"  // 起きていて画面がついている
	MacAwake     = "awake"      // 起きているが、画面の状態が Mac から届いていない (アプリが古い・動いていないなど)
)

// MacState は /run/wakepi/mac.json に書く中身。HomeKit などほかのプログラムが読む。
type MacState struct {
	Mac    string `json:"mac"`
	Ready  bool   `json:"ready"`  // 疎通 OK
	USB    string `json:"usb"`    // UDC の状態 (configured / suspended / not attached など。読めなければ "")
	Screen string `json:"screen"` // Mac が出力レポートで知らせた画面: on / off (届いていなければ "")
}

// MacReportStale より長く Mac から画面の状態が届かなければ、届いていないものとして扱う (Mac は 5 秒ごとに送る)。
var MacReportStale = 15 * time.Second

// macState は判定・USB・Mac からの画面の状態をまとめる。
func macState(ready bool, usb, screen string) MacState {
	st := MacState{Ready: ready, USB: usb, Screen: screen}
	switch {
	case !ready || usb == "not attached":
		st.Mac = MacOffline
	case usb == "suspended":
		st.Mac = MacSleep
	case screen == "on":
		st.Mac = MacScreenOn
	case screen == "off":
		st.Mac = MacScreenOff
	default:
		st.Mac = MacAwake
	}
	return st
}

// udcState は USB の口 (UDC) の状態。読めなければ ""。
func udcState(p Paths) string {
	ents, err := os.ReadDir(p.UDC())
	if err != nil || len(ents) == 0 {
		return ""
	}
	b, err := os.ReadFile(filepath.Join(p.UDC(), ents[0].Name(), "state"))
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(b))
}

// writeMacState は mac.json を書き換える (rename で、読み手が途中を見ないように)。
func writeMacState(path string, st MacState) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	b, _ := json.Marshal(st)
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, append(b, '\n'), 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// Status は疎通の判定を Interval ごとに裏で走らせ、結果を /dev/hidg1 (ベンダー定義 HID) で Mac に送り続ける。
// 起こした回数 (Wake が書く) が増えたら Interval を待たずにすぐ送る。ctx が終わるまで返らない。
//
// Mac がスリープ中は読まれないので、書き込みは非ブロッキングにして、書けなければ捨てる
// (この口は wakeup_on_write=0 なので Mac を起こさない)。
//
// 同じ口で Mac から画面の状態 (出力レポート [版=1, 画面 1=つく 2=消えている, 0...]) を受け、
// 疎通・USB の状態と合わせて /run/wakepi/mac.json に書く (変わったときと、30 秒ごと)。
//
// request (wakepi.conf の SCREEN_REQUEST。空なら使わない) に「on」「off」の要求が書かれたら、画面の指示
// (CommandReport) を Mac に送る。on のとき Mac がスリープ中か画面が消えていれば、先に Shift を送る
// (screenOnNeedsKey)。このときは起こした回数を増やさないので、Mac は人が起こしたものとして画面を暗くしない。
func Status(ctx context.Context, p Paths, check Checker, request string, log io.Writer) error {
	start := time.Now()
	var (
		everOK    bool
		state     = StatePreparing
		lastState = -1
		seq       int
		fd        = -1
		result    chan error
		nextCheck time.Time
		lastSent  time.Time
		sentCount = -1
		screen    string
		screenAt  time.Time
		lastMac   MacState
		macAt     time.Time
		buf       = make([]byte, 64)
		reqToken  string
		command   []byte
		cmdUntil  time.Time
	)
	defer func() {
		if fd >= 0 {
			syscall.Close(fd)
		}
	}()
	tick := time.NewTicker(Tick)
	defer tick.Stop()
	for {
		now := time.Now()
		if result == nil && !now.Before(nextCheck) {
			result = make(chan error, 1)
			nextCheck = now.Add(Interval)
			go func(ch chan<- error) {
				cctx, cancel := context.WithTimeout(ctx, CheckTimeout)
				defer cancel()
				ch <- check(cctx)
			}(result)
		}
		if result != nil {
			select {
			case err := <-result:
				result = nil
				switch {
				case err == nil:
					everOK, state = true, StateOK
				case !everOK && uptime(p, start) < PrepareWindow:
					state = StatePreparing
				default:
					state = StateFailed
				}
			default:
			}
		}
		if state != lastState {
			if lastState < 0 {
				fmt.Fprintf(log, "state - -> %d\n", state)
			} else {
				fmt.Fprintf(log, "state %d -> %d\n", lastState, state)
			}
			lastState = state
		}
		if fd < 0 {
			fd, _ = syscall.Open(p.Report(), syscall.O_RDWR|syscall.O_NONBLOCK|syscall.O_CLOEXEC, 0)
		}
		for fd >= 0 {
			n, err := syscall.Read(fd, buf)
			if err != nil || n <= 0 {
				break
			}
			if n >= 2 && buf[0] == 1 && (buf[1] == 1 || buf[1] == 2) {
				screen, screenAt = map[byte]string{1: "on", 2: "off"}[buf[1]], now
			}
		}
		if now.Sub(screenAt) > MacReportStale {
			screen = ""
		}
		if st := macState(state == StateOK, udcState(p), screen); st != lastMac || now.Sub(macAt) >= 30*time.Second {
			if st.Mac != lastMac.Mac {
				fmt.Fprintf(log, "mac %s (usb %q, screen %q)\n", st.Mac, st.USB, st.Screen)
			}
			if err := writeMacState(p.MacState(), st); err == nil {
				lastMac, macAt = st, now
			}
		}

		if request != "" {
			if on, token, ok := readScreenRequest(request, now); ok && token != reqToken {
				reqToken = token
				seq = (seq + 1) % 256
				cmd, name := ScreenDarken, "off"
				if on {
					cmd, name = ScreenShow, "on"
					if usb := udcState(p); screenOnNeedsKey(usb, screen) {
						fmt.Fprintf(log, "screen on requested: pressing Shift (usb %q, screen %q)\n", usb, screen)
						go func() {
							if err := tapShift(p); err != nil {
								fmt.Fprintf(log, "screen on: %v\n", err)
							}
						}()
					}
				}
				fmt.Fprintf(log, "screen %s requested\n", name)
				command, cmdUntil = CommandReport(cmd, seq), now.Add(CommandWait)
			}
		}
		if command != nil {
			if fd < 0 {
				fd, _ = syscall.Open(p.Report(), syscall.O_RDWR|syscall.O_NONBLOCK|syscall.O_CLOEXEC, 0)
			}
			if fd >= 0 {
				if _, err := syscall.Write(fd, command); err == nil {
					command = nil
				}
			}
			if command != nil && now.After(cmdUntil) {
				fmt.Fprintf(log, "screen command dropped (the Mac did not read it in %s)\n", CommandWait)
				command = nil
			}
		}

		count := ReadWakeCount(p.WakeCount())
		if count != sentCount || now.Sub(lastSent) >= Interval {
			seq = (seq + 1) % 256
			var err error
			if fd < 0 {
				fd, err = syscall.Open(p.Report(), syscall.O_RDWR|syscall.O_NONBLOCK|syscall.O_CLOEXEC, 0)
			}
			if err == nil {
				_, err = syscall.Write(fd, Report(state, seq, count))
			}
			switch {
			case err == nil:
				lastSent, sentCount = now, count
			case errors.Is(err, syscall.EAGAIN):
				// Mac が読んでいない (スリープ中)。捨てる
			default:
				// 抜かれたなど。次の回に開き直す
				if fd >= 0 {
					syscall.Close(fd)
				}
				fd = -1
			}
		}
		select {
		case <-ctx.Done():
			return nil
		case <-tick.C:
		}
	}
}

// uptime は起動からの時間。/proc/uptime が読めなければ (Mac での確認など) この処理を始めてからの時間。
func uptime(p Paths, start time.Time) time.Duration {
	if b, err := os.ReadFile(p.Uptime()); err == nil {
		if f := strings.Fields(string(b)); len(f) > 0 {
			if s, err := strconv.ParseFloat(f[0], 64); err == nil {
				return time.Duration(s * float64(time.Second))
			}
		}
	}
	return time.Since(start)
}
