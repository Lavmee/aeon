---
name: release
description: Always use this skill before installing a build on the owner's Mac or Linux server, updating the push relay, or starting a TestFlight build in the Aeon repository
---

# Getting a change to the working installation

Each step here is the owner's call: an agent takes one only when asked, and then says which step
comes next.

## Order

The protocol's new fields are optional, so the phone, the daemons and the push relay can usually
be updated in any order. Two cases need an order:

- An app build with the push relay's host pushes only through daemons that know the relay.
  `aeond` on every Mac and server is updated before such a build is installed, or the phone asks
  for the update.
- If the relay starts sending a placeholder key (`push.decision`, `push.finished`, `push.test`)
  the installed app's catalog doesn't have, the app build with that key goes first, then the
  relay.

Find any other dependency like these in the diff since the last release, and say it before
starting.

## The Mac: Aeon.app and aeond

- `scripts/build-app.sh` builds only `dist/Aeon.app`. The copy that runs is
  `/Applications/Aeon.app`, and the daemon `aeond serve --exit-with-stdin` is its child process. A
  change to the daemon takes effect once the copy from `dist` is in `/Applications` and the app is
  restarted.
- Before the restart, check that the daemon has no `claude` children (`pgrep -l -P <aeond pid>`):
  runs started from the phone would be cut off.
- `osascript -e 'quit app "Aeon"'` doesn't close the app. `kill -TERM` of the `AeonMenu` process
  does, and the daemon goes with it. Then run `open /Applications/Aeon.app`. The new daemon's start
  time in `ps` shows that it runs.
- `scripts/install.sh --from dist --no-mod` does all three: it waits for the daemon's `claude`
  children, stops `AeonMenu` with TERM, puts the copy in `/Applications` and opens it. Without
  `--no-mod` it also adds the `Lavmee/aeon` marketplace, which the owner's folder one of the same
  name keeps out.

## The mod

- It is installed from the folder marketplace at the repository's root and read straight from
  `plugin/`: there is nothing to build or install. A change takes effect in sessions started after
  it, or after `/reload-plugins`.
- A session that has loaded the plugin-authoring skill even once also loads
  `~/.claude/dev-mods/<session id>/`. A mod of the same name there overrides the installed one, in
  that session only.
- It needs the Claude Code that `engines` in `plugin/.claude-plugin/plugin.json` names. When that
  range rises, tag the last commit whose mod fits the older engines `aeon--v<its version>` and push
  the tag: Claude Code installing from the `Lavmee/aeon` marketplace takes the newest version that
  fits, up to five such tags back (`aeon--v0.3.0` is the mod for 2.1.331 and 2.1.332). A folder
  marketplace has no tags, and a mod outside the engine's range is off there: on the owner's
  servers, update `claude` (`claude update`) before the copy gets a mod that needs a newer one.
- The daemon's log shows which mod talks to it: "desktop session opened … compacts=false" is a mod
  older than 0.2.0.

## The Linux server

- `scripts/install-linux.sh` runs on the server, in the repository's copy there. It builds under
  `nice`, as the server does other work too, and hands the binaries to `scripts/install.sh`, which
  puts them in `/usr/local/bin` and restarts the systemd service `aeond` once the daemon has no
  `claude` children. To update, bring the copy up to date and run the script again.
- On the owner's server that copy is `/root/aeon`, a plain folder, not a clone: the `aeon` mod
  there is installed from it too, so new sessions take a new mod as soon as the copy has it. From
  the clone in `/home/aeon`: `git archive main | tar -x -C /root/aeon`.
- An agent may itself be running under that `aeond`: a session started from the phone is its
  child, and a restart would cut it off along with every run of the phone's. Walk up the process
  tree (`ps -o ppid= -p <pid>`) before a restart. From inside such a session, build first, then
  leave the restart to a unit of its own that waits until `aeond` has no children (checked twice, a
  minute apart):

  ```sh
  systemd-run --unit=aeond-update --setenv=HOME=/root \
    --setenv=PATH="$(systemctl show aeond -p Environment --value | sed -n 's/.*PATH=\([^ ]*\).*/\1/p')" \
    /bin/sh -c 'idle() { pid=$(systemctl show -p MainPID --value aeond); [ "$pid" != 0 ] && ! pgrep -P "$pid" >/dev/null; }; while :; do if idle; then sleep 60; idle && break; fi; sleep 60; done; exec /root/aeon/scripts/install-linux.sh'
  ```

  The service's PATH goes along because the script writes the one it runs with into the unit,
  and Claude's tools need the full one.

