# Mousekeeper

*It keeps the mouse, so you don't have to.*

A small Mac menu-bar app. Type or say what you want done, and an AI model does it by looking at your screen and using the mouse and keyboard.

## What you need

- A Mac with Apple silicon, on macOS 14 or later
- Apple's command line tools: `xcode-select --install`
- At least one model:

| Model | What it needs | Cost | In our tests |
|---|---|---|---|
| Claude Sonnet 5.6 | An Anthropic API key from [platform.claude.com](https://platform.claude.com) | Billed to your key, about $0.07 for a short task | Fastest: about 1.5 seconds a step. Passed all 3 tasks |
| Muse Glimmer 1.5 | [Ollama](https://ollama.com), then `ollama pull muse-glimmer-1.5` (19 GB; tested on a 48 GB Mac) | Free, runs on your Mac | Slow: 16 to 32 seconds a step. Passed all 3 tasks |
| Qwen3-VL 8B | Ollama, then `ollama pull qwen3-vl:8b` (6 GB) | Free, runs on your Mac | About 3 seconds a step. Passed 1 of 3 tasks |

The Sonnet figures come from an earlier build that reached the same model another way. Yours may differ a little.

## Install

In Terminal, from this folder:

```sh
./make-signing-cert.sh   # once per Mac
./build.sh
open ~/Applications/Mousekeeper.app
```

The first command makes a signing certificate in your own keychain, so macOS keeps the app's permissions when you rebuild. Do not share or copy that certificate; each person makes their own.

## Turn on permissions

1. Open System Settings > Privacy & Security > **Accessibility**.
2. Add Mousekeeper and switch it on. The app is in the Applications folder inside your **home folder**: click **+**, press **Cmd+Shift+G**, and enter `~/Applications/Mousekeeper.app`.
3. Do the same under **Screen Recording** (it may be called "Screen & System Audio Recording").
4. Quit Mousekeeper (right-click its menu-bar icon) and reopen it.

The first Sonnet run asks for your API key and stores it in your login keychain. macOS asks for the microphone and speech recognition the first time you use voice.

## Use it

- **Show or hide the bar:** Option+Space, or click the mouse icon in the menu bar. Spotlight also opens it.
- **Run something:** type a request and press Return.
- **Stop:** Option+Esc. Moving the mouse pauses the run.
- **Change the model, or set or forget the key:** use the menu in the bar.
- **See spend:** click the amount in the bar. Amounts are estimates at list prices; your Anthropic account has the exact figures.
- **Quit:** right-click the menu-bar icon.

## Before you use it for real work

- **Stay in Safe mode.** It asks before steps such as sending, saving or deleting. It can miss one, so watch it work. **Hands-Off never asks**, not even before sending or deleting.
- **With Sonnet, screenshots of your screen go to Anthropic**, including any email or documents that are showing. Check that this is allowed for your work data. With Muse and Qwen they stay on your Mac.
- **Do not leave it unattended** with anything you could not undo.
- **Set a spend limit** on your Anthropic account. The app does not have one of its own.
- It is an experiment, tested mainly on a mock mail app.

## If something goes wrong

- **It says permissions are missing although they are on:** remove Mousekeeper from the list with **−**, add it again, then quit and reopen it.
- **"Cannot see the screen":** the Mac may be locked or asleep.
- **The key was rejected:** choose **Set API Key…** in the model menu.
- **Step timings** are in `~/Library/Logs/Mousekeeper.log`. The log holds no screen contents or typed text.

## Changing the code

`./build.sh --test` runs the tests against a mock app without touching your screen, and calls no model. `./build.sh --test live muse` tests a real model the same way. `live sonnet` does too, takes the key from the `ANTHROPIC_API_KEY` environment variable, and is billed.

| File | What it does |
|---|---|
| `Agent.swift` | The loop: look, ask the model, act, check. Approvals and stuck detection |
| `Brain.swift` | The list of models, and Sonnet through Anthropic's API |
| `OllamaBrain.swift` | The two local models |
| `Computer.swift` | Screenshots, mouse and keyboard |
| `Spend.swift` | Spend record |
| `MousekeeperApp.swift`, `VoiceController.swift` | The bar, menu and voice |

## Remove it

Choose **Forget API Key** in the model menu and quit the app. Then delete `~/Applications/Mousekeeper.app`, `~/Library/Application Support/Mousekeeper` and `~/Library/Logs/Mousekeeper.log`, remove Mousekeeper from the two permission lists, and delete "Mousekeeper Local Signing" in Keychain Access.

---

An independent project, not made or endorsed by Anthropic or Ollama.
