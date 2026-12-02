---
name: prose
description: Always use this skill before writing or editing Markdown docs (README, AGENTS, skills) in the Aeon repository
---

# Docs

## Where things go

- `README.md` is for people: what Aeon is, installing it, building it for yourself, the daemon on
  a Linux server, the push relay, the protocol in outline, security, privacy, how Aeon treats
  Claude, contributing.
- `AGENTS.md` is for agents (`CLAUDE.md` is a link to it): what the code is made of, what not to
  do, and what is easy to break: how Claude, the desktop app and the phone behave, and why the
  code is as it is. It is loaded into every session, so it keeps only what an agent needs before
  touching the code.
- `llms.txt` is the dense reference for a model's context: the parts and how they talk, every
  request and frame of `aeon/0`, the mod's bridge, the push relay's API and formats, the daemon's
  files, the invariants. It changes with any of them.
- `docs/limits.md` is what the phone can't do because Claude Code or the desktop app doesn't let
  it: why, and what to look at before trying again. AGENTS.md links to it rather than retelling it.
- `.agents/skills/` holds procedures an agent follows at a given moment, loaded only then. A
  procedure that grows in AGENTS.md moves into a skill, and AGENTS.md lists the skills.
- Comments in code say why the code is as it is (the `style` skill).

## How they are written

- In English. The interface's translations live in the String Catalogs and the `.lproj` folders,
  not in docs.
- Plainly and briefly, in full sentences: "the phone shows the button", not "button display is
  supported". The concrete case over the general rule.
- UI names as the English interface has them: "Model & Effort", Settings › Licenses.
- Names from code in backticks, as in the code: `SessionModel`, `attach_run`, `aeond`.
- The current state, not its history: no "now X, before Y". The one piece of history AGENTS.md
  keeps is the rename from cc-remote, because the code still handles the old names.
- Don't repeat what another file says: give the gist and link to it.
- Every path, command and name in a doc exists. Links are checked by `scripts/check-links.py`;
  after renaming or removing a name in backticks, `git grep` the docs for it.
- No secrets: no keys or tokens, and nothing read from them. The owner's hosts and paths are fine;
  AGENTS.md and the `release` skill already name them.
