// speedtest-metrics runs an internet speedtest (Ookla servers, via the
// MIT-licensed speedtest-go library, no proprietary CLI) at a fixed
// interval and writes the result to VictoriaMetrics' Prometheus import API.
// It replaces netronome's speedtests: netronome found its agents only over
// Tailscale and could be configured only in its web UI, and its host
// metrics duplicate Alloy's (docs/ZERO_TRUST_PLAN.md, Phase 4).
//
// It also runs iperf3 (the binary) against other hosts' iperf3 servers
// through the compose project's Ziti proxy, both directions, every
// SPEEDTEST_IPERF_INTERVAL, and against iperf3 servers on the home LAN
// every SPEEDTEST_IPERF_LAN_INTERVAL: the LAN round measures the FRITZ
// Wi-Fi mesh between the two sides of the house (docs/HOME_NETWORK.md)
// without Ziti in the way. Speedtest and iperf3 runs never overlap.
//
// Runs on nuc next to VictoriaMetrics (services/speedtest-metrics), so the
// push stays on the host. Environment:
//
//	SPEEDTEST_VM_URL     VictoriaMetrics base URL (default http://127.0.0.1:19090)
//	SPEEDTEST_INTERVAL   time between tests (default 1h); off: no speedtest
//	                     (an iperf3-only instance on another host)
//	SPEEDTEST_OFFSET     where in each interval the test runs (default 0)
//	SPEEDTEST_SERVER_ID  Ookla server id; empty picks the lowest-latency server
//	SPEEDTEST_HOST       value of the host label (default nuc)
//	SPEEDTEST_IPERF_TARGETS   name=host:port,... iperf3 servers; empty: none
//	SPEEDTEST_IPERF_INTERVAL  time between iperf3 rounds (default 2h)
//	SPEEDTEST_IPERF_QUIET     HH:MM-HH:MM local time with no Ziti round; empty: none
//	SPEEDTEST_IPERF_OFFSET    where in each interval both iperf3 rounds run (default 0)
//	SPEEDTEST_IPERF_LAN_TARGETS   name=host:port,... iperf3 servers on the LAN; empty: none
//	SPEEDTEST_IPERF_LAN_INTERVAL  time between LAN rounds (default 2h, at least 15m)
//	SPEEDTEST_IPERF_LAN_QUIET     HH:MM-HH:MM local time with no LAN round
//	                              (the night backups); empty: none
//
// Every job runs in fixed slots: multiples of its interval plus its offset
// (rounds at :05 and :35 for 30m and 5m). One instance runs per host
// (services/speedtest-metrics*), and an iperf3 server takes one test at a
// time, so the hosts get different offsets instead of colliding.
//
// --once runs one speedtest and one iperf3 round, prints the metrics and
// pushes them, then exits.
package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"os/signal"
	"strconv"
	"syscall"
	"time"
	// The alpine image has no zoneinfo: without the embedded copy TZ is
	// ignored, time.Local is UTC and every slot and quiet window runs an
	// hour off (seen 2026-12-28).
	_ "time/tzdata"

	"github.com/showwin/speedtest-go/speedtest"
)

// One test (server list, ping, download, upload) must finish within this.
const testTimeout = 3 * time.Minute

