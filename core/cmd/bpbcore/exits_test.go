package main

import (
	"fmt"
	"os"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// The exit-process tests run the test binary itself as the "exit binary" (a helper process),
// so the lifecycle rules hold on every platform: the helper reports "ready" (or stays quiet)
// and hangs until it is killed.
func TestHelperProcess(t *testing.T) {
	mode := os.Getenv("BPB_TEST_EXIT_HELPER")
	if mode == "" {
		return // a normal test run
	}
	if mode == "ready" {
		fmt.Println("ready")
	}
	time.Sleep(time.Minute)
}

// helperCommand is the child's command line: the test binary re-running only TestHelperProcess
// in the given mode (the mode reaches the child through the inherited environment).
func helperCommand(t *testing.T, mode string) []string {
	t.Helper()
	t.Setenv("BPB_TEST_EXIT_HELPER", mode)
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	return []string{exe, "-test.run=^TestHelperProcess$", "-test.v=false"}
}

// waitGone waits until the exit's process is reaped; false on timeout.
func waitGone(p *exitProcess, timeout time.Duration) bool {
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		p.mu.Lock()
		gone := p.cmd == nil
		p.mu.Unlock()
		if gone {
			return true
		}
		time.Sleep(20 * time.Millisecond)
	}
	return false
}

func TestExitBindMessage(t *testing.T) {
	cases := []struct {
		in, want string
	}{
		{"listen 127.0.0.1:10829: bind: Only one usage of each socket address (protocol/network address/port) is normally permitted.", "The exit could not start"},
		{"failed to listen SOCKS: address already in use", "The exit could not start"},
		{"psiphon core error: handshake timeout", "psiphon core error: handshake timeout"},
		{"", ""},
	}
	for _, c := range cases {
		if got := exitBindMessage(c.in); got != c.want && !strings.HasPrefix(got, c.want) {
			t.Errorf("exitBindMessage(%q) = %q, want %q", c.in, got, c.want)
		}
	}
}

// A running exit is registered at spawn time (not when it becomes ready), reports no error
// while it runs, and stop() really kills it.
func TestExitProcessRegisterAndStop(t *testing.T) {
	dir := t.TempDir()
	var spawned *exitProcess
	parse := func(line string) exitLine {
		if strings.TrimSpace(line) == "ready" {
			return exitLine{kind: lineReady}
		}
		return exitLine{}
	}
	p := runExitProcess(dir, "test", helperCommand(t, "ready"), dir, parse, false,
		func(got *exitProcess) { spawned = got }, nil, func(string) {})
	if p == nil || p.cmd == nil || p.cmd.Process == nil {
		t.Fatal("the exit did not start")
	}
	if spawned != p {
		t.Fatal("onSpawn was not called with the process the moment it existed")
	}
	if err := p.error(); err != "" {
		t.Fatalf("a running exit reports an error: %q", err)
	}
	p.stop()
	if !waitGone(p, 5*time.Second) {
		t.Fatal("the exit process survived stop()")
	}
	if err := p.error(); err == "" {
		t.Fatal("a stopped exit must report stopped")
	}
}

// The actual leak behind the bind error: the starter blocks until the exit is ready, so a
// stop that arrives during the launch must kill the process through the spawn-time
// registration — and must not fire onExit (the session is already going away).
func TestExitProcessStopBeforeReady(t *testing.T) {
	dir := t.TempDir()
	var spawned *exitProcess
	var exited atomic.Bool
	parse := func(line string) exitLine { return exitLine{} } // never ready
	onExit := func(string) { exited.Store(true) }
	done := make(chan *exitProcess, 1)
	go func() {
		done <- runExitProcess(dir, "test", helperCommand(t, "silent"), dir, parse, false,
			func(p *exitProcess) { spawned = p }, nil, onExit)
	}()
	deadline := time.Now().Add(5 * time.Second)
	for spawned == nil && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if spawned == nil {
		t.Fatal("onSpawn never ran")
	}
	spawned.stop()
	if p := <-done; !waitGone(p, 5*time.Second) {
		t.Fatal("the exit process survived a stop during the launch")
	}
	if exited.Load() {
		t.Fatal("onExit fired for a stopped exit")
	}
}
