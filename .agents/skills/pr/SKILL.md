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

A pull request from a branch of this repository starts the `CI` workflow (Rust, dependencies, the
push relay's image) when it touches the Rust build, and the `Docs` workflow always. Both run on the
owner's Linux server, so a pull request from a fork starts neither: the owner runs them after
reading the change, as for the iOS workflow on the owner's Mac. Run the Rust and mod checks
yourself and give their results in Testing.
