# aeon mod

Connects Claude Code sessions open on this Mac (the Claude desktop app, a terminal) to
`aeond`, the Aeon daemon, so the Aeon iPhone app can work in them directly
instead of starting a second Claude in the same session.

What it does in each interactive session:

- keeps a request open to the daemon (each held up to 25 s), telling it that the session is open
  and whether a turn is running, and takes the phone's commands from the answers;
- submits messages sent from the phone, as if typed in the session, and stops a turn on request;
  a message sent with Send Now enters the turn under way;
- while the phone has the session open, sends permission prompts to the phone and applies its
  answer; the phone can also hand a prompt back, and then the session shows its usual dialog;
- tells the phone what the session waits on here (a permission, a dialog), how full its context
  is and where Claude compacts it, and its mode, model and effort.

It needs Claude Code 2.1.333 or later; an older one installs the mod's 0.3.0. Its tests fake the
daemon beneath it:

```
claude plugin test plugin
```

It talks only to the daemon, over the Unix socket `~/Library/Application Support/aeond/bridge.sock`
(override the folder with `AEON_HOME`). When the daemon is not running, every call fails
quietly and the session behaves as if the mod were not installed. Runs that the daemon starts
itself (`AEON_DAEMON_RUN=1`) and headless runs with no surface are left alone.

Install from this repository:

```
claude plugin marketplace add /path/to/aeon
claude plugin install aeon@aeon
```

Sessions that were already open pick the mod up when they are reopened.