func main() {
	once := len(os.Args) > 1 && os.Args[1] == "--once"

	vmURL := envOr("SPEEDTEST_VM_URL", "http://127.0.0.1:19090")
	host := envOr("SPEEDTEST_HOST", "nuc")
	speedtestOn := envOr("SPEEDTEST_INTERVAL", "1h") != "off"
	interval := time.Hour
	if speedtestOn {
		var err error
		interval, err = time.ParseDuration(envOr("SPEEDTEST_INTERVAL", "1h"))
		if err != nil || interval < 10*time.Minute {
			fatal(fmt.Errorf("SPEEDTEST_INTERVAL must be off or a duration of at least 10m: %q", os.Getenv("SPEEDTEST_INTERVAL")))
		}
	}
	var serverIDs []int
	if v := os.Getenv("SPEEDTEST_SERVER_ID"); v != "" {
		id, err := strconv.Atoi(v)
		if err != nil {
			fatal(fmt.Errorf("SPEEDTEST_SERVER_ID: %w", err))
		}
		serverIDs = []int{id}
	}

	targets, err := parseIperfTargets(os.Getenv("SPEEDTEST_IPERF_TARGETS"), "ziti")
	if err != nil {
		fatal(err)
	}
	lanTargets, err := parseIperfTargets(os.Getenv("SPEEDTEST_IPERF_LAN_TARGETS"), "lan")
	if err != nil {
		fatal(err)
	}
	lanInterval, err := time.ParseDuration(envOr("SPEEDTEST_IPERF_LAN_INTERVAL", "2h"))
	if err != nil || lanInterval < 15*time.Minute {
		fatal(fmt.Errorf("SPEEDTEST_IPERF_LAN_INTERVAL must be a duration of at least 15m: %q", os.Getenv("SPEEDTEST_IPERF_LAN_INTERVAL")))
	}
	lanQuiet, err := parseQuietWindow(os.Getenv("SPEEDTEST_IPERF_LAN_QUIET"))
	if err != nil {
		fatal(err)
	}
	iperfInterval, err := time.ParseDuration(envOr("SPEEDTEST_IPERF_INTERVAL", "2h"))
	if err != nil || iperfInterval < 30*time.Minute {
		fatal(fmt.Errorf("SPEEDTEST_IPERF_INTERVAL must be a duration of at least 30m: %q", os.Getenv("SPEEDTEST_IPERF_INTERVAL")))
	}
	zitiQuiet, err := parseQuietWindow(os.Getenv("SPEEDTEST_IPERF_QUIET"))
	if err != nil {
		fatal(err)
	}
	speedtestSlot, err := newSlot(interval, os.Getenv("SPEEDTEST_OFFSET"))
	if err != nil {
		fatal(fmt.Errorf("SPEEDTEST_OFFSET: %w", err))
	}
	zitiSlot, err := newSlot(iperfInterval, os.Getenv("SPEEDTEST_IPERF_OFFSET"))
	if err != nil {
		fatal(fmt.Errorf("SPEEDTEST_IPERF_OFFSET: %w", err))
	}
	lanSlot, err := newSlot(lanInterval, os.Getenv("SPEEDTEST_IPERF_OFFSET"))
	if err != nil {
		fatal(fmt.Errorf("SPEEDTEST_IPERF_OFFSET: %w", err))
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	run := func() {
		r := measure(ctx, serverIDs)
		body := render(host, r, time.Now())
		if once {
			fmt.Print(body)
		}
		if err := push(ctx, vmURL, body); err != nil {
			slog.Error("push to VictoriaMetrics failed", "err", err)
			return
		}
		if r.Err != nil {
			slog.Warn("speedtest failed", "err", r.Err, "duration", r.Duration.Round(time.Second))
			return
		}
		slog.Info("speedtest done", "server", r.ServerName, "server_id", r.ServerID,
			"down_mbps", fmt.Sprintf("%.1f", r.DownloadBps/1e6), "up_mbps", fmt.Sprintf("%.1f", r.UploadBps/1e6),
			"latency", r.Latency, "duration", r.Duration.Round(time.Second))
	}

	runIperf := func(targets []IperfTarget, path string) {
		if len(targets) == 0 {
			return
		}
		rs := iperfAll(ctx, host, targets)
		body := renderIperf(rs, host, path, time.Now())
		if once {
			fmt.Print(body)
		}
		if err := push(ctx, vmURL, body); err != nil {
			slog.Error("push to VictoriaMetrics failed", "err", err)
			return
		}
		for _, r := range rs {
			if r.Err != nil {
				slog.Warn("iperf3 failed", "src", r.Src, "dst", r.Dst, "path", r.Path, "err", r.Err)
				continue
			}
			slog.Info("iperf3 done", "src", r.Src, "dst", r.Dst, "path", r.Path,
				"mbps", fmt.Sprintf("%.1f", r.Bps/1e6), "retransmits", r.Retransmits)
		}
	}

	runZiti := func() {
		if zitiQuiet.active(time.Now()) {
			return
		}
		runIperf(targets, "ziti")
	}
	runLAN := func() {
		if lanQuiet.active(time.Now()) {
			return
		}
		runIperf(lanTargets, "lan")
	}

	var jobs []job
	if speedtestOn {
		jobs = append(jobs, job{speedtestSlot, run})
	}
	if len(targets) > 0 {
		jobs = append(jobs, job{zitiSlot, runZiti})
	}
	if len(lanTargets) > 0 {
		jobs = append(jobs, job{lanSlot, runLAN})
	}
	if once {
		for _, j := range jobs {
			j.run()
		}
		return
	}
	// One goroutine for all jobs, so a speedtest and an iperf3 round never
	// share the uplink; a job whose slot passed while another ran starts
	// right after it.
	runJobs(ctx, jobs)
}

// slot is a fixed schedule: every interval, offset into it.
type slot struct{ every, offset time.Duration }

func newSlot(every time.Duration, offset string) (slot, error) {
	s := slot{every: every}
	if offset != "" {
		d, err := time.ParseDuration(offset)
		if err != nil {
			return slot{}, err
		}
		if d < 0 || d >= every {
			return slot{}, fmt.Errorf("%s is not within the interval %s", d, every)
		}
		s.offset = d
	}
	return s, nil
}

// next is the first slot strictly after t.
func (s slot) next(t time.Time) time.Time {
	n := t.Truncate(s.every).Add(s.offset)
	for !n.After(t) {
		n = n.Add(s.every)
	}
	return n
}

type job struct {
	slot slot
	run  func()
}

func runJobs(ctx context.Context, jobs []job) {
	if len(jobs) == 0 {
		<-ctx.Done()
		return
	}
	due := make([]time.Time, len(jobs))
	for i, j := range jobs {
		due[i] = j.slot.next(time.Now())
	}
	for {
		i := 0
		for k := range due {
			if due[k].Before(due[i]) {
				i = k
			}
		}
		if !sleepCtx(ctx, time.Until(due[i])) {
			return
		}
		jobs[i].run()
		due[i] = jobs[i].slot.next(time.Now())
	}
}

// measure runs one full test. A failure is returned in Result.Err, so it
// is still reported (speedtest_up 0) instead of leaving a silent gap.
func measure(parent context.Context, serverIDs []int) Result {
	start := time.Now()
	ctx, cancel := context.WithTimeout(parent, testTimeout)
	defer cancel()

	r := Result{}
	err := func() error {
		client := speedtest.New()
		servers, err := client.FetchServerListContext(ctx)
		if err != nil {
			return fmt.Errorf("fetch servers: %w", err)
		}
		targets, err := servers.FindServer(serverIDs)
		if err != nil {
			return fmt.Errorf("find server: %w", err)
		}
		if len(targets) == 0 {
			return errors.New("no server")
		}
		s := targets[0]
		r.ServerID, r.ServerName, r.Sponsor, r.Country = s.ID, s.Name, s.Sponsor, s.Country
		if err := s.PingTestContext(ctx, nil); err != nil {
			return fmt.Errorf("ping: %w", err)
		}
		if err := s.DownloadTestContext(ctx); err != nil {
			return fmt.Errorf("download: %w", err)
		}
		if err := s.UploadTestContext(ctx); err != nil {
			return fmt.Errorf("upload: %w", err)
		}
		// ByteRate is bytes per second
		r.DownloadBps = float64(s.DLSpeed) * 8
		r.UploadBps = float64(s.ULSpeed) * 8
		r.Latency = s.Latency
		r.Jitter = s.Jitter
		s.Context.Reset()
		return nil
	}()
	r.Err = err
	r.Duration = time.Since(start)
	return r
}

func envOr(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}

func fatal(err error) {
	slog.Error(err.Error())
	os.Exit(1)
}
