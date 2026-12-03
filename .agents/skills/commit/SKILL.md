---
name: commit
description: Always use this skill before writing a commit message in the Aeon repository
---

# Commit messages

Aeon uses [Conventional Commits](https://www.conventionalcommits.org/). Commits before 28.11.2026
are one long sentence each; leave them as they are.

## Format

```
<type>(<scope>): <subject>

<body>

<footer>
```

Only the header is required.

**Type** is one of `feat`, `fix`, `docs`, `style`, `refactor`, `perf`, `test`, `build`, `ci`,
`chore`, `revert`. Only `feat` and `fix` change what the apps, the daemon or the push relay do.

**Scope** is optional: the part the change is about.

| Scope | Folder |
| --- | --- |
| `proto` | `proto/`: the `aeon/0` protocol and the push relay's API |
| `daemon` | `daemon/`: `aeond` |
| `relay` | `push-relay/`: `aeon-push` |
| `apns` | `apns/` |
| `cli` | `cli/` |
| `mobile` | `mobile/`: the Rust core for iOS |
| `core` | `ios/AeonCore/` |
| `ios` | `ios/Aeon/Aeon/` and `ios/Aeon/Common/`: the iPhone app and what it shares with the Mac's |
| `macos` | `ios/Aeon/AeonMac/`: the Mac app, the client |
| `notifications` | `ios/Aeon/Notifications/`: the notification service extension |
| `chat` | `ios/AeonChat/` |
| `mac` | `mac/`: the menu bar app |
| `mod` | `plugin/` |
| `dsh` | `dsh-plugin/`: the plugin for DeepSeek Harness |
| `l10n` | translations only: the String Catalogs and the `.lproj` folders |
| `agents` | `.agents/` and AGENTS.md |

A protocol change goes through `proto/`, AeonCore and `cli/` at once: its scope is `proto`. Leave
the scope out when the change spans several parts and none is central, or when the type says it
all: `ci: ...` for the workflows, `docs: ...` for README.

**Subject**: English, imperative ("add", not "added" or "adds"), lowercase, no period. The whole
header stays within 72 characters. Say what changes for whoever uses or builds Aeon, not which
function was touched.

**Body** is optional. Add one when the why isn't plain from the header: the motivation and how the
behavior differs from before, in full sentences, wrapped at 72 columns.

**Footer**: `Closes #123`. A change an old app or an old daemon can't take gets `!` after the type
or scope (`feat(proto)!: ...`) and ends with:

```
BREAKING CHANGE: <what breaks, and which side to update first>
```

The protocol's new fields are optional so that this stays rare.

## Characters

ASCII only: `-` or `--` for a dash, `->` for an arrow, `...` for an ellipsis, straight quotes.

## Examples

```
fix(daemon): keep a run's permissions waiting while the phone reconnects
feat(ios): show the context's breakdown in the session panel
feat(l10n): translate the sync screen into Korean
ci: fail when a text lacks a language
docs: describe the push relay's deployment
```
