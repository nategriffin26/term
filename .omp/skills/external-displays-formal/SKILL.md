---
name: external-displays-formal
description: Use on any change to Screen Host's Built-in only / All displays switch (mac/ScreenHost/Sources/ScreenHost/ExternalDisplays.swift, or Host.start / Host.reconfigure); rerun and maintain the display record model.
---

# Display record

**Promise (`NeverLost`):** every external display that is plugged in and disconnected in software by Built-in only is listed in `~/.term/external-displays.json`, in a form `ExternalDisplays.match` leads back to, so a Screen Host that dies at that moment connects it again on its next start.

**Harm:** the monitor stays dark until a replug or logout, and nothing in Term can bring it back.

## Run

From the repo root:

```sh
python3 formal/external-displays.py
```

Needs Python 3 and Java 21. It fetches TLC 1.8.0 into ignored `local/formal/` (SHA-256 `d15655eeaff4b3f7b3d65c46b838bc0f35d131b2ef4b1e473689b62c98d4726f`, checked every run; `formal/tlc.py`), checks the reviewed function bodies in `formal/external-displays-code.json`, then runs four configurations with TLC, four workers: `safe` (about 80 s, 4.1 million distinct states), then `twins`, `no-identity` and `no-identity-alone` (under 10 s each). Exit 0 means all four hold. Logs and counterexamples: `local/formal/external-displays/<config>.log`. `--scenario <config>` runs one; the two findings below expect exit 12.

Tool: TLA+ with TLC, because the risk is the order of events between the host, the window server, sleep, cables and crashes. Everystate 0.4.6 gives the same verdicts on all six configurations, and the same distinct-state counts on the four that hold (cross-checked when the model was written): `everystate -json -workers 1 -config formal/displays-safe.cfg formal/ExternalDisplays.tla`.

`formal/ExternalDisplays.tla`, `formal/displays-*.cfg`:

| Config | Displays | Expected |
| --- | --- | --- |
| `safe` | two distinct monitors; refused switches, lagging `Slot.active`, renumbering of any display at wake, failed writes, crashes and restarts at any point, lid, unplug and replug | holds |
| `twins` | two monitors with the same vendor, model and serial, otherwise as `safe` | holds |
| `no-identity` | monitor B reports no identity (all zero), and the slot list holds three empty slots that report the same (as on an M5 Pro); macOS renumbers only lit displays | holds |
| `no-identity-alone` | as above with no empty slots, so B's identity is on one slot | holds |
| `no-identity-renumbered` | as above, but macOS renumbers B while it is dark | finding: violated |
| `mid-run` | a replug or wake lands between reading the slots and `server.enable` within one main-queue run | finding: violated |

