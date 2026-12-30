# Set up Moonwalk

From an empty Mac to the first request. Some steps need Terminal: press Command+Space, type `Terminal` and press Return. Paste one line at a time and press Return after each.

## 1. What you need

- A Mac with Apple silicon (M1 or newer) and macOS 26 or newer
- About 1 GB of free space and an internet connection
- An account for the agent, which does the thinking. Claude Code is the one Moonwalk is made and tested with. It needs a paid Claude plan (Pro, Max, Ultra, Team or Enterprise) or a Claude Console account with credit; the free plan is not enough. What Moonwalk does counts towards the limits or the bill of that account. Section 6 has the other agents.

## 2. Download and open Moonwalk

1. Download [Moonwalk.dmg](https://github.com/illegalcall/moonwalk/releases/latest/download/Moonwalk.dmg) and open it.
2. Drag moonwalk onto Applications.
3. Open moonwalk in your Applications folder. macOS asks once whether you want to open an app from the internet. Click "Open".

Apple has checked the app for malware.

Moonwalk updates itself while you do not use it, or when you quit it. Settings has a switch for that. Version 0.1.0 does not: quit it, download Moonwalk again, replace the app in Applications and give the permissions once more, because the app is signed differently now. When a permission is on, but Moonwalk says it is missing, section 7 has the fix.

### Or build it from the code

You need two more things:

- [Xcode 26](https://developer.apple.com/xcode/) or newer. Open it once after the installation, so that it can finish.
- [uv](https://docs.astral.sh/uv/), which gets Python and the packages:

  ```
  curl -LsSf https://astral.sh/uv/install.sh | sh
  ```

Then:

```
git clone https://github.com/illegalcall/moonwalk.git
cd moonwalk
client/build-app.sh
open client/dist/moonwalk.app
```

The build takes a few minutes the first time. You can move `client/dist/moonwalk.app` to your Applications folder. Your own build does not update itself.

If you want to build it again later, run `client/setup-dev-cert.sh` once before the first build. It makes a certificate of your own in your keychain. It is trusted for signing programs on this Mac. Without it every build looks like a new app to macOS, and you have to give the permissions again.

## 3. The first start

A window leads through four steps. You can click any of them and skip what you want to do later. Meanwhile Moonwalk downloads its parts, about 70 MB.

1. **Permissions.** Click "Allow…" at each of the three and allow moonwalk in System Settings. The first one, to click and type, has another name in each macOS: Accessibility in macOS 26, Device Control and Data Access from 27.0 to 27.2, and System & App Protection Override from 27.3 on, where it takes [more steps](#the-permission-to-click-and-type-from-macos-273-on). The others are Screen Recording and Input Monitoring. macOS may open Moonwalk again; it goes on where you were. After Screen Recording, macOS asks once more whether moonwalk may directly access your screen and audio. Choose "Allow". The question can lie over the setup window, and macOS can ask it again later.
2. **Agent.** If Claude Code or Codex on your Mac already works, the window takes it and goes on. Any other agent waits until you set it up there or click "Use". If Claude Code is missing, the window shows one line that installs it and signs you in. Click "Copy and open Terminal", paste the line there and press Return. It downloads for a few minutes and shows nothing meanwhile. Then your browser opens to sign in. Moonwalk notices by itself when you are done. "Other agents" has the rest.
3. **Talking**, if you like. "Talk to moonwalk" asks for the microphone and downloads a speech model of about 390 MB. Without it you type everything.
4. **First request.** Type one, or click "Try" at an example.

You can close the window at any time. Before the setup is over it comes back at the next start. "Set Up Again…" in the moonwalk menu opens it at any time.

### The permission to click and type, from macOS 27.3 on

A permission you gave before the update to 27.3 stays. To give it anew, click "Allow…" and do this on the page that opens, Privacy & Security > System & App Protection Override:

1. Click + and choose moonwalk under "Recently Requested". If it is not there, click "Choose App…" and take it from Applications.
2. Click "Override System Protections". [Apple's page](https://support.apple.com/en-us/149699) calls it "Bypass System Protections".
3. macOS names five things moonwalk can then do. Click "OK" on each, then "Allow System & App Protection Override".
4. Enter your password and click "Modify Settings".

Moonwalk then has full control of your Mac and can read what is in every app. macOS shows a sign in the menu bar while it controls another app.

macOS also offers "Choose Apps". That is not enough: macOS then keeps Moonwalk out of all other apps. To change it, select moonwalk in the list, remove it with − and begin again at step 1.

"Accessibility" is a page of its own since 27.3. It is for screen readers and similar programs; Moonwalk does not belong there.

## 4. Claude Code by hand

The window does this for you. These are the single steps, if you want to do them yourself or something went wrong.

1. Install it. The command shows nothing while it downloads.

   ```
   curl -fsSL https://claude.ai/install.sh | bash
   ```

2. Sign in. Your browser opens; sign in there and come back to Terminal. With a Console account, add ` --console` to the command.

   ```
   ~/.local/bin/claude auth login
   ```

3. Check it. `"loggedIn": true` means it worked.

   ```
   ~/.local/bin/claude auth status
   ```

The commands have the full path because the installer does not make `claude` known to Terminal by its name alone. If you installed it with Homebrew, type `claude` instead of `~/.local/bin/claude`. More help: [Claude Code setup](https://code.claude.com/docs/en/setup).

## 5. First requests

Moonwalk acts without asking first, so begin with something that can do no harm:

- "What is on my screen?"
- "In Calculator, work out 18 times 24."
- "Show me where to change the wallpaper."

| To | Do this |
|---|---|
| Type | Press Command+Shift+J |
| Talk | Hold the right Option key, or press Control+Space |
| Stop | Press Escape, or say "stop" while it listens |

Using the mouse or keyboard yourself does not stop it. Each step waits up to about 2 seconds for you and then goes on. Press Escape when you want the Mac back.

## 6. Other agents

They are in Settings, under Agent, "Other agents". One that is ready has a "Use" button. You can change the agent at any time. If the one in use is missing, signed out or at its limit, Moonwalk says so and offers another that is ready.

We gave ten everyday requests to two of them, on a simulated Mac. Claude did all ten, in two runs; half of the requests were done within 5 seconds. Antigravity did nine, in one run, and took about three times as long. We have not measured the other agents and services, so begin with harmless requests.

**Agents with an account.** "Set up" shows the line that installs the agent and signs you in. By hand:

| Agent | Account | Install | Sign in |
|---|---|---|---|
| [ChatGPT (Codex)](https://learn.chatgpt.com/docs/codex/cli) | ChatGPT Plus, Pro, Business, Edu or Enterprise | `curl -fsSL https://chatgpt.com/codex/install.sh \| sh` | `~/.local/bin/codex login` |
| [Antigravity](https://antigravity.google/docs/cli) | Google | `curl -fsSL https://antigravity.google/cli/install.sh \| bash` | `~/.local/bin/agy login` |
| [OpenCode](https://opencode.ai/docs/) | A model service of your choice | `curl -fsSL https://opencode.ai/v2/install \| bash` | `~/.opencode/bin/opencode auth login` |

**Services with an API key.** Make a key on the service's page, paste it in Moonwalk, click "Connect" and choose a model. The service charges for each request. The key is kept in your keychain.

| Service | Key |
|---|---|
| OpenRouter | https://openrouter.ai/settings/keys |
| OpenAI API | https://platform.openai.com/api-keys |
| Claude API | https://platform.claude.com/settings/keys |
| Gemini API | https://aistudio.google.com/apikey |
| Cerebras | https://cloud.cerebras.ai |
| OpenCode Go | https://opencode.ai/auth |

"OpenAI-compatible endpoint" is for any other service of that kind; it asks for the address too.

**A model on your own Mac.** It needs no account and no key, and your requests and screen pictures go to that program on this Mac. Ollama also lists cloud models, which run on its servers; do not choose one if you want everything to stay here. We do not recommend it for now: the one model we measured, of 3 GB, got 1 of the ten requests right, took about 60 seconds for a typical one, and paid for and deleted things against the request. Larger ones are not measured.

1. Install [Ollama](https://ollama.com/download) or [LM Studio](https://lmstudio.ai/download), or [llama.cpp](https://github.com/ggml-org/llama.cpp) if you know it.
2. Get a model that reads pictures. In Moonwalk's list the others say "no pictures".
3. Start the program. In LM Studio also turn on "Start server" in the Developer tab.
4. Moonwalk finds it by itself. Choose it under "Other agents".

The model has to work with a context of at least 16,384 tokens; Moonwalk asks for 32,768.

## 7. When something does not work

| You see | Do this |
|---|---|
| `unable to find utility "actool"` while building | Install Xcode, then run `sudo xcode-select -s /Applications/Xcode.app` |
| "uv is not installed" | Only if you built it yourself: do the uv step in section 2, then click "Try again" |
| "No internet connection" | Moonwalk goes on by itself when the connection is back |
| "Could not get the parts moonwalk needs" | Click "Try again". If it stays, look at `server.log`, see the last line |
| Claude stays "Not installed" or "Not signed in" | Do the steps of section 4 one at a time and read what Terminal says |
| An agent "is at its limit" | Wait until the time it names, or choose another agent |
| "runs with a context of … tokens" | Load the local model with a context of 16,384 or more |
| A permission is on, but Moonwalk says it is missing | Click "Ask again" in Settings, under Permissions, then allow it again. macOS kept the entry of an older version. This happens after a new build without the certificate, after the change from version 0.1.0, and when you change between your own build and the download. If there is no such button, quit Moonwalk, run `tccutil reset All local.moonwalk.app` and open it again |
| Control+Space does nothing | Another app may use it. Settings, under Talking, shows the keys in use |
| Anything else | The logs are in `~/Library/Logs/moonwalk` and `~/Library/Application Support/moonwalk/server.log`. They can contain your requests, so read them before you send them to anybody |

## 8. Remove it

1. In Settings, under Agent, click "Remove key" at each service you gave a key.
2. Quit Moonwalk and move the app to the Trash.
3. Delete its files. This also deletes its memory and history, and cannot be undone.

   ```
   rm -rf ~/Library/Application\ Support/moonwalk ~/Library/Logs/moonwalk ~/Library/Caches/local.moonwalk.app
   defaults delete local.moonwalk.app
   ```

4. Take back the permissions:

   ```
   tccutil reset All local.moonwalk.app
   ```

5. If you made the certificate in section 2, remove it:

   ```
   security delete-identity -c "Moonwalk Dev" -t ~/Library/Keychains/login.keychain-db
   ```

The agents stay. To remove Claude Code too, sign out with `~/.local/bin/claude auth logout` and follow [its page](https://code.claude.com/docs/en/setup#uninstall-claude-code).
