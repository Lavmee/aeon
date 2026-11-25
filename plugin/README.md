# cc-remote mod

Connects Claude Code sessions open on this Mac (the Claude desktop app, a terminal) to
`cc-remoted`, the CC Remote daemon, so the CC Remote iPhone app can work in them directly
instead of starting a second Claude in the same session.

What it does in each interactive session:

- tells the daemon, about once a second, that the session is open and whether a turn is running;
- submits messages sent from the phone, as if typed in the session, and stops a turn on request;
- while the phone has the session open, sends permission prompts to the phone and applies its
  answer; the phone can also hand a prompt back, and then the session shows its usual dialog.

It talks only to the daemon, over the Unix socket `~/Library/Application Support/cc-remoted/bridge.sock`
(override the folder with `CC_REMOTED_HOME`). When the daemon is not running, every call fails
quietly and the session behaves as if the mod were not installed. Runs that the daemon starts
itself (`CC_REMOTE_DAEMON_RUN=1`) and headless runs with no surface are left alone.

Install from this repository:

```
claude plugin marketplace add /path/to/cc-remote
claude plugin install cc-remote@cc-remote
```

Sessions that were already open pick the mod up when they are reopened.
