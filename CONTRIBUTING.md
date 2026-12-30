# Contributing

Open an issue before a larger change. Keep a pull request to one topic, and say what changed and why.

Every change goes into `main` through a pull request. All checks must be green, then a maintainer merges it. Your contribution is under the [Apache-2.0](LICENSE) license of this repository.

A new or updated dependency needs a license that fits Apache-2.0 and its line in [THIRD_PARTY.md](THIRD_PARTY.md). A check looks at both.

Be kind: the [code of conduct](CODE_OF_CONDUCT.md) applies here.

## Tests

You need Xcode 26 or newer and [uv](https://docs.astral.sh/uv/).

```
cd server && uv run pytest
cd client && swift test
```

Both run without an AI account. More tests, which make real calls to an agent, load a speech model or take the keyboard focus, are switched on one by one: see [server/README.md](server/README.md) and [client/README.md](client/README.md).

The scripts in [bench/](bench/README.md) move the real mouse and type on the real keyboard. Run them only when nobody uses the Mac.

To try a change in the app, build it with `client/build-app.sh`. With `MOONWALK_DRY_RUN=1` the app draws and logs what it would do and does not do it.

## Pictures, logs and test data

Do not put real screens, names, addresses or keys in the repository or in an issue. Make them up.

## Security problems

Do not open a public issue, see [SECURITY.md](SECURITY.md).