## The push relay

- The owner's relay is `https://push.aeon.annexflow.tech`; its host is `AEON_PUSH_RELAY_HOST` in
  `ios/Aeon/Signing.xcconfig`. It runs on the Linux server in Docker:
  - the service is `/opt/aeon-push/compose.yaml`;
  - the image is built from the repository's copy in `/home/aeon` (`push-relay/Dockerfile`);
  - its home is `/opt/aeon-push/data`: the APNs key (a copy of `aeond`'s from
    `/root/.config/aeond`) and `handle.key`.
- A new `handle.key` voids every handle: never remove or replace it.
- Caddy serves the relay outside: the `caddy` container and `/opt/caddy/Caddyfile`. The relay is a
  site of its own with a certificate of its own, because the `*.annexflow.tech` wildcard doesn't
  reach a second level. Caddy sets `X-Real-IP` itself.
- To update: `git pull` in `/home/aeon`, then `docker compose up -d --build` in `/opt/aeon-push`.
  `docker compose logs` there shows the start.
- The APNs key is the owner's secret: don't read it, don't copy it anywhere else, and don't put it
  in the repository.

## The site

- `site/` is `https://aeon.annexflow.tech`: the landing page at `/` and the privacy policy App
  Store Connect links to. The policy is English at `/privacy/`, which lists the translations, and
  each translation is at `/<language>/privacy/` (`/ru/privacy/`, `/zh-hans/privacy/`); the English
  one applies where they differ.
- The landing (`site/index.html`, `site/assets/`) is built from the owner's Claude Design artifact
  "CC Remote", page "Лендинг" (`Landing.dc.html`): its markup and styles as they are, with a short
  script for the demo, the setup tabs, the questions and the copy buttons. The files in
  `site/assets/` carry a hash of their content in their name.
- Caddy serves a copy of it from `/opt/caddy/sites/aeon` (`/etc/caddy/sites/aeon` in the container,
  which mounts `/opt/caddy` read-only): the `@aeon` handler in the `*.annexflow.tech` block, before
  the 404 for unknown sites. The handler compresses text (`encode zstd gzip`), gives `/assets/*` a
  year's `immutable` cache and everything else `no-cache`.
- To update: `git pull` in `/home/aeon`, then the assets first and the pages after, so that no page
  points at an asset that isn't there yet (a 404 under `/assets/` would be cached for a year):
  `cp -r /home/aeon/site/assets/. /opt/caddy/sites/aeon/assets/ && cp -r /home/aeon/site/. /opt/caddy/sites/aeon/`.
  Caddy needs no reload for new files. A file removed from `site/` stays there until removed by
  hand; old assets can go once no page names them.

## Releases

- A release is `aeond`'s version, and the apps' too. Raise `version` in `daemon/Cargo.toml` and
  `MARKETING_VERSION` in `ios/Aeon/Aeon.xcodeproj/project.pbxproj` (both of the project's
  configurations) to it, run `cargo check` so that `Cargo.lock` follows, commit, then push a tag:
  `git tag v0.2.0 && git push origin v0.2.0`. Tag only when the owner asks for a release in so
  many words. The menu bar app takes the version from `daemon/Cargo.toml` itself (`build-app.sh`).
- The `Release` workflow (`.github/workflows/release.yml`) builds it on GitHub's runners into a
  draft and publishes it when every file is in: `aeond-<arch>-linux.tar.gz` (static, musl, x86_64
  and aarch64), `Aeon-macos.zip` (universal, Developer ID, notarized and stapled), `install.sh`
  with the tag written in, and `SHA256SUMS`. A failed job leaves the draft: delete it, and the tag
  if it changes (`gh release delete v0.2.0 --cleanup-tag`).
- A tag with a suffix (`v0.2.0-rc.1`) makes a prerelease: `releases/latest`, and so the one-liner,
  pass it over, and `install.sh --version v0.2.0-rc.1` takes it.
- Signing: the secrets `DEVELOPER_ID_P12` and `DEVELOPER_ID_PASSWORD`, the "Developer ID
  Application" certificate with its key, exported from Keychain Access as .p12, in base64
  (`base64 -i id.p12 | gh secret set DEVELOPER_ID_P12`). Only the team's Account Holder can create
  that certificate. Notarizing takes TestFlight's App Store Connect API key.
