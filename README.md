<p align="center">
  <img src="docs/hero.svg" width="100%" alt="Mousekeeper. A pointer with mouse ears adds a dentist visit to a calendar, asks before saving, then saves it.">
</p>

<h3 align="center">Tell your Mac what to do. It does the clicking.</h3>

<p align="center">
  Type or say a request. An AI model looks at your screen, moves the mouse and types until it is done.
</p>

<p align="center">
  <a href="#get-it-running">Get it running</a> &nbsp;|&nbsp;
  <a href="#pick-a-model">Pick a model</a> &nbsp;|&nbsp;
  <a href="#use-it">Use it</a> &nbsp;|&nbsp;
  <a href="#let-an-ai-agent-use-it">Let an agent use it</a> &nbsp;|&nbsp;
  <a href="#before-you-use-it-for-real-work">Read this first</a>
</p>

## It asks before it does anything big

In Safe mode, Mousekeeper stops before steps such as sending, saving or deleting, and shows you what it is about to do.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/approval-dark.png">
  <img src="docs/approval-light.png" width="100%" alt="The bar shows “Needs your OK”: Send the reply to Dana, with Allow and Don’t Allow buttons.">
</picture>

Move the mouse yourself and it pauses. Press Option+Esc and it stops.

## Get it running

You need a Mac with Apple silicon on macOS 14 or later, and Apple's command line tools (`xcode-select --install`).

**1. Build it.**

```sh
git clone https://github.com/Skobyn/mousekeeper.git
cd mousekeeper
./make-signing-cert.sh   # once per Mac
./build.sh
open ~/Applications/Mousekeeper.app
```

The certificate is made in your own keychain, so macOS keeps the app's permissions when you rebuild. Each person makes their own; do not share it.

**2. Let it see and click.** In System Settings > Privacy & Security, add Mousekeeper under both **Accessibility** and **Screen Recording**. Click **+**, press **Cmd+Shift+G**, and enter `~/Applications/Mousekeeper.app`. Then quit the app (right-click its menu-bar icon) and reopen it.

**3. Ask for something.** The first Sonnet run asks for your API key and keeps it in your keychain. To run free on your Mac instead, choose Muse or Qwen in the bar.

## Pick a model

