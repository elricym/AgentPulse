package main

import (
	"encoding/json"
	"io"
	"log"
	"os"
	"slices"
	"strconv"
	"sync"
)

// desk carries phone requests to the desktop app and hands each answer to the request it belongs to.
// Several requests can wait at once, and answers may come back in any order.
type desk struct {
	out io.Writer
	// writing keeps every line whole and waiting in the order the lines went out. Taking an answer never
	// needs it, so a desktop that is slow to read cannot stop the answers it has already written.
	writing sync.Mutex
	last    uint64
	mu      sync.Mutex
	waiting []waiter
}
type waiter struct {
	id     string
	answer chan Response
}

var mac = &desk{out: os.Stdout}

func (d *desk) ask(r Request) Response {
	w := waiter{answer: make(chan Response, 1)}
	d.writing.Lock()
	d.last++
	w.id = strconv.FormatUint(d.last, 10)
	// Whatever a phone put here is replaced.
	r.ReqID = w.id
	d.mu.Lock()
	d.waiting = append(d.waiting, w)
	d.mu.Unlock()
	err := json.NewEncoder(d.out).Encode(r)
	d.writing.Unlock()
	if err != nil {
		log.Fatal(err)
	}
	return <-w.answer
}

// take never blocks, so commands behind an answer on the same pipe are not held up.
func (d *desk) take(line []byte) {
	var a struct {
		ReqID string
		Response
	}
	if err := json.Unmarshal(line, &a); err != nil {
		log.Fatal(err)
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	// A desktop that names no request answers them one by one, in the order they were written.
	i := slices.IndexFunc(d.waiting, func(w waiter) bool { return a.ReqID == "" || a.ReqID == w.id })
	if i < 0 {
		log.Print("answer to no request: ", a.ReqID)
		return
	}
	d.waiting[i].answer <- a.Response
	d.waiting = slices.Delete(d.waiting, i, i+1)
}
