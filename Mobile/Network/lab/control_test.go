package lab

import (
	"net/http"
	"net/http/httptest"
	"os"
	"tailscale.com/tstest/integration"
	"tailscale.com/tstest/integration/testcontrol"
	"tailscale.com/types/logger"
	"testing"
	"time"
)

func TestControl(t *testing.T) {
	if os.Getenv("PULSE_LAB") == "" {
		t.Skip()
	}
	c := &testcontrol.Server{AllNodesSameUser: true, DERPMap: integration.RunDERPAndSTUN(t, logger.Discard, "127.0.0.1"), Logf: logger.Discard}
	c.HTTPTestServer = httptest.NewServer(c)
	defer c.HTTPTestServer.Close()
	g, err := NewGate(c.HTTPTestServer.Listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer g.Close()
	remote := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		g.Shut.Store(r.URL.Path == "/shut")
	}))
	defer remote.Close()
	// pulse.sh reads this line: the gate's remote, the gate, the server itself.
	t.Log(remote.URL, g.URL(), c.HTTPTestServer.URL)
	time.Sleep(45 * time.Minute)
}