| | Runs | You need | Cost | In our three test tasks |
|---|---|---|---|---|
| **Claude Sonnet 5.6** | Online | An API key from [platform.claude.com](https://platform.claude.com) | About $0.07 for a short task | Passed 3, about 1.5 seconds a step |
| **Muse Glimmer 1.5** | On your Mac | [Ollama](https://ollama.com), then `ollama pull muse-glimmer-1.5` (19 GB; tested on a 48 GB Mac) | Free | Passed 3, 16 to 32 seconds a step |
| **Qwen3-VL 8B** | On your Mac | Ollama, then `ollama pull qwen3-vl:8b` (6 GB) | Free | Passed 1, about 3 seconds a step |

The tasks were run on a mock mail app. The Sonnet figures come from an earlier build that reached the same model another way, so yours may differ a little.

## Use it

| To | Do this |
|---|---|
| Show or hide the bar | Option+Space, or click the mouse icon in the menu bar |
| Run a request | Type it and press Return, or click the microphone |
| Stop | Option+Esc |
| Change the model or the API key | Use the menu in the bar |
| See what you have spent | Click the amount in the bar. It is an estimate at list prices |
| Quit | Right-click the menu-bar icon |

## Let an AI agent use it

Mousekeeper can take tasks from other AI agents, such as Grok Bot or Claude Code. This is off until you turn it on.

1. Right-click the menu-bar icon and choose **AI Agents (MCP) > Let Agents Give Tasks**.
2. Add Mousekeeper to the agent as a custom MCP server:
   - **Grok Bot:** add a custom connector of type **STDIO** that runs on **This computer**. Paste **Copy Grok Bot Command** as its command and add one argument, `--mcp`. It needs no token: Mousekeeper checks that the command was started by Grok Bot. That keeps other agents from using it by accident, but a program on this Mac built to get around it could. So Mousekeeper asks you once per connection, before its first single task; a plan always needs your OK anyway. Grok Bot may reconnect after sitting idle, and then you are asked again.
   - **Others:** **Copy Setup as JSON** gives a ready `mcpServers` entry, with the server URL and token.

| Tool | What it does |
|---|---|
| `read_guide` | Tells the agent how to work with Mousekeeper, including when to check back |
| `run_task` | Starts one task |
| `run_plan` | Starts a list of tasks that you can allow all at once |
| `approve_plan` | Allows a waiting plan with a code from your phone, if you turned that on |
| `check_task` | Waits for progress or the result |
| `answer_question` | Answers a question the task asked |
| `stop_task` | Stops it |

**Checking back.** Mousekeeper cannot message an agent first, so the agent has to check. The guide tells it to do that every 2 minutes, and to ask you once whether you want it quicker. Quicker checks use more of your allowance with that agent.

<details>
<summary><b>Approve many steps at once</b></summary>

A plan shows you the whole list before anything happens:

- **Allow All** does everything on the list without asking again. The list cannot be changed afterwards, and the next run asks again.
- **Start, but Ask Me** asks before each send, save or delete, as usual.
- **Don't Run** refuses it.

When any single step asks for your OK, **Allow All in This Task** (or **Plan**) stops the asking for the rest of that run. It works for your own tasks too.

</details>

<details>
<summary><b>Approve from your phone, with Telegram</b></summary>

Right-click the menu-bar icon and choose **Approve From My Phone…**. You make a private Telegram bot with @BotFather, paste its token, and scan a code. From then on, whatever needs your OK also arrives on your phone with buttons, for agents' tasks and your own:

- **Plans:** Allow All, Start but Ask Me, or Don't Run.
- **Single steps:** Allow or Don't Allow.
- **Grok Bot connecting:** Allow or Don't Allow.

The questions come straight from Mousekeeper, so an agent cannot change what you see. Only your Telegram account can answer, each question works once, and it expires after 30 minutes. You can always answer at the Mac instead.

- The text of each question passes through Telegram, and bot chats are not end-to-end encrypted.
- Do not sign in to Telegram on this Mac, in the app or a browser. An agent could then tap Allow itself.
- The Mac must be unlocked. While a question is open, Mousekeeper keeps the screen on, so it stays unlocked for up to 30 minutes if nobody answers.
- Continue after you moved the mouse still needs the Mac.

**Results and questions on your phone** are off unless you turn on **Send Results and Questions to My Phone** in the same menu, which appears once your phone is connected. Then you get a message when an agent's task finishes or fails, and can answer its questions by replying to them in Telegram. Results can quote what was on your screen, and that text passes through Telegram too. Do not reply with passwords or codes.

</details>

<details>
<summary><b>Approve with a code from your phone instead</b></summary>

Choose **AI Agents (MCP) > Allow Plans by Phone Code…** and scan the QR code with an authenticator app. After that, the agent can show you a plan, you reply with the current six-digit code, and the whole plan runs without asking again.

- Use an authenticator that is **only on your phone**. Apple Passwords and others that sync would also put the codes on this Mac, where an agent might reach them.
- Send a code only after reading the list. The code does not say which plan it is for, so you are trusting the agent to show you the real one.
- Codes allow whole plans only, never a single step, and each works once. Five wrong tries lock them until you choose **Unlock Phone Codes** in the same menu.
- The Mac must be awake and unlocked, or the plan cannot run. For up to a minute after Mousekeeper starts, codes are refused; send the next one.

</details>

**Before you turn this on:**

- Agents' tasks start in Safe mode even if the bar is set to Hands-Off. No tool can approve a single step or resume a paused run, and a plan can only be approved with a phone code. An agent that can control the mouse by itself could still click the bar's buttons, so do not let it. The same goes for running shell commands on this Mac: an agent that can do that runs as you, and these limits cannot fully hold it.
- In Terminal, script and code editors, Safe mode asks before every Return, drag, Run button it recognizes, and shortcut not known to be harmless, whatever the model says. It knows these apps by name, so it can miss an unusual one. Elsewhere it relies partly on the model to say which steps are big, so it can miss one.
- If the agent answers a question during a plan you allowed, Mousekeeper goes back to asking you before big steps, because you have not seen that answer.
- After Allow All, the list is an instruction to the model, not a hard limit. Misleading text on the screen could lead it astray with nobody asked, so keep plans specific and stay nearby.
- The server listens only on this Mac, and needs the token. Treat the token like a password. **Replace Token** locks out every agent set up with it before. Grok Bot's command has no token, so to lock Grok Bot out, remove the connector there or turn off **Let Agents Give Tasks**.
- Agents' tasks use the model selected in the bar, and its costs.
- It is new. Results and questions on your phone have been tested only against a stand-in for Telegram so far.

## Before you use it for real work

- **Stay in Safe mode.** It can still miss a step it should ask about, so watch it work. **Hands-Off never asks**, not even before sending or deleting.
- **With Sonnet, pictures of your screen go to Anthropic**, including any email or documents that are showing. Check that this is allowed for your work data. With Muse and Qwen they stay on your Mac.
- **Do not leave it alone** with anything you could not undo.
- **Set a spend limit** on your Anthropic account. The app does not have one of its own.
- It is an experiment, tested mainly on a mock app.

<details>
<summary><b>If something goes wrong</b></summary>

- **It says permissions are missing although they are on:** remove Mousekeeper from the list with **−**, add it again, then quit and reopen it.
- **"Cannot see the screen":** the Mac may be locked or asleep.
- **The key was rejected:** choose **Set API Key…** in the model menu.
- **Step timings** are in `~/Library/Logs/Mousekeeper.log`. The log holds no screen contents or typed text.

</details>

<details>
<summary><b>Changing the code</b></summary>

`./build.sh --test` runs the tests against a mock app without touching your screen, and calls no model. `./build.sh --test live muse` tests a real model the same way. `live sonnet` does too, takes the key from the `ANTHROPIC_API_KEY` environment variable, and is billed.

| File | What it does |
|---|---|
| `Agent.swift` | The loop: look, ask the model, act, check. Approvals, plans and stuck detection |
| `Brain.swift` | The list of models, and Sonnet through Anthropic's API |
| `OllamaBrain.swift` | The two local models |
| `Computer.swift` | Screenshots, mouse and keyboard |
| `MCPServer.swift` | The MCP server for AI agents |
| `GrokBotLink.swift` | The command that connects Grok Bot to the running app |
| `PhoneApprovals.swift` | Asking for approval on your phone, through Telegram |
| `PhoneCodes.swift` | Codes for approving plans from your phone |
| `Spend.swift` | Spend record |
| `MousekeeperApp.swift`, `VoiceController.swift` | The bar, menu and voice |

</details>

<details>
<summary><b>Removing it</b></summary>

Choose **Forget API Key** in the model menu. If you set up phone approvals or phone codes, turn them off in the menu-bar icon's menu. Quit the app. Then delete `~/Applications/Mousekeeper.app`, `~/Library/Application Support/Mousekeeper` and `~/Library/Logs/Mousekeeper.log`, remove Mousekeeper from the two permission lists, and delete "Mousekeeper Local Signing" in Keychain Access.

</details>

<sub>Free to use, change and share under the <a href="LICENSE">MIT License</a>. An independent project, not made or endorsed by Anthropic, Ollama, xAI or Telegram.</sub>
