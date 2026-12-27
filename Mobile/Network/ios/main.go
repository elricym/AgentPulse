package main

// #include <stdlib.h>
import "C"
import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"sync"
	"tailscale.com/tsnet"
	"tailscale.com/types/logger"
	"time"
)

// nodeMu guards the three below. A request holds it to read until it is done, so requests run side by
// side. Making a node and dropping it hold it alone.
var nodeMu sync.RWMutex
var node *tsnet.Server

// reads ends when the node is dropped. Requests that change nothing on the Mac run under it.
var reads, endReads = context.WithCancel(context.Background())

type Peer struct {
	ID, Name string
	Online   bool
}
type Result struct {
	Error, Login, State string
	Peers               []Peer
	Data                json.RawMessage
}

func request(dir, control, id, body string) (Result, error) {
	var command struct{ Action string }
	_ = json.Unmarshal([]byte(body), &command)
	return post(dir, control, id, "/v1", []byte(body), 12*time.Second, id == "" || command.Action == "feed")
}

// voice sends a recorded file and gets its words back. The Mac gives up after 25 seconds.
func voice(dir, control, id, file string) (Result, error) {
	audio, err := os.ReadFile(file)
	if err != nil {
		return Result{}, err
	}
	return post(dir, control, id, "/v1/voice", audio, 50*time.Second, true)
}

// hold returns with nodeMu held to read and a node in place. It lets go before it asks for the lock
// alone, which would otherwise wait for itself.
func hold(dir, control string) error {
	if control != "" && !strings.HasPrefix(control, "http://127.0.0.1:") {
		return fmt.Errorf("invalid test endpoint")
	}
	for {
		nodeMu.RLock()
		if node != nil {
			return nil
		}
		nodeMu.RUnlock()
		nodeMu.Lock()
		if node == nil {
			node = &tsnet.Server{Dir: dir, ControlURL: control, Hostname: "pulse-iphone", Logf: logger.Discard, UserLogf: logger.Discard}
		}
		nodeMu.Unlock()
	}
}

// post waits for its turn first and then takes at most limit. Set readOnly when a reset may cut it off.
func post(dir, control, id, path string, body []byte, limit time.Duration, readOnly bool) (r Result, err error) {
	if err := hold(dir, control); err != nil {
		return r, err
	}
	defer nodeMu.RUnlock()
	parent := context.Background()
	if readOnly {
		parent = reads
	}
	ctx, cancel := context.WithTimeout(parent, limit)
	defer cancel()
	lc, e := node.LocalClient()
	if e != nil {
		return r, e
	}
	st, e := lc.Status(ctx)
	if e != nil {
		return r, e
	}
	r.State = st.BackendState
	r.Login = st.AuthURL
	if st.Self == nil || st.Self.UserID == 0 || st.BackendState != "Running" {
		return r, nil
	}
	var addr string
	for _, p := range st.Peer {
		if p.UserID != st.Self.UserID || p.AltSharerUserID != 0 || p.ID == "" || !strings.HasPrefix(p.HostName, "pulse-host-") || len(p.TailscaleIPs) == 0 {
			continue
		}
		r.Peers = append(r.Peers, Peer{string(p.ID), p.HostName, p.Online})
		if id == string(p.ID) {
			addr = p.TailscaleIPs[0].String()
		}
	}
	if id == "" {
		return r, nil
	}
	if addr == "" {
		return r, fmt.Errorf("设备已不可用")
	}
	req, e := http.NewRequestWithContext(ctx, "POST", "http://"+addr+":48761"+path, bytes.NewReader(body))
	if e != nil {
		return r, e
	}
	tr := &http.Transport{DialContext: node.Dial, DisableKeepAlives: true}
	res, e := tr.RoundTrip(req)
	if e != nil {
		return r, e
	}
	defer res.Body.Close()
	data, e := io.ReadAll(io.LimitReader(res.Body, 16<<20))
	if e != nil {
		return r, e
	}
	if res.StatusCode != 200 || !json.Valid(data) {
		return r, fmt.Errorf("接收器异常 %d", res.StatusCode)
	}
	r.Data = data
	return r, nil
}

// reset drops the node, with every connection it still waits on. The next request builds a new one
// from the login saved on disk. Refreshes and recordings on their way are cut off. A message is not:
// it may have arrived already, so reset waits until its answer or its time limit.
func reset() {
	nodeMu.RLock()
	end := endReads
	nodeMu.RUnlock()
	end()
	nodeMu.Lock()
	defer nodeMu.Unlock()
	reads, endReads = context.WithCancel(context.Background())
	old := node
	node = nil
	if old == nil {
		return
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		_ = old.Close()
	}()
	// Two nodes with one key would push each other out, so give the old one time to leave.
	select {
	case <-done:
	case <-time.After(8 * time.Second):
	}
}

// All three may be called at the same time, from any thread. Each blocks until it is done.
//
//export PulseReset
func PulseReset() { reset() }

//export PulseRequest
func PulseRequest(dir, control, id, body *C.char) *C.char {
	return pack(request(C.GoString(dir), C.GoString(control), C.GoString(id), C.GoString(body)))
}

//export PulseVoice
func PulseVoice(dir, control, id, file *C.char) *C.char {
	return pack(voice(C.GoString(dir), C.GoString(control), C.GoString(id), C.GoString(file)))
}

func pack(r Result, err error) *C.char {
	if err != nil {
		r.Error = err.Error()
	}
	data, _ := json.Marshal(r)
	return C.CString(string(data))
}
func main() {}