- `https://aeon.annexflow.tech/install.sh` is a redirect in Caddy, in the `@aeon` handler of
  `/opt/caddy/Caddyfile`:
  `redir /install.sh https://github.com/Lavmee/aeon/releases/latest/download/install.sh 302`.
  GitHub gives a release's files to anyone only while the repository is public.

## TestFlight

- `gh workflow run TestFlight` (`.github/workflows/testflight.yml`) archives the official build
  (`AEON_CHAT_SDK=1`) on GitHub's runner and uploads it to App Store Connect. Start it only when
  the owner asks for a TestFlight build in so many words.
- Before it, the `iOS` workflow is green on the same commit. With the owner's Mac away, the run
  waits in the queue: run it on GitHub's runner from the tag (`gh workflow run iOS --ref <tag> -f
  runner=github`).
- It runs on the `xcode-27` image with the Xcode the app is developed with (`DEVELOPER_DIR` in the
  workflow). When the owner's Xcode moves on, the workflow follows, once the image has that one
  (`images/macos/xcode-27-arm64-Readme.md` in `actions/runner-images`).
- The private ForeskoChatSDK comes with a read-only deploy key of `Foresko/ForeskoChatSDK`, whose
  private half is the secret `CHAT_SDK_KEY`. A new one, run by the owner:

  ```sh
  ssh-keygen -t ed25519 -N '' -C 'aeon TestFlight' -f chat-sdk-key
  gh repo deploy-key add chat-sdk-key.pub -R Foresko/ForeskoChatSDK -t 'aeon TestFlight'
  gh secret set CHAT_SDK_KEY -R Lavmee/aeon < chat-sdk-key
  rm chat-sdk-key chat-sdk-key.pub
  ```

- Nothing of the run is cached or kept as an artifact: the repository is public, and the SDK in
  either would be open to anyone.
- Signing and the upload go through the App Store Connect API key in the secrets `ASC_KEY_ID`,
  `ASC_ISSUER_ID` and `ASC_KEY`. The key has the Admin role: App Manager isn't let near cloud
  distribution certificates, and without them there is no App Store profile.
- The app's version is the tag's: built from `v0.5.0` it is 0.5.0, and from `v0.6.0-rc.1` 0.6.0,
  as App Store Connect takes no suffix. Built from a branch, it is the project's
  `MARKETING_VERSION`.
- The build number is the time: `YYYYMMDD.HHMM` in UTC.
- The workflow checks that ForeskoChatSDK went into the build.
- Built from a tag, the build also goes to the external testers: the `external` job
  (`scripts/testflight-external.mjs`, on GitHub's Linux runner) waits until Apple has processed it,
  writes its What to Test, adds it to the external group and submits it to Beta App Review.
  - The group is the repository variable `TESTFLIGHT_GROUP`, or the only external group the app
    has.
  - What to Test is the subjects of the `feat`, `fix` and `perf` commits since the last release,
    in English; `-f what_to_test=...` gives other words.
  - Beta App Review takes the app's Test Information in App Store Connect (a contact, notes for the
    reviewer), which the owner fills in. The first build of each version waits for the review, up
    to a day; later builds of the same version usually don't.
  - `-f external=false` keeps a build internal. `-f build=<number>` builds nothing and gives an
    uploaded build to the external testers: a build from before this job, or one whose review
    submission failed.

## Rust and dependencies

- The Rust version is `rust-toolchain.toml`, and the push relay's build image names the same one
  (`FROM rust:<version>-slim-trixie` in `push-relay/Dockerfile`). Raise both in one change, with
  clippy and the tests passing on the new version; `scripts/build-ios-core.sh` adds the iOS
  targets to it by itself.
- Dependabot opens weekly pull requests for crates, actions and the relay's base image. A crate
  update that reaches the iOS core needs `scripts/licenses.py` run on its branch, or CI and the iOS
  workflow fail on `Licenses.json`; a new license fails `cargo deny` until `deny.toml` takes it.

## The runners

The workflows run on the owner's machines, but for the push relay's image (`CI`), releases
(`Release`) and `TestFlight`, which run on GitHub's own runners, and `iOS` started by hand with
`runner=github`.

### The Linux runner

- `scripts/setup-linux-runner.sh` (as root) makes the Linux server the runner `annex`, label
  `aeon-linux`, for the `CI` and `Docs` workflows: the user `aeon-runner` with its own rustup in
  `/var/lib/aeon-runner`, the runner in `/opt/aeon-runner`, the systemd service
  `actions.runner.Lavmee-aeon.annex.service`. Run it again any time; `--reconfigure` registers
  anew.
- The service is niced, with low CPU and I/O weights and `MemoryMax=2200M` (a drop-in,
  `limits.conf`), so that a build yields to the push relay and `aeond` on the same small server.
- The runner is kept out of the docker group, which is as much as root on the server, next to the
  relay's keys and `aeond`'s home; the script takes it out if it is there. Keep it so: a job that
  needs Docker goes to GitHub's runner.
- The workflows skip pull requests from forks. A fork's pull request runs its own copy of the
  workflows, though, so what keeps it off the runners is the approval (see "Going public").

### The Mac runner

- `scripts/setup-mac-runner.sh` installs the GitHub Actions runner on the owner's Mac as a login
  agent (LaunchAgent, label `aeon-ios`).
- The runner needs the login keychain, for the git password of the private ForeskoChatSDK and for
  signing. So the script takes `SessionCreate` off the plist the runner installs itself.
- Xcode on that Mac keeps DerivedData, the compilation cache and archives on an external disk
  (`/Volumes/LVM/Xcode`) that the login agent can't write to. The workflows give `xcodebuild`
  places of their own: `-derivedDataPath`, `-IDECustomCompilationCacheLocation=…` and
  `-archivePath`.

## Going public

GitHub takes most of these settings only for a public repository (a private one answers 403 or
422), so they come right after the switch. Actions are off from just before the switch until the
approval is in place: no pull request runs under GitHub's default policy in between.

The runs of Actions become public too, their logs and artifacts with them, and the logs show
paths on the owner's Mac: so every run made while the repository was private goes first. In this
order:

```sh
R=repos/Lavmee/aeon
# Every run so far, with its log and artifacts. It can't be undone.
gh run list -R Lavmee/aeon --limit 1000 --json databaseId --jq '.[].databaseId' |
  xargs -I{} gh api -X DELETE $R/actions/runs/{}
