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
| `Agent.swift` | The loop: look, ask the model, act, check. Approvals and stuck detection |
| `Brain.swift` | The list of models, and Sonnet through Anthropic's API |
| `OllamaBrain.swift` | The two local models |
| `Computer.swift` | Screenshots, mouse and keyboard |
| `Spend.swift` | Spend record |
| `MousekeeperApp.swift`, `VoiceController.swift` | The bar, menu and voice |

</details>

<details>
<summary><b>Removing it</b></summary>

Choose **Forget API Key** in the model menu and quit the app. Then delete `~/Applications/Mousekeeper.app`, `~/Library/Application Support/Mousekeeper` and `~/Library/Logs/Mousekeeper.log`, remove Mousekeeper from the two permission lists, and delete "Mousekeeper Local Signing" in Keychain Access.

</details>

<sub>Free to use, change and share under the <a href="LICENSE">MIT License</a>. An independent project, not made or endorsed by Anthropic or Ollama.</sub>
