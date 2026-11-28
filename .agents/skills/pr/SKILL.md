---
name: pr
description: Always use this skill before opening a pull request in the Aeon repository
---

# Pull requests

## Describe the branch, not its last commit

A branch holds the work, its fixes and the answers to review. The title and the description are
about the whole change against the base, usually `main`. Read all of it first:

```sh
git diff main...HEAD
git log main..HEAD
```

## Title

Conventional Commits, as for a commit (the `commit` skill): `fix(daemon): ...`.

## Description

Short, with no template:

- **Summary**: what the change does and why, from the full diff. If it touches the protocol, the
  push relay's API or what pushes carry, say which side must be updated first. An old app and an
  old daemon must still work with the new one.
- **Testing**: what you ran (the `check` skill), and what you couldn't check. That can be Swift
  without a Mac, the official chat without access to ForeskoChatSDK, a real device, or pushes. The
  real Claude is never used for checks: `scripts/fake-claude.py` stands in.
- **Disclaimer**: if an AI agent wrote the PR, say which model and how it was used.

## CI

Pull requests don't start the iOS workflow: it runs on the owner's Mac, and the owner starts it
after reading the change. Run the Rust and mod checks yourself, and give their results in Testing.
