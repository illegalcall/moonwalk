# Moonwalk

Moonwalk is a Mac app that uses your Mac for you. You say or type what you want, and it looks at the screen, clicks, types and opens apps until it is done. It runs Claude Code, or another agent from the list in its settings, with your own account.

**Read this before you start it:**

- It acts without asking first. It can send, change or delete things in any app you are signed in to. Mistakes are possible and there is no general undo.
- It sends pictures of your screen, the names of what is on it and your requests to your own AI account. Close what you do not want to send.
- Text on a web page or in a message can try to mislead the agent. Watch it when it works with content from strangers.

## What it needs

- A Mac with Apple silicon (M1 or newer) and macOS 26 or newer
- Claude Code with a paid Claude plan or a Console account, or another agent or an API key. What Moonwalk does counts towards the limits or the bill of that account.
- About 1 GB of free space, and internet at the first start

To build it yourself: Xcode 26 or newer and [uv](https://docs.astral.sh/uv/).

## Download

[Moonwalk.dmg](https://github.com/illegalcall/moonwalk/releases/latest/download/Moonwalk.dmg). Open it, drag moonwalk onto Applications and open it there.

The app is not registered with Apple, so Apple has not checked it for malware, and macOS blocks it the first time. [SETUP.md](SETUP.md#2-download-and-open-moonwalk) shows how to open it. An app you built yourself opens normally.

## Set up

[SETUP.md](SETUP.md) goes from an empty Mac to the first request: the download or building from the code, Claude Code and the other agents, API keys, a model on your own Mac, permissions, what to do when something does not work, and how to remove it all.

## Permissions

| Permission | Why |
|---|---|
| Accessibility | To read the controls on the screen, click and type |
| Screen Recording | To see the screen |
| Input Monitoring | To stop with Escape, and to wait a moment while you use the mouse or keyboard |
| Microphone | Only if you talk to it |
| Camera | Only if you ask for something that needs it |

## Use

- Talk: hold the right Option key, press Control+Space, or click the microphone button. Press right Option twice to keep it listening. Turn on "Talk to moonwalk" in the settings first; this downloads a speech model of about 390 MB.
- Type: press Command+Shift+J.
- Stop: press Escape, or say stop while it listens. Using the mouse or keyboard yourself does not stop it: each step waits up to about 2 seconds for you and then goes on.

## Your data

Moonwalk has no server of its own and sends no usage data to us. Speech becomes text on your Mac; the text goes to your agent, the sound does not.

| Where | What |
|---|---|
| `~/Library/Application Support/moonwalk` | Settings, conversation, memory, history of tasks, Python, speech model |
| `~/Library/Logs/moonwalk` | Logs, with the text of requests and answers |
| `~/Library/Preferences/local.moonwalk.app.plist`, `~/Library/Caches/local.moonwalk.app` | Window settings, cache |
| Keychain, `moonwalk.api-keys` | API keys, if you entered any |

The Memory page shows what it remembers and can forget it. "Clear history" on the Usage page deletes the history of tasks and the logs. [SETUP.md](SETUP.md#8-remove-it) says how to delete everything. The agent keeps its own records: Claude Code has them in `~/.claude/projects`, and your AI provider has its own rules for what it stores.

## Limits

- It watches one display at a time.
- Apps that tell macOS little about their controls, such as games and drawing apps, are slower and go wrong more often.
- The standard speech model knows 14 languages. Hindi loads a second one by itself, 645 MB; others need another model from the settings.
- It does not update itself. Download the new version and replace the app.

## How it is built

`client/` is the Mac app in Swift, `server/` the Python part that talks to the agent, and `protocol.md` describes what they send each other. `bench/` measures speed and success on real apps. See [CONTRIBUTING.md](CONTRIBUTING.md) for the tests.

Website: https://usemoonwalk.app

## License

[Apache-2.0](LICENSE). The work of others that Moonwalk uses is in [THIRD_PARTY.md](THIRD_PARTY.md).
