"""Stands in for the Mac app. It runs the real receiver and starts no agent.
projects: offers two projects and swaps which one was used last every few seconds.
outcomes: asks two questions in one conversation, refuses the first message, accepts the second
without ever delivering it, and quits on the third.
ask: two cards and a question Pulse is still reading. Answers the first question for Pulse a little later
and gives the card a new version, refuses the second, takes the third without saying so, and quits on the fourth.
Any other message shows up as LEAKED. The other scenarios stand for an older Mac that takes no questions.
inbox: one question, one running conversation, finished cards of today and yesterday, and idle conversations.
pulse: a conversation with Pulse. Answers the first message a little later with a message for a session, refuses
the second, gives no answer to the third until it is tried again, and keeps thinking about the fourth.
voice: asks one question and refuses the first recording. The next one brings up a second question and
never gets an answer."""
import json
import os
import subprocess
import sys
import time

receiver, lab, url, scenario = sys.argv[1:]
folders = [os.path.realpath(os.path.join(lab, name)) for name in ("alpha", "beta")]
for folder in folders:
    os.makedirs(folder, exist_ok=True)
child = subprocess.Popen(
    [receiver, "-desktop", "-state", os.path.join(lab, "desktop"), "-test-control", url],
    stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)


def write(text):
    child.stdin.write(text + "\n")
    child.stdin.flush()


write("pulse-command " + json.dumps({"Name": "projects", "Projects": folders}))


def question(name, title, option, text, age):
    return {"ID": f"card:{name}:1", "Session": "session:lab", "Title": "lab", "Body": "两种做法都可以。", "Agent": "Claude",
            "Project": "alpha", "State": "待拍板", "Time": time.time() - age, "Question": title, "Quoted": True, "Route": "background",
            "Choices": [{"Index": 0, "Label": option, "Kind": "reply", "Text": text, "Pick": True}]}


def entry(kind, name, session, title, project, state, age, body="已经处理好了。"):
    return {"ID": f"{kind}:{name}:1", "Session": "session:" + session, "Title": title, "Body": body, "Agent": "Codex",
            "Project": project, "State": state, "Time": time.time() - age, "Question": title, "CanReply": True, "Quoted": True}


items = []
if scenario == "inbox":
    day = 86400
    items = [question("a", "问题一？", "方案甲", "请用方案甲。", 600),
             entry("card", "old", "notes", "被合并的旧事", "atlas", "已处理", 240),
             entry("card", "yesterday", "gone", "昨天完成的事", "atlas", "已处理", day),
             entry("card", "earlier", "notes", "较早完成的事", "atlas", "已处理", 120),
             entry("card", "latest", "refund", "刚完成的事", "billing", "已自动处理", 60),
             entry("native", "past", "past", "昨天的旧会话", "atlas", "已回复", day),
             entry("native", "notes", "notes", "整理发布说明", "atlas", "已回复", 110),
             entry("native", "refund", "refund", "检查退款流程", "billing", "已回复", 50),
             entry("native", "login", "login", "正在改登录页", "atlas", "正在处理", 5)]
elif scenario == "outcomes":
    items = [question("a", "问题一？", "方案甲", "请用方案甲。", 0), question("b", "问题二？", "方案乙", "请用方案乙。", 60)]
elif scenario == "ask":
    items = [question("a", "问题一？", "方案甲", "请用方案甲。", 0), entry("gate", "g", "reading", "问题三？", "alpha", "待拍板", 30),
             question("b", "问题二？", "方案乙", "请用方案乙。", 60)]
    items[0]["Advice"] = "方案甲改动更小。"
elif scenario == "voice":
    items = [question("a", "问题一？", "方案甲", "请用方案甲。", 0)]
asked = []
lines, thinking = [], None
if scenario == "pulse":
    items = [entry("native", "billing", "billing", "检查退款流程", "billing", "已回复", 50),
             question("open", "登录页首屏已降到 184 KB，现在合并吗？", "合并", "合并", 40)]

    def report(name, project, title, text, state, age, **more):
        return {"ID": name, "Text": text, "Mine": False, "Time": time.time() - age,
                "News": {"Agent": "Codex", "Project": project, "Title": title, "State": state, **more}}
    lines = [report("n1", "docs", "整理发布说明", "发布说明已更新。", "不用你处理", 900), report("n2", "search", "重建索引", "索引重建完成。", "不用你处理", 880),
             report("n3", "billing", "检查退款流程", "部分退款要不要走同一个幂等键？", "已发送", 860), report("n4", "api", "清理旧接口", "删掉了 3 个没人调用的接口。", "不用你处理", 840),
             report("n5", "atlas-web", "拆分登录页的包体积", "登录页首屏已降到 184 KB，现在合并吗？", "等你决定", 820, Card="card:open"),{"ID": "1", "Text": "现在有哪些事等我决定？", "Mine": True, "Time": time.time() - 600},
             {"ID": "2", "Text": "有 **1 件事**：\n- billing：部分退款要不要走同一个幂等键？", "Mine": False, "Time": time.time() - 590}]


def talk(full):
    """Pulse finishes when its time has come."""
    global thinking, items
    if thinking and time.time() > thinking["until"]:
        lines.append({"ID": str(len(lines) + 1), "Text": thinking["answer"], "Mine": False, "Time": time.time(), **thinking["more"]})
        items = thinking["items"] + items
        thinking = None
    said = [line for line in lines if "News" not in line][-1]
    state = {"Replying": thinking is not None, "Last": said["Text"], "Time": said["Time"]}
    if "News" in lines[-1]:
        state["Report"] = {"Text": lines[-1]["News"]["Title"] + "：" + lines[-1]["Text"], "Time": lines[-1]["Time"]}
    if thinking:
        state["Activity"] = "正在搜索「退款」"
        state["Answering"] = lines[-1]["ID"]
    return {**state, "Lines": lines} if full else state


