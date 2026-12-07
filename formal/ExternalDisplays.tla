--------------------------- MODULE ExternalDisplays ---------------------------
(***************************************************************************)
(* Term Screen Host's Built-in only / All displays switch:                 *)
(*   mac/ScreenHost/Sources/ScreenHost/ExternalDisplays.swift (ED below)   *)
(*   mac/ScreenHost/Sources/ScreenHost/Host.swift                          *)
(*                                                                         *)
(* Everything in ExternalDisplays runs on the main queue (the socket read  *)
(* source, the notification observers and settle's asyncAfter all use     *)
(* .main), so one host action is at most one synchronous main-queue run.  *)
(* A run that both writes the record file and calls the window server is  *)
(* split at that call (`pc`): the window server, the person at the desk   *)
(* and a crash do not wait for the main queue.                            *)
(*                                                                         *)
(* NeverLost: every external display that is plugged in and disconnected  *)
(* in software is listed in the record file on disk, in a form ED.match   *)
(* leads back to it, so a host that dies at that point connects it again  *)
(* when it next starts.                                                   *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
  DispA, DispB,   \* two external displays
  NoDisplay,      \* ED.match found no slot for a saved display
  IDs,            \* CGDirectDisplayIDs the window server can hand out
  Twins,          \* both displays report the same Identity (vendor, model, serial)
  NoIdentity,     \* identities that name nothing (all zero, as empty slots report): never matched by identity
  EmptySlots,     \* how many empty slots the slot list also holds; they report the all-zero identity
  Refuse,         \* the window server may leave a display as it was on SLSConfigureDisplayEnabled
  Lag,            \* Slot.active may still report the old state after the configuration changed
  Renumber,       \* which displays may come back from sleep under another ID:
                  \*   "never", "lit" (only ones lit after the wake), "any" (disconnected ones too)
  WriteMayFail,   \* ED.write may fail (disk full, permissions): connect and woke ignore the result
  IdsChangeMidRun \* a replug or wake may land between two statements of one main-queue run

Ext == {DispA, DispB}
\* ED.Identity of each display.
Ident == [d \in Ext |-> IF d = DispA \/ Twins THEN "X" ELSE "Y"]
Idents == {Ident[d] : d \in Ext}
\* ED.Saved, without place and mode (they decide nothing about the property).
Saved == [id : IDs, ident : Idents]

VARIABLES
  \* The world: the window server's state lives for the login session, not the host.
  plugged,       \* the display's cable is in
  idOf,          \* its CGDirectDisplayID (meaningful while plugged)
  swOff,         \* disconnected in software (SLSConfigureDisplayEnabled false) for the session
  active,        \* what Slot.active (CGDisplayIsActive) reports
  lit,           \* the built-in display is active (lid open)
  disk,          \* ~/.term/external-displays.json: Record.gone; {} = no file
  \* The host process (Host + ExternalDisplays); lost when it dies.
  up,            \* Term Screen Host is running
  mem,           \* ED.record?.gone; {} = nil
  changing,      \* ED.changing
  pc,            \* where the current main-queue run is: "idle", "discEnable", "wokeEnable", "check"
  pcIds,         \* the IDs that run is about to pass to server.enable(_, false)
  wait,          \* the pending settle: "none", "disc", "conn", "place"
  waitStart,     \* connect's `found`: pairs <<saved, ID at the start>>
  seenDark,      \* connect's `seenDark`: saved displays seen dark during this wait
  startNumbering,\* connect's `numbering`: which identity held each ID at the start
  wokePending    \* Host.start's didWake observer has queued woke() (asyncAfter 2 s)

world == <<plugged, idOf, swOff, active, lit>>
host == <<up, mem, changing, pc, pcIds, wait, waitStart, seenDark, startNumbering, wokePending>>
vars == <<world, disk, host>>

-----------------------------------------------------------------------------
(* Reading the window server.                                              *)

\* What the configuration makes the display show once it settles.
Shows(d, sw) == plugged[d] /\ ~sw[d]

\* Slot.active has caught up with the configuration for every display.
CaughtUp == \A d \in Ext : active[d] = Shows(d, swOff)

\* What each display shows, whatever Slot.active reports yet.
Truth == [d \in Ext |-> Shows(d, swOff)]

\* ED.dark over server.slots(): no lit display a person can see (the built-in is `lit`).
Dark == ~lit /\ \A d \in Ext : ~active[d]

\* ED.numbering: which identity holds each ID.
Numbering == {<<idOf[d], Ident[d]>> : d \in {e \in Ext : plugged[e]}}
\* A numbering no plugged displays have: connect is no longer steady.
Unsteady == {<<0, "none">>}

\* ED.match's order among a saved display's candidates: dark first, then the
\* one under its old ID, then the lowest ID (IDs are below 10). `act` is
\* what the slots report as active.
Key(d, s, act) == (IF act[d] THEN 100 ELSE 0) + (IF idOf[d] = s.id THEN 0 ELSE 10) + idOf[d]

\* ED.match: each saved display's slot, one slot per display, taken in order
\* of saved ID: the first by Key among the unclaimed plugged displays with its
\* identity; for an identity that names nothing, only the one under its old ID.
RECURSIVE Fill(_, _, _)
Fill(m, pending, act) ==
  IF pending = {} THEN m
  ELSE LET s == CHOOSE x \in pending : \A y \in pending : x.id <= y.id
           claimed == {m[x] : x \in DOMAIN m} \ {NoDisplay}
           candidates == {d \in Ext \ claimed : plugged[d] /\ Ident[d] = s.ident
                                              /\ (s.ident \in NoIdentity => idOf[d] = s.id)}
           pick == IF candidates = {} THEN NoDisplay
                   ELSE CHOOSE d \in candidates : \A e \in candidates : Key(d, s, act) <= Key(e, s, act)
       IN Fill([m EXCEPT ![s] = pick], pending \ {s}, act)

Match(rec, act) == Fill([s \in rec |-> NoDisplay], rec, act)

\* ED.ambiguous: two saved displays share an identity, or a saved identity is
\* on two slots: two plugged displays, or a nameless display and an empty slot.
Ambiguous(rec) ==
  \/ \E s, t \in rec : s # t /\ s.ident = t.ident
  \/ \E s \in rec : Cardinality({d \in Ext : plugged[d] /\ Ident[d] = s.ident})
                     + (IF s.ident \in NoIdentity THEN EmptySlots ELSE 0) > 1

SavedOf(d) == [id |-> idOf[d], ident |-> Ident[d]]

-----------------------------------------------------------------------------
(* Effects on the world.                                                   *)

\* WindowServer.skyLight.enable(ids, enabled): one CGBeginDisplayConfiguration,
\* SLSConfigureDisplayEnabled per ID (errors ignored), CGCompleteDisplayConfiguration
\* (.forSession). The configuration takes effect for the login session; with
\* Refuse, any display may be left as it was; with Lag, Slot.active catches
\* up later (Settle below).
Enable(ids, enabled) ==
  \E refused \in (IF Refuse THEN SUBSET Ext ELSE {{}}) :
    LET sw == [d \in Ext |-> IF plugged[d] /\ idOf[d] \in ids /\ d \notin refused
                               THEN ~enabled ELSE swOff[d]]
    IN /\ swOff' = sw
       /\ active' = IF Lag THEN active ELSE [d \in Ext |-> Shows(d, sw)]

\* ED.write(record): atomic write, or removeItem for nil; may fail.
WriteFile(x) == IF WriteMayFail THEN disk' \in {x, disk} ELSE disk' = x

-----------------------------------------------------------------------------
(* The host. Each action is one main-queue run, or the part of one after   *)
(* a window-server call.                                                   *)

HostIdle == up /\ pc = "idle"

\* ED.connect() past `guard !changing, let record`: read server.slots(),
\* found = match(record.gone) (unplugged ones drop out), seenDark = the found
\* ones reading dark, numbering, changing = true, server.enable(found, true);
\* settle's first check follows in the same run.
ConnectGo(rec) ==
  LET m == Match(rec, active)
      found == {s \in rec : m[s] # NoDisplay}
  IN /\ changing' = TRUE
     /\ Enable({idOf[m[s]] : s \in found}, TRUE)
     /\ wait' = "conn"
     /\ waitStart' = {<<s, idOf[m[s]]>> : s \in found}
     /\ seenDark' = {s \in found : ~active[m[s]]}
     /\ startNumbering' = Numbering
     /\ pc' = "check"

\* Host.receive(.externalDisplays) -> ED.request(connected: true) -> connect().
\* The phone (ScreenSession.setExternalDisplays) may send at any time here:
\* its guard only narrows what the host sees.
RequestConnect ==
  /\ HostIdle /\ ~changing /\ mem # {}
  /\ ConnectGo(mem)
  /\ UNCHANGED <<plugged, idOf, lit, disk, up, mem, pcIds, wokePending>>

\* ED.request(connected: false) -> disconnect(), up to and including
\* `guard write(next)`: targets = disconnectable(slots) (built-in lit, external,
\* active), record = next, changing = true. A failed write returns with
\* nothing changed (a step that changes nothing is not modelled).
RequestDisconnect ==
  /\ HostIdle /\ ~changing /\ mem = {}
  /\ lit
  /\ LET targets == {d \in Ext : active[d]}
         next == {SavedOf(d) : d \in targets}
     IN /\ targets # {}
        /\ disk' = next
        /\ mem' = next
        /\ changing' = TRUE
        /\ pc' = "discEnable"
        /\ pcIds' = {idOf[d] : d \in targets}
  /\ UNCHANGED <<world, up, wait, waitStart, seenDark, startNumbering, wokePending>>

\* ED.disconnect(), rest of the run: server.enable(targets, false); settle's
\* first check follows.
DisconnectEnable ==
  /\ up /\ pc = "discEnable"
  /\ Enable(pcIds, FALSE)
  /\ wait' = "disc"
  /\ pcIds' = {}
  /\ pc' = "check"
  /\ UNCHANGED <<plugged, idOf, lit, disk, up, mem, changing, waitStart, seenDark, startNumbering, wokePending>>

\* ED.settle for disconnect: until match(next.gone) finds every one dark or
\* gone, 25 tries. pc = "check" is the first check, inside the caller's run;
\* later checks are runs of their own and may be the last (tries == 0), which
\* goes on either way. Then the closure: changing = false; if one is matched
\* and lit (stayed) or the slots are dark, connect() in the same run, else
\* publish().
DisconnectSettle ==
  /\ up /\ wait = "disc" /\ pc \in {"check", "idle"}
  /\ LET m == Match(mem, active)
         stayed == \E s \in mem : m[s] # NoDisplay /\ active[m[s]]
     IN \/ /\ stayed /\ pc = "check"
           /\ pc' = "idle"
           /\ UNCHANGED <<world, disk, up, mem, changing, pcIds, wait, waitStart, seenDark, startNumbering, wokePending>>
        \/ /\ ~stayed \/ pc = "idle"
           /\ IF stayed \/ Dark
                THEN /\ ConnectGo(mem)
                     /\ UNCHANGED <<plugged, idOf, lit, disk, up, mem, pcIds, wokePending>>
                ELSE /\ changing' = FALSE
                     /\ wait' = "none"
                     /\ pc' = "idle"
                     /\ UNCHANGED <<world, disk, up, mem, pcIds, waitStart, seenDark, startNumbering, wokePending>>

\* connect()'s closure, once its settle ends: missing = found not back, kept
\* under the ID matched now (or the one at the start); server.restore (places
\* only); record = kept and `_ = write(kept)`; then the placement settle.
ConnectDone(back, m) ==
  LET kept == {[p[1] EXCEPT !.id = IF m[p[1]] # NoDisplay THEN idOf[m[p[1]]] ELSE p[2]] :
                 p \in {q \in waitStart : q[1] \notin back}}
  IN /\ mem' = kept
     /\ WriteFile(kept)
     /\ wait' = "place"
     /\ waitStart' = {}
     /\ seenDark' = {}
     /\ startNumbering' = {}
     /\ pc' = "idle"
     /\ UNCHANGED <<world, up, changing, pcIds, wokePending>>

\* ED.settle for connect, a check that is not the last: match(record.gone)
\* again, add the ones reading dark to seenDark; a found one is back when it
\* reads lit and was seen dark while every check so far found the numbering
\* as at the start and the match not ambiguous (connect's `steady`, kept
\* here as startNumbering, set to Unsteady for good once it fails). All
\* back: the closure runs.
ConnectCheck ==
  /\ up /\ wait = "conn" /\ pc \in {"check", "idle"}
  /\ LET m == Match(mem, active)
         found == {p[1] : p \in waitStart}
         seen == seenDark \cup {s \in found : m[s] # NoDisplay /\ ~active[m[s]]}
         steady == ~Ambiguous(mem) /\ Numbering = startNumbering
         back == {s \in found : m[s] # NoDisplay /\ active[m[s]] /\ steady /\ s \in seen}
     IN IF back = found
          THEN ConnectDone(back, m)
          ELSE /\ seenDark' = seen
               /\ startNumbering' = IF steady THEN startNumbering ELSE Unsteady
               /\ pc' = "idle"
               /\ UNCHANGED <<world, disk, up, mem, changing, pcIds, wait, waitStart, wokePending>>

\* ED.settle for connect, the last check (tries == 0), 5 s after the enable:
\* a found one is back when it reads lit. Assumption: Slot.active has caught
\* up with the configuration by then (it trails by milliseconds, not seconds).
ConnectLast ==
  /\ up /\ wait = "conn" /\ pc = "idle"
  /\ Lag => CaughtUp
  /\ LET m == Match(mem, active)
         back == {p[1] : p \in {q \in waitStart : m[q[1]] # NoDisplay /\ active[m[q[1]]]}}
     IN ConnectDone(back, m)

\* ED.connect()'s second settle (misplaced, 10 tries): it ends with
\* changing = false whatever the places are.
PlaceSettle ==
  /\ HostIdle /\ wait = "place"
  /\ changing' = FALSE
  /\ wait' = "none"
  /\ UNCHANGED <<world, disk, up, mem, pcIds, pc, waitStart, seenDark, startNumbering, wokePending>>

\* Host.reconfigure (didChangeScreenParametersNotification) -> ED.displaysChanged():
\* connect() when there is a record, nothing is changing and the slots are dark.
\* macOS may post the notification at any time.
DisplaysChanged ==
  /\ HostIdle /\ mem # {} /\ ~changing /\ Dark
  /\ ConnectGo(mem)
  /\ UNCHANGED <<plugged, idOf, lit, disk, up, mem, pcIds, wokePending>>

\* ED.woke() up to `_ = write(record)`: without a record, or while changing,
\* only publish(); with the built-in dark, connect(); with an ambiguous match
\* (identical monitors), only publish(); otherwise follow each gone display to
\* its slot through match (new ID), collect the ones lit again, record =
\* record, write it.
Woke ==
  /\ HostIdle /\ wokePending
  /\ wokePending' = FALSE
  /\ IF mem = {} \/ changing \/ (lit /\ Ambiguous(mem))
       THEN UNCHANGED <<world, disk, up, mem, changing, pc, pcIds, wait, waitStart, seenDark, startNumbering>>
     ELSE IF ~lit
       THEN /\ ConnectGo(mem)
            /\ UNCHANGED <<plugged, idOf, lit, disk, up, mem, pcIds>>
     ELSE LET m == Match(mem, active)
              next == {IF m[s] # NoDisplay THEN [s EXCEPT !.id = idOf[m[s]]] ELSE s : s \in mem}
              returned == {idOf[m[s]] : s \in {x \in mem : m[x] # NoDisplay /\ active[m[x]]}}
          IN /\ mem' = next
             /\ WriteFile(next)
             /\ pc' = "wokeEnable"
             /\ pcIds' = returned
             /\ UNCHANGED <<world, up, changing, wait, waitStart, seenDark, startNumbering>>

\* ED.woke(), rest of the run: server.enable(returned, false) when not empty;
\* publish(). No settle and no changing.
WokeEnable ==
  /\ up /\ pc = "wokeEnable"
  /\ Enable(pcIds, FALSE)
  /\ pc' = "idle"
  /\ pcIds' = {}
  /\ UNCHANGED <<plugged, idOf, lit, disk, up, mem, changing, wait, waitStart, seenDark, startNumbering, wokePending>>

\* The host dies at any point (crash, quit, reinstall): its memory and
\* queued work go; the window server's configuration and the file stay.
Crash ==
  /\ up
  /\ up' = FALSE
  /\ mem' = {}
  /\ changing' = FALSE
  /\ pc' = "idle"
  /\ pcIds' = {}
  /\ wait' = "none"
  /\ waitStart' = {}
  /\ seenDark' = {}
  /\ startNumbering' = {}
  /\ wokePending' = FALSE
  /\ UNCHANGED <<world, disk>>

\* main.swift -> Host.start(): ED.init decodes the record file, then
\* externals.connect() (which returns at once without a record).
Start ==
  /\ ~up
  /\ up' = TRUE
  /\ mem' = disk
  /\ IF disk # {}
       THEN ConnectGo(disk)
       ELSE UNCHANGED <<swOff, active, changing, pc, wait, waitStart, seenDark, startNumbering>>
  /\ UNCHANGED <<plugged, idOf, lit, disk, pcIds, wokePending>>

-----------------------------------------------------------------------------
(* The world.                                                              *)

PluggedIds == {idOf[e] : e \in {x \in Ext : plugged[x]}}

\* No main-queue run is part way through: a run that read the slots has not
\* yet made its window-server call or its first settle check. Without
\* IdsChangeMidRun, a replug or a wake waits for that run to end.
BetweenRuns == IdsChangeMidRun \/ pc = "idle"

\* The cable comes out: the display leaves the list, and with it its software state.
Unplug(d) ==
  /\ plugged[d]
  /\ plugged' = [plugged EXCEPT ![d] = FALSE]
  /\ swOff' = [swOff EXCEPT ![d] = FALSE]
  /\ active' = [active EXCEPT ![d] = FALSE]
  /\ UNCHANGED <<idOf, lit, disk, host>>

\* The cable goes in: a fresh connection, lit, under any free ID.
Plug(d) ==
  /\ BetweenRuns
  /\ ~plugged[d]
  /\ \E i \in IDs \ PluggedIds : idOf' = [idOf EXCEPT ![d] = i]
  /\ plugged' = [plugged EXCEPT ![d] = TRUE]
  /\ swOff' = [swOff EXCEPT ![d] = FALSE]
  /\ active' = [active EXCEPT ![d] = ~Lag]
  /\ UNCHANGED <<lit, disk, host>>

\* Slot.active catches up with the configuration.
Settle(d) ==
  /\ Lag
  /\ active[d] # Shows(d, swOff)
  /\ active' = [active EXCEPT ![d] = Shows(d, swOff)]
  /\ UNCHANGED <<plugged, idOf, swOff, lit, disk, host>>

\* The lid closes or opens: the built-in display goes dark or lights.
Lid ==
  /\ lit' = ~lit
  /\ UNCHANGED <<plugged, idOf, swOff, active, disk, host>>

\* Sleep and wake: macOS may connect disconnected displays again by itself,
\* and (per Renumber) give displays other IDs. The host's didWake observer
\* queues woke().
Wake ==
  /\ BetweenRuns
  /\ \E back \in SUBSET {d \in Ext : plugged[d] /\ swOff[d]} :
       LET sw == [d \in Ext |-> IF d \in back THEN FALSE ELSE swOff[d]]
           movable == {d \in Ext : plugged[d] /\ (Renumber = "any" \/ (Renumber = "lit" /\ ~sw[d]))}
       IN \E ids \in {f \in [Ext -> IDs] :
                        /\ \A d \in Ext \ movable : f[d] = idOf[d]
                        /\ \A d, e \in Ext : d # e /\ plugged[d] /\ plugged[e] => f[d] # f[e]} :
            /\ swOff' = sw
            /\ idOf' = ids
            /\ active' = IF Lag THEN active ELSE [d \in Ext |-> Shows(d, sw)]
  /\ wokePending' = up
  /\ UNCHANGED <<plugged, lit, disk, up, mem, changing, pc, pcIds, wait, waitStart, seenDark, startNumbering>>

-----------------------------------------------------------------------------

Init ==
  /\ plugged = [d \in Ext |-> TRUE]
  /\ idOf = [d \in Ext |-> IF d = DispA THEN 1 ELSE 2]
  /\ swOff = [d \in Ext |-> FALSE]
  /\ active = [d \in Ext |-> TRUE]
  /\ lit = TRUE
  /\ disk = {}
  /\ up = TRUE
  /\ mem = {}
  /\ changing = FALSE
  /\ pc = "idle"
  /\ pcIds = {}
  /\ wait = "none"
  /\ waitStart = {}
  /\ seenDark = {}
  /\ startNumbering = {}
  /\ wokePending = FALSE

Next ==
  \/ RequestConnect \/ RequestDisconnect \/ DisconnectEnable
  \/ DisconnectSettle \/ ConnectCheck \/ ConnectLast \/ PlaceSettle
  \/ DisplaysChanged \/ Woke \/ WokeEnable
  \/ Crash \/ Start
  \/ \E d \in Ext : Unplug(d) \/ Plug(d) \/ Settle(d)
  \/ Lid \/ Wake

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------

TypeOK ==
  /\ plugged \in [Ext -> BOOLEAN]
  /\ idOf \in [Ext -> IDs]
  /\ swOff \in [Ext -> BOOLEAN]
  /\ active \in [Ext -> BOOLEAN]
  /\ \A d \in Ext : active[d] => plugged[d]
  /\ \A d \in Ext : swOff[d] => plugged[d]
  /\ lit \in BOOLEAN
  /\ disk \in SUBSET Saved
  /\ up \in BOOLEAN
  /\ mem \in SUBSET Saved
  /\ changing \in BOOLEAN
  /\ pc \in {"idle", "discEnable", "wokeEnable", "check"}
  /\ pcIds \in SUBSET IDs
  /\ wait \in {"none", "disc", "conn", "place"}
  /\ waitStart \in SUBSET (Saved \X IDs)
  /\ seenDark \in SUBSET Saved
  /\ startNumbering \in (SUBSET (IDs \X Idents)) \cup {Unsteady}
  /\ wokePending \in BOOLEAN
  /\ (pc = "check") => wait \in {"disc", "conn"}

\* The promise: an external display Built-in only disconnected is never lost.
NeverLost ==
  \A d \in Ext : (plugged[d] /\ swOff[d]) => \E s \in disk : Match(disk, Truth)[s] = d

=============================================================================
