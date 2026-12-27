package main

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"testing"
	"time"

	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"
)

func TestDescribe(t *testing.T) {
	now := time.Now()
	st := &ipnstate.Status{BackendState: "NeedsLogin", AuthURL: "https://login.tailscale.com/a/x"}
	if got := describe(st, false, now); got.State != "login" || got.Login != st.AuthURL {
		t.Fatal(got)
	}
	st = &ipnstate.Status{
		BackendState:   "Running",
		CurrentTailnet: &ipnstate.TailnetStatus{Name: "example.com"},
		Self:           &ipnstate.PeerStatus{UserID: 1},
		User:           map[tailcfg.UserID]tailcfg.UserProfile{1: {LoginName: "me@example.com"}},
		Peer: map[key.NodePublic]*ipnstate.PeerStatus{
			key.NewNode().Public(): {ID: "a", HostName: "pulse-iphone", UserID: 1},
			key.NewNode().Public(): {ID: "b", HostName: "pulse-iphone", UserID: 1},
			key.NewNode().Public(): {ID: "c", HostName: "pulse-iphone", UserID: 1},
			key.NewNode().Public(): {ID: "other", HostName: "pulse-iphone", UserID: 2},
			key.NewNode().Public(): {ID: "laptop", HostName: "laptop", UserID: 1},
		},
	}
	if got := describe(st, false, now); got.State != "connecting" {
		t.Fatal("reported ready before the port was open", got)
	}
	seen = map[tailcfg.StableNodeID]time.Time{"a": now.Add(-2 * time.Second), "b": now.Add(-time.Minute)}
	defer func() { seen = map[tailcfg.StableNodeID]time.Time{} }()
	want := Status{State: "ready", Account: "me@example.com", Tailnet: "example.com",
		Phones: []Phone{{ID: "a", Active: true}, {ID: "b", Seen: now.Add(-time.Minute).Unix()}, {ID: "c"}}}
	if got := describe(st, true, now); !reflect.DeepEqual(got, want) {
		t.Fatalf("%+v", got)
	}
	st.BackendState = "NeedsMachineAuth"
	if got := describe(st, false, now); got.State != "approval" || got.Account != "me@example.com" {
		t.Fatal(got)
	}
}

func TestLabelsStayWithTheirProject(t *testing.T) {
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	dir := func(name string) string {
		path := filepath.Join(base, name)
		if err := os.MkdirAll(path, 0700); err != nil {
			t.Fatal(err)
		}
		return path
	}
	one, two, solo := dir("one/app"), dir("two/app"), dir("solo")
	want := map[string]string{"one/app": one, "two/app": two, "solo": solo}
	for _, paths := range [][]string{{one, two, solo}, {solo, two, one, one, filepath.Join(base, "gone")}} {
		if got := labelRoots(paths); !reflect.DeepEqual(got, want) {
			t.Fatal(got)
		}
	}
}

func TestProjectsArriveWhileARequestWaits(t *testing.T) {
	isolate(t)
	d, lines := newDesk(t)
	r, w := io.Pipe()
	go readDesktop(r, runCommand(nil), d.take)
	feed := make(chan Response, 1)
	go func() { feed <- dispatch(Request{Action: "feed"}, d.ask) }()
	asked := next(t, lines, "request")
	folder := filepath.Join(t.TempDir(), "added")
	if err := os.Mkdir(folder, 0700); err != nil {
		t.Fatal(err)
	}
	// The command comes first on the same pipe, so the answer proves that it did not block.
	go fmt.Fprintf(w, "pulse-command {\"Name\":\"projects\",\"Projects\":[%q]}\n{\"ReqID\":%q}\n", folder, asked.ReqID)
	if got := next(t, feed, "answer behind a command").Projects; !reflect.DeepEqual(got, []string{"added"}) {
		t.Fatal(got)
	}
}

func TestCommandsDoNotStealAnswers(t *testing.T) {
	r, w := io.Pipe()
	commands, answers := make(chan Command, 1), make(chan string, 1)
	go readDesktop(r, func(c Command) { commands <- c }, func(line []byte) { answers <- string(line) })
	go w.Write([]byte("pulse-command {\"Name\":\"projects\",\"Projects\":[\"/a\"]}\n{\"Error\":\"x\"}\n"))
	if c := next(t, commands, "command"); c.Name != "projects" || len(c.Projects) != 1 {
		t.Fatal(c)
	}
	if line := next(t, answers, "answer"); line != "{\"Error\":\"x\"}\n" {
		t.Fatal(line)
	}
}
