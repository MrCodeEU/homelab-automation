package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os/exec"
	"strings"
	"time"
)

// IperfTarget is one iperf3 server, reached through the Ziti proxy
// (path ziti) or directly on the home LAN (path lan).
type IperfTarget struct {
	Name string // host label of the server, e.g. mljr
	Addr string // host:port of the proxy listener or the server
	Path string // value of the path label: ziti or lan
}

// IperfResult of one direction of one test. Rate is bits per second at
// the receiver.
type IperfResult struct {
	Src, Dst    string
	Path        string
	Bps         float64
	Retransmits float64
	Err         error
}

// One iperf3 run (-t 10 plus connection setup) must finish within this.
const iperfTimeout = 45 * time.Second

// Through Ziti a run sometimes fails although the server is fine: the data
// stream stalls for seconds (seen 2026-11-09 on both targets, mostly with
// -R), and a stall during iperf3's control exchange ends the run with
// "control socket has closed unexpectedly" or leaves the next run with
// "server is busy". Runs are spaced out, and a failed run is retried once.
var (
	iperfGap   = 10 * time.Second
	iperfRetry = 15 * time.Second
)

// parseIperfTargets reads "mljr=127.0.0.1:15201,ugreen=127.0.0.1:15202";
// every target gets the given path label.
func parseIperfTargets(s, path string) ([]IperfTarget, error) {
	var ts []IperfTarget
	for _, part := range strings.Split(s, ",") {
		part = strings.TrimSpace(part)
		if part == "" {
			continue
		}
		name, addr, ok := strings.Cut(part, "=")
		if !ok || name == "" || !strings.Contains(addr, ":") {
			return nil, fmt.Errorf("iperf target %q: want name=host:port", part)
		}
		ts = append(ts, IperfTarget{Name: name, Addr: addr, Path: path})
	}
	return ts, nil
}

// iperfAll tests every target in both directions, one run at a time:
// iperf3 servers take one test at a time, and parallel runs would share
// nuc's uplink.
func iperfAll(ctx context.Context, self string, targets []IperfTarget) []IperfResult {
	var rs []IperfResult
	first := true
	for _, t := range targets {
		for _, reverse := range []bool{false, true} {
			if !first && !sleepCtx(ctx, iperfGap) {
				return rs
			}
			first = false
			r := IperfResult{Src: self, Dst: t.Name, Path: t.Path}
			if reverse {
				r.Src, r.Dst = t.Name, self
			}
			r.Bps, r.Retransmits, r.Err = iperfOnce(ctx, t.Addr, reverse)
			if r.Err != nil && sleepCtx(ctx, iperfRetry) {
				r.Bps, r.Retransmits, r.Err = iperfOnce(ctx, t.Addr, reverse)
			}
			rs = append(rs, r)
		}
	}
	return rs
}

func iperfOnce(ctx context.Context, addr string, reverse bool) (bps, retransmits float64, err error) {
	out, err := runIperf(ctx, addr, reverse)
	if err != nil {
		return 0, 0, err
	}
	return parseIperf(out)
}

// quietWindow is a daily time range in local time, "03:00-07:30"; an end
// before the start wraps past midnight. The zero value is never active.
type quietWindow struct{ from, to int } // minutes after midnight; from == to: none

func parseQuietWindow(s string) (quietWindow, error) {
	if s == "" {
		return quietWindow{}, nil
	}
	a, b, ok := strings.Cut(s, "-")
	if !ok {
		return quietWindow{}, fmt.Errorf("quiet window %q: want HH:MM-HH:MM", s)
	}
	var w quietWindow
	for i, v := range []string{a, b} {
		t, err := time.Parse("15:04", strings.TrimSpace(v))
		if err != nil {
			return quietWindow{}, fmt.Errorf("quiet window %q: %w", s, err)
		}
		m := t.Hour()*60 + t.Minute()
		if i == 0 {
			w.from = m
		} else {
			w.to = m
		}
	}
	return w, nil
}

func (w quietWindow) active(t time.Time) bool {
	m := t.Hour()*60 + t.Minute()
	switch {
	case w.from == w.to:
		return false
	case w.from < w.to:
		return m >= w.from && m < w.to
	default:
		return m >= w.from || m < w.to
	}
}

// sleepCtx waits d; false if ctx ended first.
func sleepCtx(ctx context.Context, d time.Duration) bool {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-t.C:
		return true
	}
}

func runIperf(parent context.Context, addr string, reverse bool) ([]byte, error) {
	ctx, cancel := context.WithTimeout(parent, iperfTimeout)
	defer cancel()
	host, port, _ := strings.Cut(addr, ":")
	args := []string{"-c", host, "-p", port, "-t", "10", "-J"}
	if reverse {
		args = append(args, "-R")
	}
	// iperf3 exits non-zero on failure but still prints JSON with "error";
	// parseIperf reports that message, which says more than the exit code.
	out, err := exec.CommandContext(ctx, "iperf3", args...).Output()
	if len(out) == 0 && err != nil {
		return nil, fmt.Errorf("iperf3: %w", err)
	}
	return out, nil
}

// parseIperf returns the receiver's rate and the sender's retransmits from
// iperf3 -J output.
func parseIperf(out []byte) (bps, retransmits float64, err error) {
	var v struct {
		Error string `json:"error"`
		End   struct {
			SumSent struct {
				Retransmits float64 `json:"retransmits"`
			} `json:"sum_sent"`
			SumReceived struct {
				BitsPerSecond float64 `json:"bits_per_second"`
			} `json:"sum_received"`
		} `json:"end"`
	}
	if err := json.Unmarshal(out, &v); err != nil {
		return 0, 0, fmt.Errorf("iperf3 output: %w", err)
	}
	if v.Error != "" {
		return 0, 0, errors.New(v.Error)
	}
	if v.End.SumReceived.BitsPerSecond <= 0 {
		return 0, 0, errors.New("iperf3 reported no throughput")
	}
	return v.End.SumReceived.BitsPerSecond, v.End.SumSent.Retransmits, nil
}

// renderIperf formats rs like render: iperf_up per direction always, the
// rate and retransmits only for a successful run. The last-run timestamp
// carries the host that ran the round and its path, since one instance
// runs per host and the ziti and lan rounds have their own intervals.
func renderIperf(rs []IperfResult, host, path string, now time.Time) string {
	ts := now.UnixMilli()
	var b strings.Builder
	for _, r := range rs {
		labels := fmt.Sprintf(`src="%s",dst="%s",path="%s"`, escape(r.Src), escape(r.Dst), escape(r.Path))
		up := 1.0
		if r.Err != nil {
			up = 0
		}
		fmt.Fprintf(&b, "iperf_up{%s} %g %d\n", labels, up, ts)
		if r.Err != nil {
			continue
		}
		fmt.Fprintf(&b, "iperf_bits_per_second{%s} %g %d\n", labels, r.Bps, ts)
		fmt.Fprintf(&b, "iperf_retransmits{%s} %g %d\n", labels, r.Retransmits, ts)
	}
	fmt.Fprintf(&b, "iperf_last_run_timestamp_seconds{host=\"%s\",path=\"%s\"} %g %d\n", escape(host), escape(path), float64(now.Unix()), ts)
	return b.String()
}