messages = 0


def discuss():
    """Brings the cards up to date with what was asked."""
    now = time.time()
    for card in items:
        about = [a for a in asked if a["card"] == card["ID"].split(":")[1] and now > a["listed"]]
        if about:
            card["Answers"] = [{"Question": a["text"], **({"Answer": "只改两个文件：\n- 登录页\n- 它的测试"} if now > a["answered"] else {})} for a in about]
        if any(now > a["answered"] for a in about):
            card["ID"] = card["ID"].rsplit(":", 1)[0] + ":2"


sent = 0
recordings = 0
last = None
for line in child.stdout:
    request = json.loads(line)
    answer = {"ReqID": request["ReqID"], "Error": "", "Native": True, "Items": items}
    if scenario == "ask":
        discuss()
        answer["CanAsk"] = True
    if scenario == "pulse":
        answer["Pulse"] = talk(request["Action"] != "feed")
        if request["Action"] not in ("feed", "pulse"):
            print("pulse", request["Action"], request["ID"], request["Text"], request["Option"], flush=True)
    if request["Action"] == "feed":
        recent = folders if int(time.time() / 7) % 2 else folders[::-1]
        answer["Recent"] = recent
        if recent != last:
            print("recent first:", os.path.basename(recent[0]), flush=True)
            last = recent
    elif request["Action"] == "nativeNew":
        name = os.path.basename(request["ID"])
        print("received for:", name, flush=True)
        items = [{"ID": "native:lab:1", "Session": "session:lab", "Title": request["Text"], "Body": "RECEIVED-" + name,
                  "Agent": "Codex", "Project": name, "State": "已回复", "Time": time.time(), "CanReply": True, "CanStop": False}]
        answer.update(Items=items, Selected="session:lab")
    elif request["Action"] == "voice":
        print("recording:", len(request["Audio"]), flush=True)
        recordings += 1
        if recordings > 1:
            items = items + [question("b", "问题二？", "方案乙", "请用方案乙。", 60)]
            continue
        answer["Error"] = "测试拒绝"
    elif scenario == "pulse":
        if request["Action"] == "pulseSend":
            messages += 1
            mine = {"ID": str(len(lines) + 1), "Text": request["Text"], "Mine": True, "Time": time.time()}
            if messages == 2:
                answer["Error"] = "Pulse 正在回答其他问题，请稍后再问"
            else:
                lines.append(mine)
            if messages == 1:
                draft = question("draft", "把 Pulse 写的这条消息发给「检查退款流程」？", "部分退款也走同一个幂等键。", "部分退款也走同一个幂等键。", 0)
                draft["Choices"].append({"Index": 1, "Label": "不发送", "Kind": "dismiss", "Text": ""})
                thinking = {"until": time.time() + 6, "answer": "消息写好了，你确认后再发。", "more": {"Drafts": ["card:draft"]}, "items": [draft]}
            elif messages == 3:
                mine["Problem"] = "等了 3 分钟还没有回答。"
            elif messages == 4:
                thinking = {"until": float("inf"), "answer": "", "more": {}, "items": []}
        elif request["Action"] == "pulseRetry":
            lines[:] = [line for line in lines if line["ID"] != request["ID"]]
            lines.append({"ID": "again", "Text": "再查一次", "Mine": True, "Time": time.time()})
            rule = question("rule", "以后含有「跑测试」的回复，Pulse 可以不问你就发送？", "", "", 0)
            rule["Choices"] = [{"Index": 0, "Label": "写入规则", "Kind": "update_policy", "Text": "[ALLOW] 跑测试"}, {"Index": 1, "Label": "不写入", "Kind": "dismiss", "Text": ""}]
            items.append(rule)
            answer["Items"] = items
            lines.append({"ID": "answer", "Text": "这次查到了。", "Mine": False, "Time": time.time(), "Drafts": ["card:rule"]})
        elif request["Action"] == "pulseStop" and request["ID"] == lines[-1]["ID"]:
            thinking = None
            lines[-1]["Problem"] = "已停止。"
            lines.append(report("n6", "api", "补上接口测试", "新增 12 个测试，全部通过。", "不用你处理", 0))
        elif request["Action"] == "option":
            items = [{**item, "State": "已写入规则" if item["ID"].startswith("card:rule") else "已发送", "Choices": []} if item["ID"] == request["ID"] else item for item in items]
            answer["Items"] = items
        answer["Pulse"] = talk(True)
    elif scenario == "ask":
        now = time.time()
        print("ask", len(asked) + 1, request["Action"], request["ID"], request["Text"], flush=True)
        if request["Action"] != "askPulse":
            items[0]["Body"] = "LEAKED " + request["Text"]
        elif request["ID"] not in [card["ID"] for card in items if card["ID"].startswith("card:")]:
            answer["Error"] = "事项已变化，请刷新"
        else:
            asked.append({"card": request["ID"].split(":")[1], "text": request["Text"], "listed": now, "answered": now + 14})
            if len(asked) == 2:
                asked[1]["listed"] = float("inf")
                answer["Error"] = "Pulse 正在回答其他问题，请稍后再问"
            elif len(asked) == 3:
                asked[2].update(listed=now + 22, answered=float("inf"))
                continue
            elif len(asked) == 4:
                child.kill()
                sys.exit()
    elif scenario == "outcomes":
        sent += 1
        print("message", sent, request["Action"], request["ID"], flush=True)
        if sent == 1:
            answer["Error"] = "测试拒绝"
        elif sent == 3:
            child.kill()
            sys.exit()
    write(json.dumps(answer))
