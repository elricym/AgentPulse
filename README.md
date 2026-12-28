# Agent Pulse

**Monitor coding agents from the Mac notch, reply in place, and handle decisions from your iPhone.**

English · [简体中文](README.zh-CN.md)

Agent Pulse brings your local **Claude Code**, **Codex**, and **Antigravity** sessions into one quiet control center in the macOS notch—surfacing only what needs your call, letting you reply without breaking flow, and syncing with an optional **iPhone companion app** when you step away from your desk.

![Agent Pulse expanding from the Mac notch, deferring the first question, replying to the second, and showing a delivery receipt](docs/media/agent-pulse.gif)

*Demo using synthetic sessions. The first question is deferred for later; the second receives the reply "先修好让我看". The receipt confirms delivery to the session—the final task outcome is reported by the session itself.*

[Why Agent Pulse](#why-agent-pulse) · [Features](#features) · [Autonomy Levels](#autonomy-levels) · [Getting Started](#getting-started) · [iPhone Companion](#iphone-companion) · [Docs](#docs)

[Data & Privacy](PRIVACY.md) · [Security](SECURITY.md) · [MIT License](LICENSE) · [Third-Party Notices](THIRD_PARTY_NOTICES.md)

---

## Why Agent Pulse

When you run three to five coding agents in parallel across terminals, IDEs, and desktop apps, writing code stops being the bottleneck—**your attention** becomes the bottleneck:

- **Constant window hunting**: Across a dozen tabs and panes, which agent actually finished and which one is blocked waiting on you? Repeated `Cmd + Tab` checks shatter your flow.
- **Death by trivial confirmations**: Running tests, fixing lint, or nudging past a minor error shouldn't require switching windows just to type "go ahead".
- **Scattered state and silent collisions**: Two agents edit the same Git branch with no warning; getting a straight answer to *"where does everything stand right now?"* means digging through sessions one by one.
- **Walk away, work stalls**: Step out for coffee or a meeting, and a single question leaves an agent sitting idle until you return.

Agent Pulse is built around three principles:

1. **Respect your attention** — Lives quietly in your Mac's notch (or a virtual island on external displays). It only pops up when a decision or failure needs you, never steals focus from the window you are using, and never spams you with tool calls.
2. **Keep decisions with you** — Clearly separates what the agent actually said, what Pulse recommends, and what will be sent. Anything outside your chosen autonomy level—or any change to Pulse's rules—waits for your explicit confirmation.
3. **Traceable closure across devices** — Handle a question from the island, the original app, or your phone; state stays synced, stale options clear automatically, and history remains intact.

---

## Features

### 1. Mac Notch Control Center

- **Works on every display**: Hugs the hardware notch on MacBook screens and draws a clean virtual notch on external monitors. Collapsed wings show active agents and pending counts at a glance, with Do Not Disturb and per-display placement in Settings.
- **Original text first, recommendations in place**: The moment a session stops, the island shows the agent's actual output so you can start reading immediately—Pulse fills in a one-line summary and clickable options (with a `★` recommendation) in place right after.
- **Jump straight to the exact window or tab**: When you want to take over directly, one click focuses the right app, window, or tab—supporting Antigravity, Claude, Codex, Cursor, T3 Code, VS Code, Zed, Ghostty, Warp, iTerm2, Terminal, WezTerm, Kitty, Alacritty, Paseo, and tmux.

### 2. One Decision at a Time

When multiple sessions are waiting on you, open the **Decisions** tab to clear them cleanly one by one instead of scrolling through a noisy feed:

- **Full context on one card**: See the project, your original prompt, what the agent said, Pulse's advice, and 2–3 clear choices. Expand the full excerpt or inspect the exact text each option will send before clicking.
- **Ask Pulse without sending**: Unsure about a choice? Ask Pulse a follow-up question right on the card—it never sends anything to the underlying session.
- **Keyboard-first triage**: Move through your queue with `1` `2` `3` to pick an option, `0` to skip, `R` to write a custom reply, `S` to defer for later, `` ` `` to open the original window, and `Esc` to step back. Drafts stay saved per card.
- **Flexible reply delivery**: Choose how replies reach sessions under **Settings → Autonomy → How replies are delivered**: **Through its window**, **In the background** (no window switch, no clipboard touch), or **Silent hook**. Single-choice native Antigravity questions (`ask_question`) can also be answered directly from the card.

### 3. One Lasting Pulse Conversation

The top row of **Sessions** is always **Pulse**—your persistent chief of staff across every project:

- **One continuous thread**: Session updates, your decisions, and your chats with Pulse all live in a single ongoing conversation that carries over across days, restarts, and model switches.
- **Check status and set preferences naturally**: Ask *"What's still waiting on me?"* or *"What did the auth branch session conclude?"*, or tell Pulse *"Don't ask me about formatting-only changes in this repo"*—and it applies that preference in future reviews.
- **Confirm before acting**: Whenever Pulse wants to message a session on your behalf or save a new long-term rule, it shows you the exact text and waits for your confirmation.

### 4. Inbox, Branch Conflict Alerts & Native Sessions

- **Inbox**: Collects pending items, active work, and day-grouped history (newest first). If two agents touch the same Git branch at once, Inbox surfaces a branch conflict warning immediately.
- **Native sessions**: Search, open, and continue local **Codex** and **Claude Code** sessions—or start new ones in any local project—right from the **Sessions** tab (or menu bar → **Native Sessions…**). History stays in sync as you move between your terminal, official desktop apps, and Agent Pulse.

### 5. Voice Input (Optional)

- Hit the microphone button in any popup card, decision card, Pulse chat, or phone reply bar to dictate. Transcription lands in the input box so you can review or edit before sending—nothing is ever sent automatically.
- Runs **locally by default** using Metal-accelerated Cohere Transcribe 2.0 Nano (one-click download in **Settings → Voice input**; audio stays on your Mac), with an optional **Cohere API** mode.
- Phone voice clips are transcribed on your Mac using the same engine and language settings for consistent accuracy on mixed-language technical terms (falling back to Apple Speech with a notice when your Mac is unreachable).

---

## Autonomy Levels

Adjust the **L0–L4** slider anytime from the top bar or Settings to decide how much Pulse handles on its own:

| Level | Mode | What Pulse does |
| :--- | :--- | :--- |
| **L0** | Advise only | Points out blockers and offers choices. Never acts alone. |
| **L1** | Quiet pass | Stays quiet on low-risk updates. Every reply and choice comes to you. |
| **L2** | Simple tasks *(default)* | Finishes tests, lint, and small errors alone. Asks about trade-offs. |
| **L3** | Orchestrate | Makes routine technical choices your way. Asks about big ones. |
| **L4** | Full auto | Replies and moves work along alone within safety limits, then reports. |

> Anything beyond the selected level—or involving external side effects—always turns into a decision card for you. Automatic actions leave a compact one-line log with a one-click **"Ask me next time"** override.

---

## No Extra API Keys, Transparent Local State

- **Uses your existing logged-in CLIs**: No extra API keys or billing accounts needed. Pick your installed **Claude Code**, **Codex**, or **Antigravity** CLI and an exact model in **Settings → General**—Agent Pulse never silently falls back to another provider or default model.
- **Plain-text local files**: Stored in `~/.agent-pulse/` and one click away in Settings:
  - `MEMORY.md` — Long-term context and preferences Pulse remembers
  - `policy.md` — Rules Pulse follows when acting autonomously
  - `BOARD.md` — Project → Workstream progress ledger
- **English & Chinese UI**: Switch between **English** and **中文** in Settings; only interface chrome changes, while session transcripts and quotes stay exactly as written.

---

## Getting Started

### Requirements

- **macOS 14+** with the **Swift 6** toolchain (Apple Silicon recommended)
- At least one coding agent CLI installed and signed in: `claude` (Claude Code), `codex` (Codex CLI), or `agy` (Antigravity)
- *(Optional)* `cmake` to bundle the local voice transcription engine; `go` to bundle the phone companion daemon (`pulsed`)

### Build & Run

```bash
git clone https://github.com/elricym/AgentPulse.git
cd AgentPulse

swift test             # Check your local build & test environment
make package           # Build release app bundle at dist/AgentPulse.app
make restart           # Rebuild, wait for the previous instance to exit, and launch
```

*(You can also run `swift build -c release` to build only the desktop binary.)*

### First-Run Setup

Before using Agent Pulse on real repositories, read [Data & Privacy](PRIVACY.md) and start at **L0** in a sample project:

1. **Install lightweight hooks**: Open **Settings → Hooks** and install hooks for the agents you use. Existing config files are backed up automatically; hooks only wake Pulse when a session stops and never block native questions or tools.
2. **Pick a model for Pulse**: Open **Settings → General**, select your preferred CLI provider, load its model list, and choose an exact model.
3. **Grant Accessibility access *(recommended)***: Open **Settings → Permissions** and enable Accessibility so Agent Pulse can jump straight to the right window/tab and deliver window replies.

---

## iPhone Companion

Stay on top of your sessions away from your Mac—review cards, make decisions, chat with Pulse, or start new tasks on your Mac or a Linux host:

- **One-login setup**: Click the phone icon in the top-right corner of the Mac notch panel, then sign in with the same Tailscale account on both your Mac and iPhone.
- **No system VPN client required**: Both ends run an embedded `tsnet` node that communicates strictly over your private tailnet without routing other device traffic.
- See [Mobile/README.md](Mobile/README.md) for building the iOS app with your own Apple Developer team, TestFlight uploads, running the standalone Linux daemon, and verification steps.

---

## Permissions & Safety Boundaries

Agent Pulse is explicit about what can read or modify your machine:

- **Sandboxed new sessions**: Native sessions started or continued from Agent Pulse are restricted by default (Codex runs in a read-only sandbox; Claude runs without tools). **Exception**: replying to a Codex session already open in your terminal, or an identified T3 Code thread, executes through that existing session and inherits its permissions (which may edit files or run commands)—the UI warns you before sending.
- **Host approvals stay untouched**: Native tool-permission prompts and multi-select / multi-question native prompts remain in the host app; Agent Pulse reminds and jumps there without blocking the host.
- **No blind delivery on failure**: In **In the background** mode, if a session is busy, awaiting approval, or cannot be verified, the card stays open instead of guessing a window or overwriting your clipboard (open Claude desktop/terminal sessions and Antigravity sessions switch to the verified window on click).

For data flows, local storage, and cleanup steps, see [Data & Privacy](PRIVACY.md) and [Mobile Permissions & Limits](Mobile/README.md#权限和限制).

---

## Docs

- [简体中文说明](README.zh-CN.md)
- [Data & Privacy](PRIVACY.md) · [Security](SECURITY.md) · [MIT License](LICENSE) · [Third-Party Notices](THIRD_PARTY_NOTICES.md)
- [iPhone Companion & Linux Daemon](Mobile/README.md) *(Chinese)*
- [Product & Architecture Decisions](DECISIONS.md) *(Chinese)*
- [Changelogs](docs/changelogs/README.md) *(per-PR behavioral specs & verification logs, Chinese)*
- [Collaboration Guidelines](AGENTS.md) *(Chinese)*
