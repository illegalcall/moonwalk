Moonwalk is a Mac app that uses your Mac for you. You say or type what you want, and it looks at the screen, clicks, types and opens apps until it is done.

**It acts without asking first.** It can send, change or delete things in any app you are signed in to. Pictures of your screen and your requests go to your own AI account.

## What you need

- A Mac with Apple silicon (M1 or newer) and macOS 26 or newer
- Claude Code with a paid Claude plan or a Console account, or another agent or an API key
- About 1 GB of free space, and internet at the first start

## Install

1. Download `Moonwalk.dmg` below, open it and drag moonwalk onto Applications.
2. Open moonwalk in Applications. macOS asks once whether you want to open an app from the internet. Click "Open".

Apple has checked the app for malware. From this version on Moonwalk updates itself while you do not use it. If you have version 0.1.0, quit it, replace the app and give the permissions once more, because it is signed differently now. When a permission is on, but Moonwalk says it is missing, click "Ask again" in Settings, under Permissions. From macOS 27.3 on, the permission to click and type takes [more steps](https://github.com/illegalcall/moonwalk/blob/main/SETUP.md#the-permission-to-click-and-type-from-macos-273-on).

A window then leads through the permissions and the agent. Moonwalk downloads about 70 MB at the first start, and about 390 MB more when you turn on talking. [SETUP.md](https://github.com/illegalcall/moonwalk/blob/main/SETUP.md) has every step.

## Known limits

- It watches one display at a time.
- Games, drawing apps and other apps that tell macOS little about their controls are slower and go wrong more often.
- The standard speech model knows 14 languages. Hindi loads a second one, 645 MB.

To check the download, run `shasum -a 256 Moonwalk.dmg` and compare the result with this line.
