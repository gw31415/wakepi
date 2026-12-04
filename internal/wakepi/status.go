package wakepi

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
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

// Status は疎通の判定を Interval ごとに裏で走らせ、結果を /dev/hidg1 (ベンダー定義 HID) で Mac に送り続ける。
// 起こした回数 (Wake が書く) が増えたら Interval を待たずにすぐ送る。ctx が終わるまで返らない。
//
// Mac がスリープ中は読まれないので、書き込みは非ブロッキングにして、書けなければ捨てる
// (この口は wakeup_on_write=0 なので Mac を起こさない)。
func Status(ctx context.Context, p Paths, check Checker, log io.Writer) error {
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
		count := ReadWakeCount(p.WakeCount())
		if count != sentCount || now.Sub(lastSent) >= Interval {
			seq = (seq + 1) % 256
			var err error
			if fd < 0 {
				fd, err = syscall.Open(p.Report(), syscall.O_WRONLY|syscall.O_NONBLOCK|syscall.O_CLOEXEC, 0)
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
