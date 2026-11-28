---
name: style
description: Always use this skill before writing or editing code (Rust, Swift, TypeScript) or interface texts in the Aeon repository
---

# Code style

## Everywhere

- Names and comments are in English.
- A comment explains in full sentences why the code is as it is; it doesn't retell what the code
  does. A doc comment says what a type or function is for and how to use it.
- Describe the current state, never the history of changes ("it used to do A, now B"): history is
  in git.
- Don't list a thing's callers in its comment: the list goes stale.
- Keep related code together: a type, its own methods, its trait or protocol conformances, then
  the next type. Rust tests go at the end of the file (`#[cfg(test)] mod tests`), Swift tests in the
  package's `Tests/`.

## Rust

- rustfmt formats it (`rustfmt.toml`: 120 columns, short items on one line). It doesn't wrap
  comments: wrap them at 100.
- Clippy has no warnings: CI denies them.
- A module with submodules is `foo.rs` next to `foo/`, never `foo/mod.rs`, and there is no
  `unsafe`: `[workspace.lints]` in `Cargo.toml` denies both. A new crate takes them with
  `[lints] workspace = true`.
- Logs (`tracing`) are for the owner reading `aeond.log`. What reaches the phone is said plainly,
  as the interface would say it.

## The protocol

- It lives in three places, and new fields are optional (AGENTS.md, "What it is made of").
  `llms.txt` lists every request and frame: a change to them changes it too.
- An old daemon closes the stream on a request it doesn't know. The phone takes that as
  `RemoteError.outdated` ("Update Aeon on the Mac or aeond on the server"): send a new request
  through the helpers in `RemoteHost` that already do so.
- The push relay's API and formats are `proto/src/push.rs`. The sealing format has a test vector
  that both sides check: `seals_as_cryptokit_opens` in `daemon/src/push.rs` and `PushRelayTests`
  in AeonCore.
- A rule the daemon and the phone share changes on both sides at once: for example, the numbering
  of images in a transcript line (`daemon/src/images.rs` and `TranscriptParser`).

## Texts and their Russian

The interface speaks briefly and plainly: "Claude hasn't changed anything yet", not "No changes
present". English is the development language of every text, and each has its Russian. A new text
gets its Russian in the same change.

- The iOS app: `ios/Aeon/Aeon/Localizable.xcstrings`, and `InfoPlist.xcstrings` for Info.plist's
  texts.
  - The key is the English literal, with `%@` and `%lld` for what is interpolated.
  - A literal in `Text("...")` is looked up by itself. A `String` value goes through
    `String(localized:)`, and a helper that takes a title takes `LocalizedStringKey`.
  - A ternary inside `Text(...)` becomes `cond ? Text("a") : Text("b")`, so that each branch is a
    key.
  - Counts are plural variations in the catalog, not words glued to a number.
- One key, one Russian. When the same English needs two Russian words, make the keys differ:
  "Unsend" for a waiting message beside "Cancel" everywhere else.
- `AeonCore` and `AeonChat` have their own catalogs in `Sources/*/Resources`, used through
  `String(localized: ..., bundle: .module)`.
- The menu bar app: `mac/Resources/ru.lproj/Localizable.strings`. SwiftPM builds it, and
  `build-app.sh` copies the folder into the bundle.
- The keys `push.decision`, `push.finished` and `push.test` are the push relay's placeholder words
  (its `loc-key`), used by name.
- The daemon's push words: `Words { en, ru }` in `daemon/src/push.rs`, picked by the phone's
  `PushTarget.language`.
- The mod's words on the Mac's screen: `say(en, ru)` in `plugin/hooks/register.tsx`, by the
  session's locale. What the mod says to Claude is English only.
- Data isn't interface: the Russian words by which `PlanOutline` recognizes the parts of Claude's
  plans stay.

## Swift

- The chat's API is what `ios/AeonChat` gives in both builds: a new ForeskoChatSDK call in the app
  needs the same in the open chat.
- A custom chat row's `Hashable` value holds everything that changes the row's height: the SDK
  measures a row once per value.
- The iOS 26 pitfalls are in AGENTS.md, "The iOS app".

## Tests

- Each test protects a behavior, an invariant or a regression. Before writing one, know which bug
  would make it fail.
- Derive the expected result from the contract, not by repeating the implementation's formula.
- A test that checks nothing, or repeats another, goes.
- Swift tests expect the English texts.
