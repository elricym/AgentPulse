package main

import (
	"encoding/json"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

func TestIdentity(t *testing.T) {
	if !sameOwner(10, 10, 0) || sameOwner(10, 11, 0) || sameOwner(10, 10, 1) || sameOwner(0, 0, 0) {
		t.Fatal("identity mismatch")
	}
}
func TestProjectAndReplay(t *testing.T) {
	isolate(t)
	r := Request{Nonce: "first", Action: "new", Text: "test", Project: "../outside"}
	if dispatch(r, nil).Error == "" {
		t.Fatal("accepted invalid project")
	}
	r.Project = "allowed"
	if dispatch(r, nil).Error == "" || len(db.Jobs) > 0 {
		t.Fatal("replay started a job")
	}
}

func TestRecentProjectsComeFirst(t *testing.T) {
	oldRoots, oldDB, oldDesktop := roots, db, *desktop
	t.Cleanup(func() { roots, db, *desktop = oldRoots, oldDB, oldDesktop })
	roots = map[string]string{"a": "/w/a", "b": "/w/b", "c": "/w/c", "d": "/w/d"}
	db, *desktop = journal{Seen: map[string]bool{}}, true
	feed := dispatch(Request{Action: "feed"}, func(Request) Response {
		return Response{Native: true, Recent: []string{"/w/c", "/w/private", "/w/b", "/w/c"}}
	})
	if got := strings.Join(feed.Projects, ","); got != "c,b,a,d" {
		t.Fatal(got)
	}
	if feed.Recent != nil {
		t.Fatal("folders must stay on the Mac: ", feed.Recent)
	}
}

func TestNativeSessionRouting(t *testing.T) {
	oldDir, oldRoots, oldDB, oldDesktop := *dir, roots, db, *desktop
	t.Cleanup(func() { *dir, roots, db, *desktop = oldDir, oldRoots, oldDB, oldDesktop })
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	*dir, roots, db, *desktop = t.TempDir(), map[string]string{"allowed": root}, journal{}, true
	var received []Request
	route := func(r Request) Response {
		received = append(received, r)
		return Response{Native: true, Selected: "session:native-abc"}
	}
	feed := dispatch(Request{Action: "feed"}, route)
	if !feed.Native || len(feed.Projects) != 1 || feed.Projects[0] != "allowed" {
		t.Fatal(feed)
	}
	for _, provider := range []string{"claude", "codex"} {
		r := Request{Action: "nativeNew", Text: "hi", Option: provider, Project: "allowed", Nonce: provider}
		if res := dispatch(r, route); res.Selected != "session:native-abc" || res.Error != "" {
			t.Fatal(res)
		}
		routed := received[len(received)-1]
		if routed.ID != root || routed.Option != provider || routed.Nonce != provider {
			t.Fatal(routed)
		}
		db = journal{} // a restart must not lose the nonce
		if dispatch(r, route).Error == "" {
			t.Fatal("accepted replay")
		}
	}
	for _, action := range []string{"reply", "stop"} {
		r := Request{Action: action, Text: "follow up", ID: "native:abc:2", Nonce: action}
		if dispatch(r, route).Error != "" || received[len(received)-1] != r {
			t.Fatal("opaque ID not preserved")
		}
	}
	for _, r := range []Request{
		{Action: "nativeNew", Text: "x", Option: "codex", Project: "../outside", Nonce: "path"},
		{Action: "nativeNew", Text: "x", Option: "claude", Project: "allowed", ID: "/tmp/other", Nonce: "id"},
		{Action: "nativeNew", Text: "x", Option: "other", Project: "allowed", Nonce: "provider"},
		{Action: "nativeNew", Text: " ", Option: "codex", Project: "allowed", Nonce: "empty"},
		{Action: "reply", ID: "native:abc:1", Text: strings.Repeat("长", 5400), Nonce: "oversized"},
		{Action: "stop", ID: "job:abc", Nonce: "wrong-stop"},
		{Action: "reply", ID: "history:native:abc", Text: "x", Nonce: "historical"},
	} {
		if dispatch(r, route).Error == "" {
			t.Fatalf("accepted %s", r.Nonce)
		}
	}
	*desktop = false
	if dispatch(Request{Action: "nativeNew", Text: "x", Option: "claude", Project: "allowed", Nonce: "standalone"}, route).Error == "" || dispatch(Request{Action: "feed"}, route).Native {
		t.Fatal("standalone advertised or accepted native sessions")
	}
	if len(received) != 5 || len(db.Jobs) > 0 {
		t.Fatalf("unexpected dispatch or duplicate job %d", len(received))
	}
}

// The desktop writes these fields and the phone reads them. A field missing here disappears without an error.
func TestItemsKeepWhatTheDesktopSends(t *testing.T) {
	sent := `{"ID":"card:1:2","Session":"session:a","Title":"t","Body":"b","Agent":"Claude","Project":"app","State":"待拍板","Time":2,` +
		`"Options":["Go"],"Choices":[{"Index":0,"Label":"Go","Kind":"reply","Text":"go","Detail":"No commit","Why":"Cheap","Pick":true}],` +
		`"Failed":true,"Question":"Go?","Asked":"Check it","Advice":"Go","Notice":"Not sent","Route":"background","Quoted":false,` +
		`"Facts":{"title":"Result","rows":[{"label":"Page 2","value":"Split"}]}}`
	var item Item
	if err := json.Unmarshal([]byte(sent), &item); err != nil {
		t.Fatal(err)
	}
	out, _ := json.Marshal(item)
	var before, after map[string]any
	json.Unmarshal([]byte(sent), &before)
	json.Unmarshal(out, &after)
	if !reflect.DeepEqual(before, after) {
		t.Fatalf("sent %v\nforwarded %v", before, after)
	}
}

func TestRecordingGoesToTheDesktopOnly(t *testing.T) {
	oldDB, oldDesktop := db, *desktop
	t.Cleanup(func() { db, *desktop = oldDB, oldDesktop })
	db = journal{Seen: map[string]bool{}}
	var received []Request
	heard := ""
	route := func(r Request) Response {
		received = append(received, r)
		return Response{Text: &heard}
	}
	*desktop = false
	if transcribe([]byte("abc"), route).Error == "" || len(received) > 0 {
		t.Fatal("a receiver without the desktop app has nothing to transcribe with")
	}
	*desktop = true
	if transcribe(nil, route).Error == "" || len(received) > 0 {
		t.Fatal("accepted an empty recording")
	}
	answer := transcribe([]byte("abc"), route)
	if len(received) != 1 || received[0] != (Request{Action: "voice", Audio: "YWJj"}) || len(db.Seen) > 0 {
		t.Fatal(received, db.Seen)
	}
	// The phone tells silence from an answer that has no words in it at all.
	if data, _ := json.Marshal(answer); !strings.Contains(string(data), `"Text":""`) {
		t.Fatal(string(data))
	}
	if data, _ := json.Marshal(Response{}); strings.Contains(string(data), `"Text"`) {
		t.Fatal(string(data))
	}
}
