package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"flag"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"tailscale.com/tsnet"
	"tailscale.com/types/logger"
	"time"
)

type Request struct {
	Action, ID, Text, Option, Project, Nonce string
	// A recording for the desktop to turn into text, in base64.
	Audio string `json:",omitempty"`
	// Pairs a line to the desktop with its answer. Set here, never by a phone.
	ReqID string `json:",omitempty"`
}
type Choice struct {
	Index             int
	Label, Kind, Text string
	Detail, Why       string `json:",omitempty"`
	Pick              bool   `json:",omitempty"`
}

// Fact is one labelled result. The desktop checks it against the conversation before sending.
type Fact struct {
	Label string `json:"label"`
	Value string `json:"value"`
}
type Facts struct {
	Title string `json:"title"`
	Rows  []Fact `json:"rows"`
}

// Answer is a question the user asked Pulse about a card. Answer is absent until Pulse has replied.
type Answer struct {
	Question string
	Answer   *string `json:",omitempty"`
}

// Pulse is the lasting conversation with Pulse. The regular list carries only its last line, and what a session
// reported after that.
type Pulse struct {
	Replying       bool
	Answering      string      `json:",omitempty"`
	Activity, Last string      `json:",omitempty"`
	Time           float64     `json:",omitempty"`
	Report         *Report     `json:",omitempty"`
	Lines          []PulseLine `json:",omitempty"`
}
type Report struct {
	Text string
	Time float64
}
type PulseLine struct {
	ID, Text       string
	Mine           bool
	Time           float64
	About, Problem string   `json:",omitempty"`
	Drafts         []string `json:",omitempty"`
	News           *News    `json:",omitempty"`
}

// News is what a session reported. Card is the open question it led to.
type News struct {
	Agent, Project, Title, State string
	Card                         string `json:",omitempty"`
}
type Item struct {
	ID, Session, Title, Body, Agent, Project, State string
	Time                                            float64
	Options                                         []string
	Choices                                         []Choice `json:",omitempty"`
	CanReply, CanStop, Failed                       *bool    `json:",omitempty"`
	Access                                          string   `json:",omitempty"`
	Question, Asked, Advice, Notice, Route          string   `json:",omitempty"`
	Quoted                                          *bool    `json:",omitempty"`
	Facts                                           *Facts   `json:",omitempty"`
	Answers                                         []Answer `json:",omitempty"`
}
type Response struct {
	Error    string
	Projects []string
	Items    []Item
	Native   bool
	Selected string `json:",omitempty"`
	// Project folders the Mac used most recently, newest first. Never forwarded to the phone.
	Recent []string `json:",omitempty"`
	// What was said in a recording. Empty when nothing was heard, absent in every other answer.
	Text *string `json:",omitempty"`
	// The desktop takes questions about a card. An older one says nothing.
	CanAsk bool `json:",omitempty"`
	// Absent when the desktop is too old to have this conversation.
	Pulse *Pulse `json:",omitempty"`
}

// Two minutes of speech from the phone is about half a megabyte.
const longestAudio = 2 << 20

var control = flag.String("test-control", "", "isolated test control on loopback")
var dir = flag.String("state", "", "private state directory")
var desktop = flag.Bool("desktop", false, "enable desktop pipe")
var project = flag.String("project", "", "project directory exposed for new tasks (default: current directory, or whatever the desktop sends)")
var roots = map[string]string{}

// mu guards roots and db, with the file behind it. Never hold it while waiting for the desktop: a
// recording can take 25 seconds, and other requests must get through meanwhile.
var mu sync.Mutex

// labelRoots names desktop projects for the phone. Folders that share a name all get a longer one,
// so a label never moves from one project to another when the list changes.
func labelRoots(paths []string) map[string]string {
	short := map[string]int{}
	long := map[string]int{}
	resolved := map[string]bool{}
	for _, path := range paths {
		abs, err := filepath.EvalSymlinks(path)
		if err != nil || !filepath.IsAbs(abs) || resolved[abs] {
			continue
		}
		if fi, err := os.Stat(abs); err != nil || !fi.IsDir() {
			continue
		}
		resolved[abs] = true
		short[filepath.Base(abs)]++
		long[parentLabel(abs)]++
	}
	out := map[string]string{}
	for abs := range resolved {
		name := filepath.Base(abs)
		if short[name] > 1 {
			if name = parentLabel(abs); long[name] > 1 {
				name = abs
			}
		}
		out[name] = abs
	}
	return out
}

// orderedLabels puts recently used projects first and the rest by name.
func orderedLabels(roots map[string]string, recent []string) []string {
	rank := map[string]int{}
	for i, path := range recent {
		if _, seen := rank[path]; !seen {
			rank[path] = i
		}
	}
	var out []string
	for name := range roots {
		out = append(out, name)
	}
	sort.Slice(out, func(i, j int) bool {
		a, usedA := rank[roots[out[i]]]
		b, usedB := rank[roots[out[j]]]
		if usedA != usedB {
			return usedA
		}
		if usedA && a != b {
			return a < b
		}
		return out[i] < out[j]
	})
	return out
}