# Nothing runs until the approval is in place.
gh api -X PUT $R/actions/permissions -F enabled=false
gh repo edit Lavmee/aeon --visibility public --accept-visibility-change-consequences
# Workflows of any outside contributor's pull request wait for the owner's approval.
gh api -X PUT $R/actions/permissions/fork-pr-contributor-approval -f approval_policy=all_external_contributors
gh api -X PUT $R/actions/permissions -F enabled=true -f allowed_actions=all
# Vulnerabilities are reported privately (SECURITY.md sends people there).
gh api -X PUT $R/private-vulnerability-reporting
# Pushed secrets are found, and a push with one is stopped.
gh api -X PATCH $R --input - <<'JSON'
{"security_and_analysis": {"secret_scanning": {"status": "enabled"},
 "secret_scanning_push_protection": {"status": "enabled"}}}
JSON
# Dependabot tells of advisories against the dependencies (dependabot.yml only raises versions).
gh api -X PUT $R/vulnerability-alerts
# main is never force-pushed or deleted; the owner still pushes to it directly.
gh api -X PUT $R/branches/main/protection --input - <<'JSON'
{"required_status_checks": null, "enforce_admins": false, "required_pull_request_reviews": null,
 "restrictions": null, "allow_force_pushes": false, "allow_deletions": false}
JSON
gh repo edit Lavmee/aeon --homepage https://aeon.annexflow.tech \
  --description "Your Claude Code sessions on your iPhone: the Mac or Linux server runs them, the phone drives them" \
  --add-topic claude-code --add-topic ios --add-topic iroh --add-topic rust --add-topic swiftui
```

### Pull requests from forks

Don't press "Approve and run" on a pull request from a fork. The `if:` that skips forks lives in
the workflow file, and a fork's pull request runs the workflows as the fork has them:

- if it doesn't touch `.github/`, every job is skipped anyway, and the approval runs nothing;
- if it does, it may have dropped the `if:` or sent a job to `aeon-linux` or `aeon-ios`, and the
  approval runs its code on the server as `aeon-runner`, or on the Mac as its owner, with the login
  keychain open.

To check a fork's change on the runners, read it, take it into a branch of this repository and
open a pull request of your own: CI then runs the code you read.

```sh
gh pr checkout <number> --branch check/<number>
git push -u origin check/<number>
gh pr create --fill --head check/<number>
```
