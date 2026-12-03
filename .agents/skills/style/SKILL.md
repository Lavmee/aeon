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
  of images in a transcript line, by which the phone asks for one (`daemon/src/images.rs` and the
  records' pictures in `daemon/src/agents/claude.rs`).

## Texts and their translations

The interface speaks briefly and plainly: "Claude hasn't changed anything yet", not "No changes
present". English is the development language of every text, and each is translated into the
languages of the privacy policy (`site/<language>/privacy/`): Arabic, Chinese (Simplified and
Traditional), Dutch, French, German, Hindi, Indonesian, Italian, Japanese, Korean, Polish,
Brazilian Portuguese, Russian, Spanish, Turkish and Ukrainian. A new text gets all of them in the
same change. The list of languages is the iOS project's `knownRegions`; the Translations step of
the iOS workflow reads it.

- The iPhone and Mac apps: `ios/Aeon/Common/Localizable.xcstrings`, one for both, and each app's
  `InfoPlist.xcstrings` (`Aeon/`, `AeonMac/`) for its Info.plist's texts.
  - The key is the English literal, with `%@` and `%lld` for what is interpolated.
  - A literal in `Text("...")` is looked up by itself. A `String` value goes through
    `String(localized:)`, and a helper that takes a title takes `LocalizedStringKey`.
  - A ternary inside `Text(...)` becomes `cond ? Text("a") : Text("b")`, so that each branch is a
    key.
  - Counts are plural variations in the catalog, not words glued to a number: each language
    with its own forms (Arabic six, Polish, Russian and Ukrainian four, Japanese, Korean,
    Chinese and Indonesian one).
- One key, one translation per language. When the same English needs two different words in some
  language, make the keys differ: "Unsend" for a waiting message beside "Cancel" everywhere else.
- A text about a session names its agent by the name the Mac gives (`SessionModel.agentName`,
  `AgentCatalog.name`), not "Claude": the key is `Reply to %@…`. Its translations put the name
  where it takes no ending, since another agent's name would need another one: Polish
  `agenta %@`, Turkish `%@ ajanının`. What only Claude Code has (its sign-in, the mod, Claude Sync,
  the subscription's limits) names Claude.
- `AeonCore` and `AeonChat` have their own catalogs in `Sources/*/Resources`, used through
  `String(localized: ..., bundle: .module)`.
- The menu bar app: `mac/Resources/<language>.lproj/Localizable.strings` (and `InfoPlist.strings`),
  with every language in `CFBundleLocalizations` in `mac/Info.plist`. SwiftPM builds them, and
  `build-app.sh` copies the folders into the bundle.
- The keys `push.decision`, `push.finished` and `push.test` are the push relay's placeholder words
  (its `loc-key`), used by name.
- The daemon's push words: `Phrase` and `Lang` in `daemon/src/push/words.rs`, picked by the
  phone's `PushTarget.language`; a test checks that every language's phrase takes its value.
- The mod's words on the Mac's screen: `WORDS` at the end of `plugin/hooks/register.tsx`, through
  `say(phrase, values)`, by the session's locale. What the mod says to Claude is English only.
- Arabic reads right to left: SwiftUI mirrors the layout by itself; a custom drawing that points
  somewhere (an arrow, a swipe) checks `layoutDirection`.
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
