package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

const soon = 3 * time.Second

// isolate gives a test its own job store and one shared project.
func isolate(t *testing.T) {
	t.Helper()
	oldDir, oldRoots, oldDB, oldDesktop := *dir, roots, db, *desktop
	t.Cleanup(func() { *dir, roots, db, *desktop = oldDir, oldRoots, oldDB, oldDesktop })
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	*dir, roots, db, *desktop = t.TempDir(), map[string]string{"allowed": root}, journal{}, true
}

// newDesk returns the receiver's end of the pipe and the requests the desktop reads from it.
func newDesk(t *testing.T) (*desk, <-chan Request) {
	r, w := io.Pipe()
	t.Cleanup(func() { w.Close() })
	lines := make(chan Request, 100)
	go func() {
		for s := bufio.NewScanner(r); s.Scan(); {
			var req Request
			if err := json.Unmarshal(s.Bytes(), &req); err != nil {
				t.Errorf("broken line %q", s.Text())
			}
			lines <- req
		}
	}()
	return &desk{out: w}, lines
}

func next[T any](t *testing.T, from <-chan T, what string) T {
	t.Helper()
	select {
	case v := <-from:
		return v
	case <-time.After(soon):
		t.Fatal("no ", what)
		panic("unreachable")
	}
}

func reply(d *desk, id, selected string) {
	d.take([]byte(fmt.Sprintf(`{"ReqID":%q,"Selected":%q}`, id, selected)))
}

func TestAnswersFindTheirRequest(t *testing.T) {
	d, lines := newDesk(t)
	const count = 20
	results := make(chan string, count)
	for i := range count {
		go func() {
			name := fmt.Sprint("request-", i)
			if got := d.ask(Request{ID: name, ReqID: "1"}).Selected; got != name {
				name = "wrong answer " + got + " for " + name
			}
			results <- name
		}()
	}
	var asked []Request
	ids := map[string]bool{}
	for range count {
		r := next(t, lines, "request")
		asked = append(asked, r)
		ids[r.ReqID] = true
	}
	if len(ids) != count {
		t.Fatal("requests share an ID: ", ids)
	}
	reply(d, "unknown", "nobody") // Must not end up anywhere.
	for i := range asked {
		r := asked[count-1-i]
		reply(d, r.ReqID, r.ID)
	}
	for range count {
		if got := next(t, results, "answer"); strings.HasPrefix(got, "wrong") {
			t.Fatal(got)
		}
	}
}

func TestDesktopWithoutIDsAnswersInOrder(t *testing.T) {
	d, lines := newDesk(t)
	results := make(chan string, 3)
	var asked []Request
	for _, name := range []string{"a", "b", "c"} {
		go func() { results <- name + d.ask(Request{ID: name}).Selected }()
		asked = append(asked, next(t, lines, "request"))
	}
	for _, r := range asked {
		d.take([]byte(fmt.Sprintf(`{"Selected":%q}`, r.ID)))
		if got := next(t, results, "answer"); got != r.ID+r.ID {
			t.Fatal(got)
		}
	}
}

func TestSlowRecordingHoldsNothingUp(t *testing.T) {
	isolate(t)
	d, lines := newDesk(t)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { serve(w, r, d.ask) }))
	t.Cleanup(func() {
		// Closing waits for every request, and a failed test leaves some without an answer.
		if !t.Failed() {
			server.Close()
		}
	})
	post := func(path, body string) <-chan string {
		out := make(chan string, 1)
		go func() {
			res, err := http.Post(server.URL+path, "", strings.NewReader(body))
			if err != nil {
				out <- err.Error()
				return
			}
			defer res.Body.Close()
			data, _ := io.ReadAll(res.Body)
			out <- string(data)
		}()
		return out
	}

	voice := post("/v1/voice", "sound")
	recording := next(t, lines, "recording")
	if recording.Action != "voice" {
		t.Fatal(recording)
	}

	feed := post("/v1", `{"Action":"feed"}`)
	r := next(t, lines, "refresh behind a recording")
	d.take([]byte(`{"ReqID":"` + r.ReqID + `","Items":[{"ID":"card:1"}]}`))
	if got := next(t, feed, "refresh"); !strings.Contains(got, "card:1") || !strings.Contains(got, "allowed") || strings.Contains(got, "ReqID") {
		t.Fatal(got)
	}

	sent := post("/v1", `{"Action":"reply","ID":"card:1","Text":"go","Nonce":"n"}`)
	r = next(t, lines, "reply behind a recording")
	// The nonce is on disk before the desktop hears of the message.
	mu.Lock()
	db = journal{}
	load()
	seen := db.Seen["n"]
	mu.Unlock()
	if !seen {
		t.Fatal("sent before it was remembered")
	}
	reply(d, r.ReqID, "session:1")
	if got := next(t, sent, "reply"); !strings.Contains(got, "session:1") {
		t.Fatal(got)
	}

	select {
	case got := <-voice:
		t.Fatal("answered too early: ", got)
	default:
	}
	d.take([]byte(`{"ReqID":"` + recording.ReqID + `","Text":"words"}`))
	if got := next(t, voice, "words"); !strings.Contains(got, `"Text":"words"`) {
		t.Fatal(got)
	}
}

