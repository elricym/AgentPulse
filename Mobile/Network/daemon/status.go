package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"os"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tailcfg"
)

// The desktop app starts the receiver and talks to it over three pipes. Phone requests go out on
// stdout and their answers come back on stdin. Status goes out on stderr, and commands share stdin.
const (
	statusPrefix  = "pulse-status "
	commandPrefix = "pulse-command "
	// The phone polls every three seconds while it is in the foreground.
	phoneActive = 12 * time.Second
)

// Phone is an iPhone signed in to the same account.
type Phone struct {
	ID     string
	Active bool
	// Seen is the last accepted request in Unix seconds, or 0. It is omitted while Active.
	Seen int64
}

type Status struct {
	State, Login, Account, Tailnet, Error string
	Phones                                []Phone
}

type Command struct {
	Name     string
	Projects []string
}

var listening atomic.Bool
var seenMu sync.Mutex
var seen = map[tailcfg.StableNodeID]time.Time{}

func markSeen(id tailcfg.StableNodeID) {
	seenMu.Lock()
	defer seenMu.Unlock()
	seen[id] = time.Now()
}

func lastSeen(id tailcfg.StableNodeID) time.Time {
	seenMu.Lock()
	defer seenMu.Unlock()
	return seen[id]
}

func describe(st *ipnstate.Status, ready bool, now time.Time) Status {
	s := Status{State: "connecting", Phones: []Phone{}}
	if st.BackendState == "NeedsLogin" {
		s.State, s.Login = "login", st.AuthURL
		return s
	}
	if st.Self == nil {
		return s
	}
	s.Account = st.User[st.Self.UserID].LoginName
	if st.CurrentTailnet != nil {
		s.Tailnet = st.CurrentTailnet.Name
	}
	if st.BackendState == "NeedsMachineAuth" {
		s.State = "approval"
	}
	if st.BackendState != "Running" || !ready {
		return s
	}
	s.State = "ready"
	for _, p := range st.Peer {
		tags := 0
		if p.Tags != nil {
			tags = p.Tags.Len()
		}
		// The iOS client registers with this hostname.
		if !strings.HasPrefix(p.HostName, "pulse-iphone") || !sameOwner(int64(st.Self.UserID), int64(p.UserID), tags) {
			continue
		}
		phone := Phone{ID: string(p.ID)}
		if at := lastSeen(p.ID); !at.IsZero() {
			if phone.Active = now.Sub(at) < phoneActive; !phone.Active {
				phone.Seen = at.Unix()
			}
		}
		s.Phones = append(s.Phones, phone)
	}
	sort.Slice(s.Phones, func(i, j int) bool { return s.Phones[i].ID < s.Phones[j].ID })
	return s
}

func report(s Status) string {
	data, _ := json.Marshal(s)
	fmt.Fprintln(os.Stderr, statusPrefix+string(data))
	return string(data)
}

func watch(lc *local.Client) {
	last := ""
	missing := 0
	for ; ; time.Sleep(time.Second) {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		st, err := lc.Status(ctx)
		if err == nil {
			if listening.Load() && st.BackendState == "NeedsLogin" {
				// Signed out while serving. The next login may be another account, and the owner check
				// was made for this one. The desktop starts a fresh receiver.
				os.Exit(0)
			}
			now := describe(st, listening.Load(), time.Now())
			if now.State == "login" && now.Login == "" {
				// The link expired or the account was signed out elsewhere. Ask for a new one.
				if missing++; missing%8 == 0 {
					_ = lc.StartLoginInteractive(ctx)
				}
			} else {
				missing = 0
			}
			if data, _ := json.Marshal(now); string(data) != last {
				last = report(now)
			}
		}
		cancel()
	}
}

// readDesktop splits stdin into commands and answers to phone requests.
func readDesktop(in io.Reader, run func(Command), answer func([]byte)) {
	r := bufio.NewReader(in)
	for {
		line, err := r.ReadBytes('\n')
		if err != nil {
			log.Fatal("desktop closed the pipe: ", err)
		}
		if rest, ok := strings.CutPrefix(string(line), commandPrefix); ok {
			var c Command
			if json.Unmarshal([]byte(rest), &c) == nil {
				run(c)
			}
			continue
		}
		answer(line)
	}
}

func runCommand(lc *local.Client) func(Command) {
	return func(c Command) {
		switch c.Name {
		case "projects":
			// Safe to lock on the way to an answer, because no request holds mu while it waits for one.
			next := labelRoots(c.Projects)
			mu.Lock()
			roots = next
			mu.Unlock()
		case "logout":
			// Do not hold up stdin: a phone request may be waiting for its answer.
			go func() {
				ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
				defer cancel()
				if err := lc.Logout(ctx); err != nil {
					log.Print("logout: ", err)
					report(Status{State: "logoutFailed", Error: err.Error(), Phones: []Phone{}})
					return
				}
				// A new account needs a new owner check, so start over in a fresh process.
				os.Exit(0)
			}()
		}
	}
}
