// Package lab holds what the isolated tests share. No app uses it.
package lab

import (
	"io"
	"net"
	"sync"
	"sync/atomic"
)

// Gate stands between a phone and the control server. While shut it takes connections and never
// answers them, not even after it opens.
type Gate struct {
	Shut     atomic.Bool
	listener net.Listener
	mu       sync.Mutex
	conns    []net.Conn
}

func NewGate(target string) (*Gate, error) {
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	g := &Gate{listener: l}
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			g.keep(c)
			if g.Shut.Load() {
				continue
			}
			up, err := net.Dial("tcp", target)
			if err != nil {
				c.Close()
				continue
			}
			g.keep(up)
			go func() { io.Copy(up, c); up.Close() }()
			go func() { io.Copy(c, up); c.Close() }()
		}
	}()
	return g, nil
}

func (g *Gate) URL() string { return "http://" + g.listener.Addr().String() }

func (g *Gate) Close() {
	g.listener.Close()
	g.mu.Lock()
	defer g.mu.Unlock()
	for _, c := range g.conns {
		c.Close()
	}
}

func (g *Gate) keep(c net.Conn) {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.conns = append(g.conns, c)
}
