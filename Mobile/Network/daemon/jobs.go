package main

import (
	"context"
	"encoding/json"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

type job struct {
	Item
	Thread, Root string
	History      []Item
}
type journal struct {
	Jobs []*job
	Seen map[string]bool
}

var db journal

func save() error {
	path := filepath.Join(*dir, "jobs.json")
	data, e := json.Marshal(db)
	if e != nil {
		return e
	}
	if e = os.WriteFile(path+".tmp", data, 0600); e != nil {
		return e
	}
	return os.Rename(path+".tmp", path)
}

// load reads the job store once. Call it with mu held.
func load() {
	if db.Seen != nil {
		return
	}
	db.Seen = map[string]bool{}
	data, e := os.ReadFile(filepath.Join(*dir, "jobs.json"))
	if e == nil {
		if json.Unmarshal(data, &db) != nil || db.Seen == nil {
			log.Fatal("invalid job store")
		}
	} else if !os.IsNotExist(e) {
		log.Fatal(e)
	}
	for _, j := range db.Jobs {
		if j.State == "执行中" {
			j.State = "接收器已重启，结果未知"
		}
	}
}

func dispatch(r Request, sendToDesktop func(Request) Response) Response {
	if r.Action == "feed" {
		var res Response
		if *desktop {
			res = sendToDesktop(r)
		}
		mu.Lock()
		defer mu.Unlock()
		load()
		res.Projects, res.Recent = orderedLabels(roots, res.Recent), nil
		for _, j := range db.Jobs {
			if j.Root == roots[j.Project] {
				res.Items = append(res.Items, j.Item)
				res.Items = append(res.Items, j.History...)
			}
		}
		return res
	}
	// Looking at the conversation with Pulse changes nothing, so it is not remembered as a request.
	if r.Action == "pulse" {
		if !*desktop {
			return Response{Error: "这台设备没有 Pulse 对话"}
		}
		return sendToDesktop(r)
	}
	res, forward := accept(&r)
	if forward {
		return sendToDesktop(r)
	}
	return res
}

// accept checks a request that changes something and remembers it on disk, so that it never runs twice.
// It starts jobs of its own, and reports whether the rest is for the desktop.
func accept(r *Request) (res Response, forward bool) {
	mu.Lock()
	defer mu.Unlock()
	load()
	if r.Nonce == "" || db.Seen[r.Nonce] {
		return Response{Error: "请求已处理，请刷新"}, false
	}
	db.Seen[r.Nonce] = true
	if save() != nil {
		return Response{Error: "无法持久化请求"}, false
	}
	if r.Action == "nativeNew" {
		root := roots[r.Project]
		if !*desktop || root == "" || r.ID != "" || (r.Option != "codex" && r.Option != "claude") {
			return Response{Error: "设备、项目或 Agent 不可用，请刷新"}, false
		}
		if strings.TrimSpace(r.Text) == "" || len(r.Text) > 16000 {
			return Response{Error: "指令为空或过长"}, false
		}
		if resolved, err := filepath.EvalSymlinks(root); err != nil || resolved != root {
			return Response{Error: "项目目录已变化，请重启接收器"}, false
		}
		r.ID = root
		return Response{}, true
	}
	if strings.HasPrefix(r.ID, "native:") {
		if !*desktop || (r.Action != "stop" && r.Action != "reply") {
			return Response{Error: "原生会话操作不可用"}, false
		}
		if r.Action == "reply" && (strings.TrimSpace(r.Text) == "" || len(r.Text) > 16000) {
			return Response{Error: "指令为空或过长"}, false
		}
		return Response{}, true
	}
	if r.Action == "stop" || strings.HasPrefix(r.ID, "history:") {
		return Response{Error: "会话不可操作，请刷新"}, false
	}
	if r.Action != "new" && !strings.HasPrefix(r.ID, "job:") {
		if *desktop {
			return Response{}, true
		}
		return Response{Error: "会话不可用"}, false
	}
	if strings.TrimSpace(r.Text) == "" || len(r.Text) > 16000 {
		return Response{Error: "指令为空或过长"}, false
	}
	var j *job
	if r.Action == "new" && roots[r.Project] != "" {
		id := "job:" + r.Nonce
		j = &job{Root: roots[r.Project], Item: Item{ID: id, Session: id, Title: r.Text, Project: r.Project, Agent: "Codex"}}
		db.Jobs = append([]*job{j}, db.Jobs...)
	} else if r.Action == "reply" {
		for _, v := range db.Jobs {
			if v.ID == r.ID && v.Root == roots[v.Project] && v.Thread != "" && v.State != "执行中" {
				j = v
				old := v.Item
				old.ID = "history:" + r.Nonce
				v.History = append(v.History, old)
				v.Title = r.Text
				break
			}
		}
	}
	if j == nil {
		return Response{Error: "会话已变化，请刷新"}, false
	}
	j.State = "执行中"
	j.Body = r.Text
	j.Time = float64(time.Now().Unix())
	if save() != nil {
		return Response{Error: "无法保存任务"}, false
	}
	go run(j, r.Text, j.Thread)
	return Response{}, false
}

func run(j *job, text, thread string) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Minute)
	defer cancel()
	args := []string{"exec", "--json", "--skip-git-repo-check", "--sandbox", "read-only"}
	if thread != "" {
		args = append(args, "resume", thread)
	}
	args = append(args, "-")
	cmd := exec.CommandContext(ctx, "codex", args...)
	cmd.Dir = j.Root
	cmd.Stdin = strings.NewReader(text)
	out, e := cmd.Output()
	var body string
	for _, line := range strings.Split(string(out), "\n") {
		var ev struct {
			Type   string
			Thread string `json:"thread_id"`
			Item   struct{ Type, Text string }
		}
		if json.Unmarshal([]byte(line), &ev) != nil {
			continue
		}
		if ev.Type == "thread.started" {
			thread = ev.Thread
		}
		if ev.Type == "item.completed" && ev.Item.Type == "agent_message" {
			body = ev.Item.Text
		}
	}
	mu.Lock()
	defer mu.Unlock()
	j.Thread = thread
	j.Time = float64(time.Now().Unix())
	j.Body = body
	j.State = "已完成"
	if e != nil || body == "" {
		j.State = "执行失败"
		j.Body = "Codex 没有返回结果，请检查接收器的登录和 PATH"
		if e != nil {
			j.Body += " · " + e.Error()
		}
	}
	if e := save(); e != nil {
		log.Print(e)
	}
	log.Printf("%s %s", j.ID, j.State)
}
