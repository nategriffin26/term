# Term

Term is a terminal for iPhone. It speaks mosh and SSH, keeps your tmux sessions one swipe away, and lets you work on the remote machine's files without leaving the app.

<p align="center">
  <img src="docs/screens-terminal.png" alt="Term on iPhone: vim and cargo test in a tmux session, the Sessions page tiling four live windows with one agent asking a question, and the Files tab in a Rust project">
</p>

Term takes [Blink Shell](https://blink.sh) as its model and rebuilds it on [Ghostty](https://ghostty.org)'s terminal engine, with a mosh client written from scratch in Rust.

## What it does

- **mosh that survives iOS.** Local echo prediction, roaming between Wi-Fi and cellular, and sessions that come back after iOS kills the app in the background.
- **SSH** with Ed25519 keys made or imported in the app. Host keys are pinned on first use.
- **tmux, native.** A tmux tab lists every session on your hosts, one line each: tap one to open it in a window, long-press to see its screen, swipe or select to close them. Plus a scrollable history viewer, a Sessions page that tiles your open windows evenly (drag a border to resize, drag a window onto another's edge to split or onto its middle to swap, Select to clear or close many at once; three fingers up or a double tap at the right edge of either Duo display held upright opens it), and a swipe between windows that names where you're going.
- **Agents that tell you when they stop.** With the omp extension below, the tmux tab shows what each [omp](https://github.com/can1357/oh-my-pi) agent is working on and how far through its todo list it is. A session whose agent finished, failed or asks you something shows the answer or question under its name, and the tab's icon counts them; a long press shows the whole answer with its model, context, cost and branch. Entering the session or clearing it there quiets it on every device.
- **Private push notifications.** Pair a host in Settings to receive a generic alert when an agent asks, needs approval, finishes or fails. Tapping it resolves an opaque reference over SSH and opens that exact tmux pane. Host names, session names and agent text never go to the relay.
- **A rail of omp's messages.** In a tmux window running omp, small marks at the right edge show where each of its messages starts in the history: dim once you've read it, the accent while unread, a ring on the one it stopped on. Tap a mark, or press and slide along them to read each first line and its age, and tmux scrolls there with that line second from the top; tap below the marks to go back to the live screen. VoiceOver reads each mark and opens it. A message counts as read once its first line has been on screen for an unbroken second. Settings › Appearance › App › Message Rail turns it off.
- **Reconnect in place.** Term remembers tmux sessions entered from a shell as well as those opened from its tmux tab. Mosh reconnects automatically when contact is lost; Reconnect also works on SSH. Both attach to the same session, never recreating a missing session empty.
- **Links from other apps.** `term://attach?host=<alias>&session=<name>` opens tmux session `name` on the saved host with that alias: the tab already attached to it comes forward, otherwise a new tab attaches (`tmux new -A`).
- **Files on the host**, over SFTP: git status in the listing, search, upload and download, a code editor with syntax highlighting, and viewers for Markdown, images, PDF and video. Saves check that nobody changed the file on the host first.
- **Your Mac's screen**, the way [Screens](https://edovia.com/screens) does it: a Screen tab streams each of the Mac's displays as hardware video through a small app on the Mac. Drag anywhere to move the pointer, tap to click, two fingers to scroll with momentum, pinch to zoom while moving the picture anywhere (even past its edges, above the keyboard), press and hold to drag; Screens' toolbar with its modifier keys, arrows and edit keys. Both displays show in their arrangement, and the strip above the picture shows just one in one tap. The picture's quality adapts to the connection, or you pick it. The clipboard follows both ways, text and images. On an Apple silicon Mac, Actions › Displays › Built-in Only disconnects the external displays in software, as if their cables were pulled, so every window moves to the built-in display; All Displays brings them back where they were, at their old resolution. If the host quits while they are off, they come back when it starts again. When the Mac is locked, Term signs in to its Screen Sharing so you can unlock it; with Settings › Mac Unlock set up, Unlock does it after Face ID, and the toolbar's Actions menu also locks the Mac or turns its display off.
- **Fold mode.** Fold the iPhone Duo like a laptop and Term becomes a small MacBook for the Screen tab's Mac: its built-in display above the fold, a Mac keyboard below. The keys are a trackpad too: slide on them to move the pointer, then tap to click (twice to double-click), tap two fingers to right-click, move two to scroll, three to swipe between spaces, and hold still a moment before moving to drag. Holding the space bar points as well, and Trackpad turns the whole half into one. Modifiers work held down or tapped (a second tap locks them). The top row has Esc, brightness, Mission Control, Spotlight, dictation, media and volume (F1 to F12 with fn), the displays key (Built-in Only or All Displays in one tap, showing which), and Lock or Unlock once Mac Unlock is set up. Pinch out past Fit, slowly or with a quick flick, to see every display, then tap one or pinch in on it; an ultrawide fills the half's height and follows the pointer; while zoomed, a Fit button and a map bring the whole display back. Opening the Duo flat keeps fold mode up; its close button ends it.
- **Improve.** Hold two fingers on any screen for half a second, or tap Settings › Improve: a sheet with a thumbnail of the screen, a note (typed, or said with the Smart Keys mic and Settings › Voice) and optional photos. Send posts them to Dross on the Mac, which starts an agent that builds the change. Term reaches Dross through its SSH connection to the host named by `TERM_IMPROVE_HOST` in `app/Config` (default `mac`; empty turns Improve off), so nothing new listens on the network.
- **A floating menu** for Sessions, tmux, Files, Screen and Settings: double-tap ⌘ on the Smart Keys bar, or tap with three fingers.
- **Smart Keys** for Esc, Ctrl, Alt, symbols and arrows, with configurable key repeat.
- **Pinch to resize.** JetBrains Mono and Iosevka Nerd Fonts are built in.
- **Your look.** Settings › Appearance picks from 823 terminal themes (searchable, with a live preview; Term's own Dusk unless you pick another) or one you import as a Ghostty theme or `.itermcolors` file, the font, size and line height, and the cursor: block, bar or underline, blinking or steady, and whether programs like vim may change it. The app's own colors follow the terminal theme, on clear or tinted glass, with the text size, home screen icon and haptics yours to pick.
- **iPhone Duo layouts** for both displays, two windows side by side, and, with either display upright, the terminal across the full width under a menu dock in the status band, beside the clock.

<p align="center">
  <img src="docs/screens-files.png" alt="Swiping between tmux sessions, a Rust file in the code viewer, and a README rendered from the host">
</p>

<p align="center">
  <img src="docs/screens-duo.png" alt="Term on the iPhone Duo's inner display: two tmux sessions side by side under the menu dock in the status band, and the Sessions page opened from the dock, tiling the four open windows">
</p>

## How it works

The app is Swift and UIKit with its own Metal renderer. Everything that touches the network or the terminal state lives in a Rust core. The two meet in one C header, [`term.h`](core/termcore/include/term.h), and nothing else crosses.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/architecture-dark.svg">
    <img src="docs/architecture-light.svg" width="640" alt="The Swift app talks to the Rust core through term.h. The core holds termcore, vt (libghostty-vt), mosh and ssh. mosh reaches mosh-server over UDP, ssh reaches sshd over TCP 22, and mosh-server runs tmux on the host.">
  </picture>
</p>

`vt` wraps libghostty-vt, Ghostty's terminal emulator as a library, built from a pinned Ghostty commit with Zig. Swift never calls it. The core resolves every cell's colors and hands the app a flat frame to draw.

`mosh` is a sans-IO client for the mosh 1.4 protocol: time and datagrams go in, datagrams come out. That shape is why the same code can run in unit tests, against a real mosh-server, and under a model checker.

`ssh` is [russh](https://github.com/Eugeny/russh). It starts mosh-server, runs the commands behind the tmux tab and history, and carries SFTP for Files.

tmux on the host is the session store. Term doesn't replace it. The phone lists sessions with `tmux list-sessions`, reads a tab's history with `tmux capture-pane` (a tab outside tmux shows its own scrollback), and attaches with `tmux new -A -s NAME`, so the same sessions open on the phone and on the computer.

Vertical swipes scroll with momentum in plain shells too. SSH keeps the byte stream's scrollback; mosh keeps up to 10,000 rows observed leaving the top of successive screens, separately from its protocol snapshots. Mosh can skip intermediate output, so its local history is not a complete transcript; use SSH or tmux when every line matters. Program redraws and resizes do not manufacture history. Typing returns to the live screen. Mouse-tracking programs still receive wheel events, and alternate-screen programs without mouse tracking receive arrow keys.

Term learns a tab's client on the host's default tmux server through process ancestry over SSH, without changing the host's configuration or terminal output. It checks while the app is active, before reconnecting, and before opening a session from the tmux tab. The learned name labels the existing terminal, so selecting that session switches to it rather than opening a duplicate. A manually attached session returns to a login shell when it ends. SSH retains its last observation after a lost connection: an attach or detach between the last successful check and the drop cannot be recovered; mosh can usually inspect its surviving server before replacing it.

### omp agents

[`integrations/omp/term-agent.ts`](integrations/omp/term-agent.ts) is an omp extension. Inside tmux it keeps the agent's state in its pane as the user option `@agent`, a small JSON value (state, title, current step, todo progress, the question it asks, its last answer, model, context, cost), rewritten as the state changes and every 30 seconds. When you prompt or answer omp it sets the session option `@seen`, and Term does the same when you enter the session or clear its notification, so a stop you've seen stays quiet on every device. Outside tmux it does nothing. To install it on a host:

```sh
ln -s "$PWD/integrations/omp/term-agent.ts" ~/.omp/agent/extensions/term-agent.ts
```

New omp sessions load it. Without it, Term still reads omp's terminal title for working, asks you or idle.

Cancelled or unfinished runs report **aborted**, not done. Stops and acknowledgements use fractional Unix seconds (older integer values still work); Term acknowledges the stop it displayed, so a later stop cannot be cleared by a delayed request. Exiting omp drains its pending update before removing `@agent`.

For the message rail it also lists the session's messages in the pane option `@messages`: each one's id, time, first line (up to 32 characters, Markdown removed) and kind, newest last, the oldest dropped past 12 KB. The kind decides the mark: needs you (shown unread until you read it), worth a mark, or none. A question omp asks needs you at once; the rest wait until the agent stops, when a small model (Claude Haiku 5.5 on omp's Anthropic login, else the `tiny` or `smol` role) reads the conversation and rules on them in one call. Narration such as "next I'll run the tests" gets no mark, and each unread message that needs you is ruled on again at every stop, so one a later message repeats or settles turns into a plain mark. The message the agent stopped on always keeps a mark; if no model answers, the undecided get plain marks. The pane option `@read` holds the ids the user has read, separated by spaces: omp adds the newest when you prompt or answer it, and Term adds one when its first line has been on screen, on its own row, for an unbroken second, or you tap its mark; a write the host missed is sent again after Term next reads the pane. Term finds each marked message's first line in tmux's history with `capture-pane` and `grep`, and only matching lines cross the network.

The optional push sender, [`term-notify`](integrations/notify/README.md), watches the same `@agent` and `@seen` options for omp, Claude Code and Codex. Install it on each host and pair that host from the phone. It debounces stops and ignores ones already acknowledged. It does not edit an agent's hook configuration.

Push requires a configured relay and APNs credentials; self-hosting, secrets, revocation and the threat model are in [`relay/README.md`](relay/README.md). No relay is deployed by the source build. The phone retains the host mapping and routing key; the relay receives only an opaque reference and stop kind.

The daily usage counter is off unless you enable Settings › About › Send Daily Usage Count. It sends an independent random install ID, rotated monthly, and three flags: a successful host connection, Screen use and an agent answer. No purchase information is collected. It sends completed-day activity on the next active opportunity, with no backfill; relay reports use the receipt day. Neither the counter nor push stores IP addresses in application storage.

Term works with omp's `tui.resizeScrollback` set to `rebuild`. With it, a resize (the keyboard rising, a rotation) makes omp erase tmux's history and write its whole transcript again at the new width, so earlier messages wrap to fit the screen; on a long session that takes a few seconds and scrolls past on the phone. Term keeps tabs that are off screen at the size of the one in front and hands keyboard focus directly between terminals, so switching tabs keeps the keyboard in place and resizes nothing. Opening or closing Sessions also preserves the keyboard and every terminal grid: its thumbnails and zoom scale the existing cells, never resize the remote program. Because the rewrite moves every line, the message rail reads the pane again 1.5 s after a size change, and (at most every 3 s) when an unread message's first line shows on a row its line no longer maps to.

Mermaid drawings use the sources published by the omp extension. While tmux scrolls, Term keeps each identified drawing's row bounds and clips the same image at the screen edges; it does not resize the image to the visible fragment. Until the top is observed, the image follows the known bottom edge. Exact block rows restore known drawings immediately after large jumps or nonuniform redraws, independently of surrounding text. The terminal grid and diagram tiles reach the screen in the same display transaction; terminal frames without diagrams use asynchronous Metal presentation. Source matching and image rendering run off the display thread. An unidentified fragment or a drawing still rendering remains text until it can be identified.

SSH combines input bursts until 4 ms of silence, with a 16 ms limit for continuous output. Synchronized output (DEC mode 2026) holds the previous frame until reset, or 150 ms if the sender omits it. Completed updates remain publishable when the next update begins in the same input chunk. Term's own tmux attaches declare `sync` per client on tmux 3.2 or newer; hand-entered attaches need no configuration changes. Mosh keeps its existing frame scheduling.

### Connecting

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/connect-dark.svg">
    <img src="docs/connect-light.svg" width="640" alt="Term opens SSH, starts mosh-server with the startup command, reads MOSH CONNECT with a port and key, then talks to the server over encrypted UDP. After a network change, the next packet re-homes the server.">
  </picture>
</p>

SSH only starts the server. From then on it's encrypted UDP, and the server follows the phone to whatever address its packets come from next.

mosh-server exits on its own after a day without hearing from the phone when the session lives in tmux, and after a week for a plain shell. Inside tmux nothing is lost when it goes, and Term reconnects in place the next time you look.

### Surviving iOS

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/lifecycle-dark.svg">
    <img src="docs/lifecycle-light.svg" width="640" alt="When the app goes to the background, Term stops the network and saves a checkpoint. If iOS kills the app, the next launch reads and deletes the checkpoint and resumes on a new socket. When the server goes silent, Term probes the host and reconnects in place with a new mosh-server.">
  </picture>
</p>

iOS suspends background apps and kills them when it needs the memory. So when Term goes to the background, it stops the network and writes each mosh session's protocol state to disk. On the next launch it reads the checkpoint, deletes it, and resumes on a fresh socket with the same mosh-server.

The order matters, and it's where the bugs hide: a reused encryption nonce, or a checkpoint that names a server a reconnect already ended. So that part is formally checked, below.

The other path handles a server that's gone. Once a session has been silent for about 6 seconds, Term probes the host over SSH. If the host answers, it starts a new mosh-server and ends the old one, and you're back in the same tmux session. In the simulator, after `kill -9` on the server, the session came back on its own, without a tap.

### Screen

The Screen tab talks to Term Screen Host ([`mac/ScreenHost`](mac/ScreenHost)), a small app that runs on the Mac as a LaunchAgent. It captures each display with ScreenCaptureKit, encodes HEVC on the media engine, posts the phone's pointer, scroll and key events, and reads and writes the clipboard. The phone draws the pointer itself, at the picture's scale, so moving it never waits for the network; it sends the Mac one move per display frame. A still screen gets one sharper frame about 0.4 s after it stops changing, so text is crisp.

Actions › Quality sets how the host trades picture for speed. High streams native pixels at the full bitrate, Medium three quarters of the pixels on each axis at half the bitrate, Low half on each axis at a quarter (sizes rounded down to even pixels). Adaptive, the default, starts at High, drops a level after two one-second samples in which the phone fell behind, changes at most every 5 s, and climbs back a level after 15 seconds of frames sent without falling behind; a still screen pauses that count rather than adding to it.

The phone's keyboard types on the Mac as text, so its language need not match the Mac's. Term keeps what it typed since the Mac's caret last moved as the keyboard's document, so slide to type works as in any text field: a swiped word gets its space, Delete removes it whole, and a candidate replaces it, each sent as Deletes and text ([`ScreenKeyDocument`](app/Sources/Screen/ScreenKeyDocument.swift)). Autocorrect never rewrites what was typed key by key. A click, a key from elsewhere or Return starts the document afresh.

The host listens on a Unix socket in `~/.term` and accepts only connections that arrive through sshd. Term reaches it over its SSH connection to the Mac (a streamlocal channel), so nothing new listens on the network. Both ends compile one Swift file, [`ScreenProtocol.swift`](mac/ScreenHost/Sources/ScreenProtocol/ScreenProtocol.swift), as the wire format.

A locked Mac stops screen capture, so Term switches to the Mac's own Screen Sharing (RFB with Apple's authentication; the client is [`core/vnc`](core/vnc)) through the same SSH connection, and back once the Mac is unlocked. A Mac unlocked through Screen Sharing locks again when that session ends, so Term keeps it open until you leave the Screen.

## Build

You need Xcode 27.1 (the iOS 27.1 SDK has the iPhone Duo APIs), Rust with the iOS targets, and [XcodeGen](https://github.com/yonaskolb/XcodeGen). The Ghostty step downloads its own pinned Zig.

```sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
brew install xcodegen
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer

scripts/build-core.sh          # libghostty-vt (pinned Ghostty + Zig, ~2.5 min the first time, then cached)
                               # and the Rust core -> build/TermCore.xcframework
cd app && xcodegen generate
```

Simulator builds need no signing:

```sh
xcodebuild -project Term.xcodeproj -scheme Term \
  -destination 'platform=iOS Simulator,name=<simulator name>' build
```

To install on a phone, put your bundle ID and team in `app/Config/Local.xcconfig`. It's git-ignored, and [`Signing.xcconfig`](app/Config/Signing.xcconfig) includes it:

```
TERM_BUNDLE_ID = com.yourname.term
DEVELOPMENT_TEAM = ABCDE12345
```

Then build, install and launch:

```sh
xcodebuild -project Term.xcodeproj -scheme Term -destination 'generic/platform=iOS' \
  -derivedDataPath ../local/DerivedDataDevice build
xcrun devicectl device install app --device <udid> ../local/DerivedDataDevice/Build/Products/Debug-iphoneos/Term.app
xcrun devicectl device process launch --device <udid> com.yourname.term
```

The computer you connect to needs `mosh-server` (mosh 1.4) on its PATH or in Homebrew's usual place. tmux is optional, but it's what makes sessions shared and reconnects seamless.

For the Screen tab, run this on the Mac. It builds Term Screen Host, signs it with the Apple Development identity of `DEVELOPMENT_TEAM` (so its privacy grants survive reinstalls), installs it in `~/Applications` and starts its LaunchAgent:

```sh
scripts/install-screen-host.sh             # --uninstall removes it
```

Then allow Term Screen Host in System Settings › Privacy & Security under Screen & System Audio Recording and Accessibility, and allow its first paste from other apps. On the phone, set Settings › Apps › Term › Paste from Other Apps to Allow; otherwise each copy asks, and after Don't Allow, copies wait for Send Clipboard until Term comes back to the foreground. For a locked Mac, turn on Screen Sharing (General › Sharing); Term asks once for the Mac account's password and keeps it in the Keychain. For Unlock, run `mac-remote-unlock enroll` on a Mac running the mac-remote-unlock helper and paste the code it prints, with the Mac's tailnet name, into Settings › Mac Unlock; Term keeps the token it gets in the Keychain behind Face ID.

## Tests and formal checks

```sh
cd core && cargo test --workspace          # includes runs against a real sshd and mosh-server on 127.0.0.1
cd app && xcodebuild test -project Term.xcodeproj -scheme Term \
  -destination 'platform=iOS Simulator,name=<simulator name>'
python3 formal/mosh-resume.py              # TLA+ models, about 20 s
python3 formal/mosh-fragment.py fallback   # property tests, about 2 s (25 s on a cold build)
python3 formal/external-displays.py        # TLA+ model of Built-in Only, about 95 s
bun test integrations/omp/term-agent.test.ts # extension lifecycle; needs tmux and python3
cd relay && npm test                     # Worker runtime, fake APNs, auth, revocation and counter
python3 -m unittest discover -s integrations/notify/tests -v # host sender, real tmux and local HTTP
cd mac/ScreenHost && swift test            # host input, framing, clipboard, privacy and adaptive quality checks
```

`KeyboardSwipeTests` and `KeyboardHandoffTests` check focus, input, compact-phone rotation and per-frame keyboard geometry. `KeyboardSwipeRemoteTests` also counts tmux resizes during slow, fast and cancelled swipes in both directions, with two and three tabs. It uses the optional private SSH fixture `local/e2e/reconnect.json` (`user` and `port`) and `local/e2e/client_key`, on the isolated `tmux -L termtest` server. Start the fixture's sshd before the app suite: with the fixture configured and nothing listening, the remote tests fail instead of skipping. The tests drive the controller's gesture states; they require a foreground simulator with the software keyboard visible. Remote counters are positively controlled by hiding and showing the keyboard before each swipe matrix. `-collect-test-diagnostics never` avoids Xcode's post-test simulator diagnostic collection.

`PushProofTests` uses that private SSH fixture plus `host_key.pub`. Create `local/push-proof/enabled`, then run `testWritesPairingOverPinnedSSH` to check the actual pairing upload, permissions and removal. Run `testTappedNotificationOpensTheExactPane`, allow simulator notifications, and wait for `local/push-proof/ready.json`. Send `xcrun simctl push <simulator-udid> local/push-proof/push.apns` and tap its banner; repeat after `ready-existing.json` appears. `passed.json` records the exact active pane and verifies that the second tap reused the tab. The fixture remains for background/cold-launch checks. Create `local/push-proof/clean` and run `testRemoveProofFixture` to remove it, then delete both marker files so ordinary test runs remain noninteractive.

To record diagram scrolling, configure a private SSH fixture in `local/e2e`: `reconnect.json` contains `{"user":"<test account>","port":<test sshd port>}`, and `client_key` authenticates it. The opt-in test creates and removes only its own session on `tmux -L termtest`. It records a cold upward pass, then shows all seven fixture diagrams before exercising slow scrolls, momentum, rapid reversals and history-top/history-bottom jumps. A display-link observer checks known-image coverage and image offsets against the host's complete tmux capture without forcing terminal renders. Build the app and tests with `build-for-testing`, then run:

```sh
python3 scripts/verify-diagram-scroll.py <simulator-udid> <label> --derived-data <build-directory>
```

Recordings and per-frame `*-coverage.json` reports go to `local/diagram-scroll`. The observer locates each row independently, so partially delivered jumps can contain both old and new regions; unresolved rows fail the audit rather than inheriting a global origin. Inspect every encoded video frame as well: logical tile coverage cannot prove Metal/UIKit presentation timing. The command selects display 1 (the Duo's outer display); `--display` selects another active display. `--profile` separately measures synchronous main-thread frame handling, including the terminal renderer. It bypasses display-link coalescing, so its recording is a benchmark, not visual acceptance evidence; the numbers are not device frame rates and exclude asynchronous completion callbacks.

`mosh-resume.py` runs two TLA+ models with TLC. The first checks that suspend, save, kill and restore, run twice with lost, duplicated and reordered packets within small bounds, never reuses an encryption nonce or loses the state needed to apply the server's next update. The second checks that a reconnect racing a suspend never leaves a checkpoint pointing at a server it ended. Before TLC runs, the script executes a probe against the real mosh crate and checks fingerprints of the Rust functions the models describe, so a model can't quietly drift from the code. It needs Java 21 and downloads a checksum-pinned TLC.

`mosh-fragment.py fallback` runs property tests on the real fragment reassembly code: arbitrary bytes never panic, and fragments in any order, duplicated, reassemble to exactly the original. These are sampled checks, not an exhaustive proof. An attempt with Kani timed out.

`external-displays.py` runs a TLA+ model of Screen Host's Built-in Only and All Displays with TLC. It checks that an external display Built-in Only left dark is always in the record file a restarted host reconnects from, through refused switches, a lagging display state, sleep renumbering displays, identical monitors, failed writes and crashes at any point. Like `mosh-resume.py`, it first checks fingerprints of the Swift functions the model describes.

All three checks were seen to fail on deliberate bugs planted in the code and then removed. The details, bounds and assumptions are in [`.omp/skills`](.omp/skills).

`ScreenHostProbe` checks a running host end to end. It only connects through sshd, so forward the host's socket first (`ssh -L /tmp/screen.sock:<home>/.term/screen.sock <mac>`). Then `swift run -c release ScreenHostProbe --socket /tmp/screen.sock --output <folder>` saves a decoded frame of each display. With `--quality` it instead covers both displays with its own full-screen window for about a minute and checks each fixed level's pixel size and bitrate, adaptive stepping down and back up, the pointer's first image and its echo. `--displays off` and `--displays on` switch the external displays as the app's Built-in Only and All Displays do, and print the display list the host reports back. `--displays cycle` watches the built-in display as fold mode does, switches off and on (`--cycles` times, 2 by default), and fails if the built-in display's picture stops after a switch. Screen Host logs each switch, display change and stream start and stop to the unified log under its bundle ID.

## Status

Term is installed and used on an iPhone Duo, and its layouts are checked in the simulator on the Duo's two displays and on a current standard iPhone. A few things are not proven yet:

- There is no App Store or TestFlight build. You build it yourself.
- Roaming between networks is covered by the formal model and the interop tests, not by long field use on cellular.
- Composed input (CJK, dead-key accents) is untested.
- The Screen tab has been used on an iPhone Duo over cellular. Its adaptive quality is measured against a client throttled on the Mac, not on a cellular link.
- Fold mode is used on an iPhone Duo. The quick pinch to every display is covered by unit tests, not yet by a finger on the Duo.
- Built-in Only and All Displays were checked on an M5 Pro MacBook Pro on macOS 27 with one external display: windows moved to the built-in display and back, and the external came back at its old place and resolution. Coming back after the Mac sleeps is untested. Once, on the Duo, fold mode's picture faded to grey after a switch and stayed grey until fold mode closed. The fade it went through is gone, but the fault has not been reproduced on demand, so that fix is unproven; Term's diagnostic log records each switch and the picture's state after it.

## Layout

```
app/                    Swift app (UIKit + Metal), XcodeGen project in project.yml
  Sources/Terminal      renderer, input, gestures, Smart Keys
  Sources/Shell         tabs, hosts, keys, tmux sessions and history, reconnect
  Sources/Menu          floating menu, Sessions overview, tmux tab, swipe HUD
  Sources/Files         SFTP browser, viewers, editor
  Sources/Screen        the Screen tab: gestures, toolbar, video, clipboard, Screen Sharing
  Sources/Fold          fold mode: posture, the picture, the Mac keyboard and trackpad
core/                   Rust workspace
  termcore              C ABI (include/term.h), sessions, tokio runtime, SFTP, SVG rasterizer
  vt                    libghostty-vt wrapper
  mosh                  sans-IO mosh 1.4 client
  ssh                   russh client, mosh bootstrap
  vnc                   sans-IO RFB client (Apple's authentication, ZRLE)
mac/ScreenHost/         Term Screen Host (macOS): capture, HEVC, input, clipboard; ScreenProtocol.swift shared with the app
formal/                 TLA+ models and runners, fragment property tests
integrations/omp/       omp extension that publishes agent state to tmux
integrations/notify/    private push sender, LaunchAgent and systemd user installation
relay/                  Cloudflare Worker, APNs delivery and privacy-safe daily counter
scripts/                ghostty-vt.sh, build-core.sh, install-screen-host.sh
docs/                   README images
```

## Credits

- [Blink Shell](https://blink.sh), the iOS terminal Term takes its look and gestures from.
- [Ghostty](https://github.com/ghostty-org/ghostty) for libghostty-vt (MIT).
- [mosh](https://mosh.org), the protocol and the server Term talks to (GPL-3.0).
- [russh](https://github.com/Eugeny/russh) and [russh-sftp](https://github.com/AspectUnk/russh-sftp) (Apache-2.0).
- [Runestone](https://github.com/simonbs/Runestone) and [TreeSitterLanguages](https://github.com/simonbs/TreeSitterLanguages) for the editor, on [tree-sitter](https://tree-sitter.github.io) (MIT).
- [Pele](https://github.com/obsidianmd/pele) lays out the Mermaid diagrams omp prints, in JavaScriptCore (MIT; license in [`app/Resources/Diagrams`](app/Resources/Diagrams)).
- [resvg](https://github.com/linebender/resvg) rasterizes the diagrams Term draws (Apache-2.0 OR MIT).
- [swift-cmark](https://github.com/swiftlang/swift-cmark) for Markdown (BSD-2-Clause).
- [Hex](https://github.com/anomalyco/hex) for on-device dictation and its cleanup, ported in [`packages/HexDictation`](packages/HexDictation) (MIT, © 2026 Christopher Langton; notices in [`NOTICE.md`](packages/HexDictation/NOTICE.md)), with NVIDIA's [Parakeet TDT 0.6B v2](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v2) (CC BY 4.0) through [FluidAudio](https://github.com/FluidInference/FluidAudio) (Apache-2.0).
- [JetBrains Mono](https://github.com/JetBrains/JetBrainsMono) and [Iosevka](https://github.com/be5invis/Iosevka) as patched by [Nerd Fonts](https://www.nerdfonts.com) (SIL OFL 1.1; licenses in [`app/Resources/Fonts`](app/Resources/Fonts)).
- [iTerm2-Color-Schemes](https://github.com/mbadolato/iTerm2-Color-Schemes) for the terminal themes, in Ghostty's format (MIT; license in [`app/Resources/Themes`](app/Resources/Themes)).

## License

[MIT](LICENSE)
