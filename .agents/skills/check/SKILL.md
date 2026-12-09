---
name: check
description: Always use this skill to verify a change in the Aeon repository before saying it is done, committing or opening a pull request
---

# Checking a change

Run what matches the parts you changed. In the reply or the PR, say what you ran and what you
couldn't run.

## Rust: proto, daemon, cli, apns, push-relay, mobile

```sh
cargo fmt --all
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace
RUSTDOCFLAGS=-Dwarnings cargo doc --workspace --no-deps
cargo deny --locked check          # after a change to Cargo.toml, Cargo.lock or deny.toml
scripts/check-linux.sh             # on a Mac, after a change to code under cfg(target_os = "linux")
```

- The Rust version is the one `rust-toolchain.toml` pins; rustup fetches it by itself. cargo-deny
  is the version CI takes: `cargo install --locked cargo-deny@0.20.2`.
- The workspace denies `unsafe` and `foo/mod.rs` (`[workspace.lints]` in `Cargo.toml`), and broken
  links in doc comments.
- `scripts/check-linux.sh` runs `cargo check` in the push relay's build image, in Docker.
- The daemon and the protocol are tested against `scripts/fake-claude.py`, never the real Claude:
  it would spend the owner's limits and write into their sessions. The message
  "background [seconds]" makes the stand-in leave work in the background, "agents [count]"
  makes it ask that many permissions at once, "ask", "plan" and "edit" make it ask questions,
  a plan to approve or an edit, "compacting [seconds]" has it compact the conversation that
  long before it answers, and "think" has it think aloud first. Each turn moves its five-hour
  limit by 0.4% (`fake-claude-limits.json` in the temporary folder), so a turn's end shows a
  share of the limit.
- A change to the protocol is a change in its three places (AGENTS.md, "What it is made of"). New
  fields are optional: check that the other side, at its old version, still reads the new frames.
- After a change to `Cargo.lock`, run `scripts/licenses.py`: it writes the app's Licenses screen
  (`ios/Aeon/Aeon/Settings/Licenses.json`) again; CI runs `scripts/licenses.py --check`. A new
  dependency must be under a license compatible with both MIT and Apache-2.0: `deny.toml` lists
  them, and a weak copyleft (MPL-2.0) goes in its exceptions crate by crate, after a look.
- The push relay: `cargo test -p aeon-push`. After a change to its `Dockerfile`, run
  `docker build -f push-relay/Dockerfile .` from the repository's root.

The `CI` workflow (`.github/workflows/ci.yml`) runs all of the above but `check-linux.sh` on the
owner's Linux server (the runner `aeon-linux`), on a pull request and on a push to `main` that
touches the Rust build. It also builds the push relay's image, on GitHub's own runner, and checks
the advisories every day.
To run it on a branch without a pull request: `gh workflow run CI --ref <branch>`.

## The mod: plugin/

```sh
tsc -p plugin
claude plugin validate plugin
```

`claude plugin validate` only reads the folder; it doesn't start a session.

## The DeepSeek Harness plugin: dsh-plugin/

```sh
tsc -p dsh-plugin && tsc -p dsh-plugin/test
node --test dsh-plugin/test/
cargo test -p aeon-proto --test agent_host_fixtures
```

- The tests run the plugin against a fake DSH (`dsh-plugin/test/fakes.ts`). The records and frames
  it writes are golden files in `dsh-plugin/test/fixtures`: `UPDATE=1 node --test dsh-plugin/test/`
  writes them anew, and `agent_host_fixtures` reads them back as the daemon's types, so a field
  the Rust side lacks fails there.
- A change to how it reads DSH is tried on a DSH host of one's own with a fake model and a daemon
  of one's own (AGENTS.md, "What to know about DeepSeek Harness"), never the owner's DSH: no
  `~/.dsh`, no real model.

## Swift: ios/, mac/

On a Mac:

```sh
scripts/build-ios-core.sh   # the xcframework AeonCore links (gitignored): first, and after a change to mobile/ or proto/
cd ios/AeonCore && xcodebuild -scheme AeonCore-Package -destination 'platform=macOS,arch=arm64' -testLanguage en -testRegion US test
cd ios/Aeon && xcodebuild -project Aeon.xcodeproj -scheme Aeon -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build
cd ios/Aeon && xcodebuild -project Aeon.xcodeproj -scheme AeonMac -destination 'platform=macOS,arch=arm64' CODE_SIGNING_ALLOWED=NO build
scripts/build-app.sh        # dist/Aeon.app: the daemon and the menu bar app
```

