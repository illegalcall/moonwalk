# Plug-ins: agents that moonwalk can ask about

A plug-in tells moonwalk about the sessions of one product with agents. It is a folder with a `plugin.json`, here or in `plugins` in `MOONWALK_HOME`:

```
{"name": "Example", "command": ["python3", "example.py"], "needs": "~/.example/running.json"}
```

`command` runs in the folder; `python3` is the Python moonwalk runs on. With `needs`, it runs only once that file exists.

The command is an MCP server on stdin and stdout, which ends when its stdin closes. moonwalk calls these tools itself; a tool gives its result as `structuredContent`, or as JSON in the text.

- `sessions {after?}` -> `{"version": "7", "sessions": [..]}`. Without `after` it answers with what is true now. With `after` it answers once the list differs from that version, at the latest after a minute.
- `read {id}` -> `{"text": ".."}`: what the session said last, and what it waits for.
- `open {id}`: shows the session to the user.

A session is `{"id", "title", "state"}`, and may have `"project"`, `"text"` (what it asks or what happened, one line) and `"since"` (Unix time in seconds). States: `asks` (it waits for an answer or an approval), `failed`, `ready` (a pull request can be merged), `finished` (work the user asked for has ended and they have not seen it), `working`, `idle`. The first four are shown as needing the user, in this order.
