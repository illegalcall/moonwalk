Moonwalk is a Mac app that uses your Mac for you. You say or type what you want, and it looks at the screen, clicks, types and opens apps until it is done. This is the first version you can download.

**It acts without asking first.** It can send, change or delete things in any app you are signed in to. Pictures of your screen and your requests go to your own AI account.

## What you need

- A Mac with Apple silicon (M1 or newer) and macOS 26 or newer
- Claude Code with a paid Claude plan or a Console account, or another agent or an API key
- About 1 GB of free space, and internet at the first start

## Install

1. Download `Moonwalk.dmg` below, open it and drag moonwalk onto Applications.
2. Open moonwalk in Applications. macOS blocks it and says "“moonwalk” Not Opened". Click "Done", not "Move to Trash".
3. Open System Settings, click "Privacy & Security" and scroll down to "Security".
4. Click "Open Anyway". The button is there for about an hour after step 2; if it is gone, open moonwalk again.
5. Confirm that you want to open it and enter your Mac password.

macOS blocks it because the app is not registered with Apple, so Apple has not checked it for malware. Do this only if you trust it and downloaded it from this page. [Apple describes the same steps](https://support.apple.com/en-us/102445).

A window then leads through the permissions and the agent. Moonwalk downloads about 70 MB at the first start, and about 390 MB more when you turn on talking. [SETUP.md](https://github.com/illegalcall/moonwalk/blob/main/SETUP.md) has every step.

## Known limits

- It does not update itself. After you replace it with a newer version, macOS blocks it once more and can ask for the permissions again.
- It watches one display at a time.
- Games, drawing apps and other apps that tell macOS little about their controls are slower and go wrong more often.
- The standard speech model knows 14 languages. Hindi loads a second one, 645 MB.

To check the download, run `shasum -a 256 Moonwalk.dmg` and compare the result with this line.