- The core's tests run on the Mac; CI runs them on the simulator too. The package has two
  libraries (`AeonCore`, and `AeonPush` for the notification service extension), so its tests are
  in the shared `AeonCore-Package` scheme. They expect the English texts whatever language the Mac
  speaks: hence `-testLanguage en` (`swift test` has no such flag).
- By name alone `xcodebuild` looks for the device on the newest iOS in Xcode, which may have no
  iPhone 17 Pro (iOS 27 has its own models): then add the version, `name=iPhone 17 Pro,OS=26.5`.
- The build has no warnings in the files you touched.
- Every new text has all its translations (the `style` skill says which and where), or the
  Translations step fails.
- A new ForeskoChatSDK call in the app has its twin in the open chat
  (`ios/AeonChat/Sources/AeonChat/Open`), or the open build fails. Without access to the SDK you
  build the open chat, which is the default.
- A new feature is checked in the simulator (iPhone 17 Pro) on real data, and temporary demo flags
  are removed afterwards. The app there is connected to a real Mac: don't press Stop or write into
  other people's sessions.
- Code in `ios/Aeon/Common/` builds for both apps: build the iPhone and the Mac scheme. A build
  without `AEON_CHAT_SDK=1` drops the SDK's pin from the project's `Package.resolved`: put it back
  (`git checkout`) before committing.
- The Mac app is tried against a daemon of its own, not the owner's: `aeond serve` with `AEON_HOME`
  and `HOME` in a scratch folder and `--claude-bin scripts/fake-claude.py`, paired by its link
  (`aeond pair --uri-only`). Opening one of the owner's sessions in the Mac app makes it watched,
  and its decisions would leave Claude's window on the Mac.
- Without a Mac, the `Screenshots` workflow shoots the app's first screen in the languages asked
  for, in a simulator of its own with nobody's data: `gh workflow run Screenshots -f languages="ar
  de ja"`, then `gh run download <id>`. It shows that a language loads and how its layout falls
  (Arabic right to left, long German), not the screens behind pairing.

Without a Mac (an agent on the Linux server), Swift is checked by the `iOS` workflow
(`.github/workflows/ios.yml`) on the owner's Mac. It runs by itself on a push to `main` that
touches iOS, the core, the protocol, `Cargo.lock` or the menu bar app. For a branch, start it by
hand:

```sh
gh workflow run iOS --ref <branch>
gh run watch <id>
gh run view <id> --log-failed
```

Its steps:

- the Rust core for iOS and the Mac;
- Licenses: `Licenses.json` against `Cargo.lock`;
- AeonCore tests, on the simulator and on the Mac;
- Signing settings: the owner's signing is untouched (AGENTS.md, "What not to do");
- App (official chat) and App (open chat): each checks which chat went into the build;
- Mac app: the `AeonMac` scheme, without ForeskoChatSDK in it;
- Translations: `scripts/check-translations.py` over the strings the compiler extracted in both
  builds;
- the menu bar app.

Pull requests don't start it: the runner is the owner's Mac. While that Mac is away,
`gh workflow run iOS --ref <branch> -f runner=github` runs it on GitHub's runner, with the SDK's
deploy key as TestFlight has it, and slower: it builds everything from nothing.

## The installer: scripts/install.sh

```sh
shellcheck -s sh scripts/install.sh && dash -n scripts/install.sh
```

- It runs under `sh`, which is `dash` on Debian and Ubuntu: POSIX only, no bash.
- On Linux, try it as root and as another user in a container with stubs for `systemctl`,
  `loginctl` and `claude`, and a release given by `AEON_BASE_URL=file:///…` (`SHA256SUMS` next to
  the files). Not on the owner's server: it restarts the `aeond` there.
- On a Mac it replaces `/Applications/Aeon.app` and stops the running one: only on the owner's
  word.
- `.github/workflows/release.yml` runs on a tag only; a prerelease tag (`v0.2.0-rc.1`) tries it
  without moving `releases/latest`, on the owner's word.

## Docs

```sh
scripts/check-links.py
```

- It checks the relative links and anchors in every tracked `*.md` and `llms.txt`; the `Docs`
  workflow runs it on every pull request and push to `main`.
- Paths, commands and names in backticks aren't links: after renaming or removing one, `git grep`
  the docs for it.
- A change to the protocol, the mod's bridge, the push relay's API or the daemon's files changes
  `llms.txt` too.