func parentLabel(abs string) string {
	return filepath.Base(filepath.Dir(abs)) + "/" + filepath.Base(abs)
}

// transcribe hands a recording to the desktop. It changes nothing, so it leaves no trace in the job store.
func transcribe(audio []byte, sendToDesktop func(Request) Response) Response {
	if !*desktop {
		return Response{Error: "这台设备不能转写语音"}
	}
	if len(audio) == 0 {
		return Response{Error: "录音是空的"}
	}
	return sendToDesktop(Request{Action: "voice", Audio: base64.StdEncoding.EncodeToString(audio)})
}

func main() {
	flag.Parse()
	if *desktop {
		parent := os.Getppid()
		go func() {
			for parent > 1 && os.Getppid() == parent {
				time.Sleep(time.Second)
			}
			os.Exit(0)
		}()
	}
	if *dir == "" {
		home, err := os.UserHomeDir()
		if err != nil {
			log.Fatal(err)
		}
		*dir = filepath.Join(home, ".agent-pulse", "mobile")
	}
	if *control != "" && !strings.HasPrefix(*control, "http://127.0.0.1:") {
		log.Fatal("invalid test endpoint")
	}
	if err := os.MkdirAll(*dir, 0700); err != nil {
		log.Fatal(err)
	}
	paths := flag.Args()
	if *project != "" || !*desktop {
		paths = append([]string{*project}, paths...)
	}
	for _, path := range paths {
		abs, err := filepath.Abs(path)
		if err != nil {
			log.Fatal(err)
		}
		fi, err := os.Stat(abs)
		if err != nil || !fi.IsDir() {
			log.Fatal("invalid project: ", abs)
		}
		name := filepath.Base(abs)
		if roots[name] != "" {
			log.Fatal("duplicate project name: ", name)
		}
		// Keep the configured label, but never resolve a changed symlink when the phone sends a task.
		if *desktop {
			abs, err = filepath.EvalSymlinks(abs)
			if err != nil {
				log.Fatal(err)
			}
		}
		roots[name] = abs
	}
	host, _ := os.Hostname()
	n := &tsnet.Server{Hostname: "pulse-host-" + strings.Split(host, ".")[0], Dir: *dir, ControlURL: *control}
	defer n.Close()
	if *desktop {
		// The app shows the login link itself. Keep it out of the log.
		n.UserLogf = logger.Discard
	}
	lc, err := n.LocalClient()
	if err != nil {
		log.Fatal(err)
	}
	if *desktop {
		go readDesktop(os.Stdin, runCommand(lc), mac.take)
		go watch(lc)
	}
	st, err := n.Up(context.Background())
	for err != nil && *desktop {
		// Losing the network before login finishes must not end the receiver.
		log.Print(err)
		time.Sleep(5 * time.Second)
		st, err = n.Up(context.Background())
	}
	if err != nil {
		log.Fatal(err)
	}
	if st.Self == nil || st.Self.UserID == 0 {
		log.Fatal("requires personal account")
	}
	uid := st.Self.UserID
	l, err := n.Listen("tcp", ":48761")
	if err != nil {
		log.Fatal(err)
	}
	listening.Store(true)
	log.Print("AgentPulse ready ", st.TailscaleIPs)
	server := http.Server{ReadTimeout: 10 * time.Second, WriteTimeout: 20 * time.Second, Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		peer, err := lc.WhoIs(r.Context(), r.RemoteAddr)
		if err != nil || peer == nil || peer.Node == nil || !sameOwner(int64(uid), int64(peer.Node.User), len(peer.Node.Tags)) || r.Method != "POST" || (r.URL.Path != "/v1" && r.URL.Path != "/v1/voice") || r.Header.Get("Origin") != "" {
			http.Error(w, "forbidden", 403)
			return
		}
		markSeen(peer.Node.StableID)
		serve(w, r, mac.ask)
	})}
	log.Fatal(server.Serve(l))
}

// serve answers a request whose sender has been checked. Requests run side by side.
func serve(w http.ResponseWriter, r *http.Request, sendToDesktop func(Request) Response) {
	if r.URL.Path == "/v1/voice" {
		// A recording takes longer to arrive and to answer than a line of text.
		limits := http.NewResponseController(w)
		_ = limits.SetReadDeadline(time.Now().Add(30 * time.Second))
		_ = limits.SetWriteDeadline(time.Now().Add(75 * time.Second))
		audio, err := io.ReadAll(http.MaxBytesReader(w, r.Body, longestAudio))
		if err != nil {
			http.Error(w, "bad request", 400)
			return
		}
		json.NewEncoder(w).Encode(transcribe(audio, sendToDesktop))
		return
	}
	var req Request
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, 65536)).Decode(&req) != nil {
		http.Error(w, "bad request", 400)
		return
	}
	json.NewEncoder(w).Encode(dispatch(req, sendToDesktop))
}

func sameOwner(self, remote int64, tags int) bool {
	return self != 0 && self == remote && tags == 0
}