Bounds and assumptions:
- Two external displays, three display IDs, the built-in display as one lit flag. Requests, crashes, restarts, wakes, lid changes and replugs are unbounded in number.
- Safety only, no fairness. `CHECK_DEADLOCK FALSE`.
- Everything in `ExternalDisplays` runs on the main queue, so one action is one main-queue run, split where it calls the window server (`pc`). `settle`'s first check runs inside the caller's run; any later check may be the last.
- `server.enable` changes the configuration when called (on an M5 Pro the window server's log shows it applied within 20 ms of the call); with `Refuse` any display may be left as it was. With `Lag`, `Slot.active` catches up later (`Settle`), except that **connect's last check (5 s after its enable) reads the configuration as it is** (`ConnectLast` requires `CaughtUp`). In Screen Host's log a disconnected display reads dark within 50 ms. Without this assumption no reading of `Slot.active` can tell a display that came back from one that has not gone dark yet.
- A command still taking effect (as `ExternalDisplaySwitchTests`' stand-in window server applies them a moment later, and as a crash can leave one) is modelled as a configuration already changed whose `Slot.active` has not caught up. Commands apply in order, so both end the same way; the model sees a loss at the call, not later. A command still pending at connect's last check is outside the model, like lag past it.
- Left out: places, resolutions and `restore`; the built-in display's saved entry; the window server not answering (`slots()` nil: every such path keeps the record); a record file that fails to decode; two hosts at once; messages to the phone; Intel Macs (`server` nil).

## Findings (not fixed)

- `no-identity-renumbered`: a monitor that reports vendor, model and serial all zero is found only under its old ID, because the empty slots macOS keeps report the same zero identity. If a sleep renumbers it while Built-in only holds it dark, the record no longer leads to it. Needs a stable identifier macOS does not expose here.
- `mid-run`: a replug plus a renumbering wake landing between `disconnect` reading the slots and calling `server.enable` in the same run (microseconds) can disconnect a display the record does not list.

## Code correspondence

Last reviewed at **`4ef78a2`**. `formal/external-displays-code.json` holds SHA-256 fingerprints of the covered function bodies; the runner refuses to run while any differs.

| Model | Code |
| --- | --- |
| `Match`, `Key`, `Fill` | `ExternalDisplays.match`, `slot(for:in:)` |
| `Ambiguous` | `ExternalDisplays.ambiguous` |
| `Numbering`, `startNumbering`, `Unsteady` | `numbering`; `connect`'s `numbering` and `steady` |
| `Dark` | `dark` over `server.slots()` |
| `RequestDisconnect` | `Host.receive(.externalDisplays)` → `request` → `disconnect` up to `guard write(next)`, `record = next`, `changing = true` |
| `DisconnectEnable` | `disconnect`: `server.enable(targets, false)`, `settle` started |
| `DisconnectSettle` | `disconnect`'s `settle` (re-matched by identity) and closure: `stayed`, `dark`, `connect()` or `publish()` |
| `RequestConnect`, `ConnectGo` | `request(connected: true)` → `connect`: `found`, `seenDark`, `numbering`, `changing = true`, `server.enable(found, true)` |
| `ConnectCheck` | `connect`'s settle check before the last: re-match, `seenDark`, `steady`, `back`; all back runs the closure |
| `ConnectLast` | the last check (`last == true`): back = matched and lit |
| `ConnectDone` | `connect`'s closure: `missing`, `restore`, `record = kept`, `_ = write(kept)` |
| `PlaceSettle` | `connect`'s second `settle` (`misplaced`), ending with `changing = false` |
| `DisplaysChanged` | `Host.reconfigure` → `displaysChanged` |
| `Woke`, `WokeEnable` | `Host.start`'s didWake observer → `woke`: built-in dark → `connect`; ambiguous → `publish`; else re-match, rewrite IDs, `write`, `server.enable(returned, false)` |
| `Start` | `Host.start`: `ExternalDisplays.init` reads the file, `externals.connect()` |
| `Crash` | the host process dying at any point |
| `Enable` | `WindowServer.skyLight.enable`: `SLSConfigureDisplayEnabled` per ID, `.forSession` |
| `WriteFile` | `write`: atomic write or `removeItem`, may fail |
| `Plug`, `Unplug`, `Settle`, `Lid`, `Wake` | cables, `Slot.active` catching up, the lid, sleep and wake |
| `plugged`, `idOf`, `swOff`, `active` | `WindowServer.slots()`: `Slot.id`, `Slot.active`; `swOff` is the session configuration |
| `disk`, `mem`, `changing` | the record file, `record`, `changing` |
| `waitStart`, `seenDark` | `connect`'s `found` (with start IDs) and `seenDark` |

## Telling a bug from a model error

Replay the counterexample against the code step by step. A step the code cannot take (an action doing more than one main-queue run does, a read the code does not make) is a model error: fix the model and say what was wrong. Every step possible is a bug: name the commit that introduced it and give it a Swift test in `mac/ScreenHost/Tests/ScreenHostTests/ExternalDisplaysTests.swift` (`ExternalDisplaySwitchTests` has a stand-in window server with delayed switches and refusals).

## After a change to covered code

The runner lists the changed functions. Read each change against the table above, update the model from the code (never to make it pass), rerun, and only then run `python3 formal/external-displays.py --record-reviewed-code` and move the commit above forward.

## Proof the check can fail

At the commit above, the scratch change that made `connect` count a display back on its first lit read (`found[index] != nil && now[index]?.active == true`) was caught three ways: the runner refused with `ExternalDisplays.swift:connect` changed; `testADisplayThatStillReadsLitIsNotCountedBack` failed; and the model with the same change (`back == {s \in found : m[s] # NoDisplay /\ active[m[s]]}` in `ConnectCheck`) violated `NeverLost` in six states under `safe`: Built-in only, its disable lagging past the 5 s wait, a reconnect the window server refused, the stale lit read taken as back, the record deleted. The scratch change was then removed and the check passed again.
