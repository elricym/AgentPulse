package main

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"

	"agentpulse/mobile/lab"
	"tailscale.com/tsnet"
	"tailscale.com/tstest/integration"
	"tailscale.com/tstest/integration/testcontrol"
	"tailscale.com/types/logger"
)

func state(t *testing.T, dir, url string) string {
	r, err := request(dir, url, "", "")
	if err != nil {
		t.Fatal(err)
	}
	return r.State
}

func waitRunning(t *testing.T, dir, url string, limit time.Duration) time.Duration {
	start := time.Now()
	last := ""
	for time.Since(start) < limit {
		if last = state(t, dir, url); last == "Running" {
			return time.Since(start)
		}
		time.Sleep(100 * time.Millisecond)
	}
	t.Fatalf("still %q after %v", last, limit)
	return 0
}

func self(t *testing.T) string {
	lc, err := node.LocalClient()
	if err != nil {
		t.Fatal(err)
	}
	st, err := lc.Status(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	return string(st.Self.ID)
}

// startLab runs a control server behind a gate, where every device belongs to one account.
func startLab(t *testing.T) *lab.Gate {
	c := &testcontrol.Server{AllNodesSameUser: true, DERPMap: integration.RunDERPAndSTUN(t, logger.Discard, "127.0.0.1"), Logf: logger.Discard}
	c.HTTPTestServer = httptest.NewServer(c)
	t.Cleanup(c.HTTPTestServer.Close)
	g, err := lab.NewGate(c.HTTPTestServer.Listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(g.Close)
	t.Cleanup(reset)
	return g
}

func TestReset(t *testing.T) {
	g := startLab(t)
	url, dir := g.URL(), t.TempDir()

	reset() // Nothing to drop yet.
	waitRunning(t, dir, url, 20*time.Second)
	id := self(t)

	// A new start whose first connection never gets an answer.
	reset()
	g.Shut.Store(true)
	state(t, dir, url)
	time.Sleep(2 * time.Second)
	g.Shut.Store(false)
	for range 10 {
		if s := state(t, dir, url); s == "Running" {
			t.Fatal("recovered by itself, so this does not test the reset")
		}
		time.Sleep(500 * time.Millisecond)
	}

	reset()
	t.Log("connected after", waitRunning(t, dir, url, 10*time.Second))
	if got := self(t); got != id {
		t.Fatalf("signed in as a new device %s, want %s", got, id)
	}
}

type outcome struct {
	Result
	err error
	at  time.Time
}

func start(call func() (Result, error)) <-chan outcome {
	out := make(chan outcome, 1)
	go func() {
		r, err := call()
		out <- outcome{r, err, time.Now()}
	}()
	return out
}

func within[T any](t *testing.T, from <-chan T, limit time.Duration, what string) T {
	t.Helper()
	select {
	case v := <-from:
		return v
	case <-time.After(limit):
		t.Fatal("no ", what, " after ", limit)
		panic("unreachable")
	}
}

func TestResetCutsRefreshesAndWaitsForMessages(t *testing.T) {
	g := startLab(t)
	url, dir := g.URL(), t.TempDir()

	// The Mac answers a plain refresh at once. Everything else waits for release.
	arrived, release := make(chan string, 10), make(chan bool)
	host := &tsnet.Server{Hostname: "pulse-host-lab", Dir: t.TempDir(), ControlURL: url, Logf: logger.Discard, UserLogf: logger.Discard}
	t.Cleanup(func() { host.Close() })
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	if _, err := host.Up(ctx); err != nil {
		t.Fatal(err)
	}
	l, err := host.Listen("tcp", ":48761")
	if err != nil {
		t.Fatal(err)
	}
	go http.Serve(l, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		if string(body) != `{"Action":"feed"}` {
			arrived <- r.URL.Path + " " + string(body)
			select {
			case <-release:
			case <-r.Context().Done():
				return
			}
		}
		w.Write([]byte(`{"Error":""}`))
	}))

	find := func() string {
		waitRunning(t, dir, url, 20*time.Second)
		for range 200 {
			if r, err := request(dir, url, "", ""); err == nil && len(r.Peers) == 1 {
				return r.Peers[0].ID
			}
			time.Sleep(100 * time.Millisecond)
		}
		t.Fatal("no Mac")
		return ""
	}
	id := find()
	if _, err := request(dir, url, id, `{"Action":"feed"}`); err != nil {
		t.Fatal(err)
	}

	clip := filepath.Join(t.TempDir(), "clip")
	if err := os.WriteFile(clip, []byte("sound"), 0600); err != nil {
		t.Fatal(err)
	}
	words := start(func() (Result, error) { return voice(dir, url, id, clip) })
	within(t, arrived, 10*time.Second, "recording")
	slow := start(func() (Result, error) { return request(dir, url, id, `{"Action":"feed","Slow":""}`) })
	within(t, arrived, 5*time.Second, "refresh behind a recording")
	for range 3 {
		if r := within(t, start(func() (Result, error) { return request(dir, url, id, `{"Action":"feed"}`) }), 5*time.Second, "refresh"); r.err != nil || r.Data == nil {
			t.Fatal(r)
		}
	}
	began := time.Now()
	reset()
	for _, cut := range []<-chan outcome{words, slow} {
		// The recording alone would have taken 50 seconds.
		if r := within(t, cut, time.Second, "end of a request that was cut off"); r.err == nil || r.at.Sub(began) > 2*time.Second {
			t.Fatal(r, r.at.Sub(began))
		}
	}

	id = find()
	sent := start(func() (Result, error) { return request(dir, url, id, `{"Action":"reply"}`) })
	within(t, arrived, 10*time.Second, "message")
	done := make(chan time.Time, 1)
	go func() { reset(); done <- time.Now() }()
	select {
	case r := <-sent:
		t.Fatal("the message was cut off: ", r)
	case <-done:
		t.Fatal("did not wait for the message")
	case <-time.After(1500 * time.Millisecond):
	}
	// A refresh that comes meanwhile waits for the new node and does not end up on the old one.
	late := start(func() (Result, error) { return request(dir, url, "", "") })
	release <- true
	r := within(t, sent, 5*time.Second, "answer to the message")
	if r.err != nil || r.Data == nil {
		t.Fatal(r)
	}
	if at := within(t, done, 10*time.Second, "reset"); at.Before(r.at) {
		t.Fatal("dropped the connection before the answer")
	}
	if r := within(t, late, 5*time.Second, "refresh after a reset"); r.err != nil {
		t.Fatal(r)
	}
	find()
}