func TestReplayRunsOnceWhenSentTogether(t *testing.T) {
	isolate(t)
	const nonces, copies = 8, 10
	var ran [nonces]atomic.Int32
	var refused atomic.Int32
	var all sync.WaitGroup
	for n := range nonces {
		for range copies {
			all.Go(func() {
				res := dispatch(Request{Action: "reply", ID: "card:1", Text: "go", Nonce: fmt.Sprint(n)}, func(Request) Response {
					ran[n].Add(1)
					time.Sleep(20 * time.Millisecond)
					return Response{}
				})
				if res.Error != "" {
					refused.Add(1)
				}
			})
			all.Go(func() { dispatch(Request{Action: "feed"}, func(Request) Response { return Response{} }) })
		}
	}
	all.Wait()
	db = journal{} // After a restart only the file is left.
	load()
	for n := range nonces {
		if ran[n].Load() != 1 || !db.Seen[fmt.Sprint(n)] {
			t.Fatalf("nonce %d ran %d times, remembered %v", n, ran[n].Load(), db.Seen)
		}
	}
	if refused.Load() != nonces*(copies-1) {
		t.Fatal(refused.Load())
	}
}

// What the desktop says about questions to Pulse has to survive being read and written again.
func TestQuestionsToPulsePassThrough(t *testing.T) {
	isolate(t)
	d, lines := newDesk(t)
	send := func(body, answer string) string {
		done := make(chan string, 1)
		go func() {
			w := httptest.NewRecorder()
			serve(w, httptest.NewRequest("POST", "/v1", strings.NewReader(body)), d.ask)
			done <- w.Body.String()
		}()
		r := next(t, lines, "request")
		if strings.Contains(body, "askPulse") && (r.Action != "askPulse" || r.ID != "card:a:1.5" || r.Text != "why?") {
			t.Fatal(r)
		}
		d.take([]byte(fmt.Sprintf(answer, r.ReqID)))
		return next(t, done, "answer")
	}

	feed := send(`{"Action":"feed"}`, `{"ReqID":%q,"Native":true,"CanAsk":true,"Items":[
		{"ID":"card:a:1.5","Answers":[{"Question":"q1","Answer":"a1"},{"Question":"q2","Answer":""},{"Question":"q3"}]},{"ID":"card:b:1"}]}`)
	if !strings.Contains(feed, `"Answers":[{"Question":"q1","Answer":"a1"},{"Question":"q2","Answer":""},{"Question":"q3"}]`) {
		t.Fatal("questions changed on the way: ", feed)
	}
	if strings.Count(feed, `"Answers"`) != 1 || !strings.Contains(feed, `"CanAsk":true`) {
		t.Fatal(feed)
	}
	if old := send(`{"Action":"feed"}`, `{"ReqID":%q,"Native":true,"Items":[{"ID":"card:a:1"}]}`); strings.Contains(old, "Answers") || strings.Contains(old, "CanAsk") {
		t.Fatal("an older desktop gained something: ", old)
	}
	if refused := send(`{"Action":"askPulse","ID":"card:a:1.5","Text":"why?","Nonce":"n"}`, `{"ReqID":%q,"Error":"busy"}`); !strings.Contains(refused, `"Error":"busy"`) {
		t.Fatal(refused)
	}
}

// The conversation with Pulse is read without a trace, and a message to it never runs twice.
func TestTalkingToPulse(t *testing.T) {
	isolate(t)
	talk := &Pulse{Replying: true, Answering: "1", Activity: "looking", Report: &Report{"done", 2.5}, Lines: []PulseLine{{ID: "1", Text: "hi", Mine: true, Time: 1.5, Problem: "none"}, {ID: "2", Text: "ok", Drafts: []string{"card:a"}, News: &News{"Codex", "p", "t", "s", "card:b"}}}}
	var got []Request
	mac := func(r Request) Response { got = append(got, r); return Response{Pulse: talk} }
	ask := func(body string) string {
		w := httptest.NewRecorder()
		serve(w, httptest.NewRequest("POST", "/v1", strings.NewReader(body)), mac)
		return w.Body.String()
	}
	for range 2 {
		if seen := ask(`{"Action":"pulse"}`); !strings.Contains(seen, `"Lines":[{"ID":"1","Text":"hi","Mine":true,"Time":1.5,"Problem":"none"},{"ID":"2","Text":"ok","Mine":false,"Time":0,"Drafts":["card:a"],"News":{"Agent":"Codex","Project":"p","Title":"t","State":"s","Card":"card:b"}}]`) {
			t.Fatal(seen)
		}
	}
	if seen := ask(`{"Action":"pulse"}`); !strings.Contains(seen, `"Replying":true,"Answering":"1","Activity"`) || !strings.Contains(seen, `"Report":{"Text":"done","Time":2.5}`) {
		t.Fatal(seen)
	}
	talk.Answering, talk.Report = "", nil
	if seen := ask(`{"Action":"pulse"}`); strings.Contains(seen, "Answering") || strings.Contains(seen, "Report") {
		t.Fatal(seen)
	}
	got = got[:2]
	if len(got) != 2 || len(db.Seen) != 0 {
		t.Fatal(got, db.Seen)
	}
	ask(`{"Action":"pulseSend","Text":"hello","Nonce":"n"}`)
	if again := ask(`{"Action":"pulseSend","Text":"hello","Nonce":"n"}`); !strings.Contains(again, "请求已处理") || len(got) != 3 || got[2].Text != "hello" {
		t.Fatal(again, got)
	}
	if none := ask(`{"Action":"pulseSend","Text":"hello"}`); !strings.Contains(none, "请求已处理") {
		t.Fatal("a message without a number of its own was taken: ", none)
	}
	ask(`{"Action":"pulseStop","Nonce":"s"}`)
	if len(got) != 4 {
		t.Fatal(got)
	}
	*desktop = false
	if alone := ask(`{"Action":"pulse"}`); !strings.Contains(alone, `"Error":"这台设备`) || len(got) != 4 {
		t.Fatal(alone)
	}
}
