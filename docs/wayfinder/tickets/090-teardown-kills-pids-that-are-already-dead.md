---
id: 090
title: stopAll kills the pids in the record, and the session's live ones are different ones
labels: [wayfinder:task]
status: closed
assignee: lyh (via Claude)
blocked_by: []
---

## Question

Split out of [089](089-a-live-browser-reads-as-a-stale-session.md), whose
measurement found it and whose rulings deliberately left it alone.

089 measured a session record whose three pids were all dead while the machine
had all three processes:

    session.env, written 2026-10-16 10:45:48     live
    compositor_pid=3769427   (DEAD)              sway    3769428
    vnc_pid=3769472          (DEAD)              wayvnc  3769460
    chrome_pid=3769742       (DEAD)              chrome  3769694

`stopAll` (`NestedSessions.res:426`) SIGTERMs `[session.vncPid,
session.compositorPid]` — the two dead ones — waits for them, and then deletes
the record via `forget` because nothing it named is left. The processes actually
holding the compositor and the VNC port are never signalled, and the record that
would have named them is deleted on the way out.

089's rulings fixed the *reading* half: `sessionAlive` became an observation of
the profile rather than a pid check, so a session in this state no longer reads
as `stale`. The *writing* half — what teardown kills — was scoped out on purpose,
because it rewrites `stopAll`/`waitForExit`/`forget`, which is the path
`passenger stop` guards with a refusal and which the repo treats as destructive.

## What to decide

- **Kill by observation, or by record?** The same `/proc` observation 089 added
  finds the browser; finding the compositor (`sway -c <stateDir>/sway.conf`) and
  the wayvnc (`ctlSocket`, or `wayvnc-<port>.sock` on its command line) is the
  same shape. Whether all three come from one scan or each from its own key is
  the implementation question.
- **What `forget` may delete.** Deleting the record is only safe once nothing it
  describes is still running. Today the deletion is the tell that teardown
  succeeded, not that the machine is actually quiet.
- **Whether the escalation still holds.** `stopAll` escalates to SIGKILL and
  keeps the record when even that fails — the argument being that an unowned
  listener is the worse half of the bug. That argument does not depend on which
  pids the signal went to, but the code that decides "nothing survived" does.

## Not this

Not 089's predicate, which landed and is what makes this reachable at all. Not
"stop Chrome more often" — [076](076-idle-browser-reaper.md) answered that, and 084's
constraint says so.

## Answer

**Kill by observation.** `NestedSessions.processesOf` scans `/proc` for the two
things only this session can be running, both of which the launch puts on a
command line: the generated sway config (`sway -c <stateDir>/sway.conf`) and the
per-port control socket (wayvnc's `-S`). The record's `compositorPid` and
`vncPid` are no longer signalled at all, which also retires a smaller hazard --
a recorded pid the kernel has since recycled is somebody else's process by the
time teardown runs.

**Chrome is deliberately not a key.** It is the compositor's child and the
session script waits on it, so the compositor going takes the browser with it,
whereas `--user-data-dir` is one profile machine-wide and would match a session
that replaced this one.

**`forget` deletes the record only when the scan finds nothing left**, which is
the second half of the bug: the old code unlinked the record as a consequence of
nothing *it had named* being alive, so the processes that mattered became
unowned at exactly the moment they needed a name. The SIGKILL escalation and the
keep-the-record rule are unchanged -- they were right, they were just aimed at
dead pids.

`Launch.sessionConf` moved to `NestedSessions` so the launch and the scan cannot
disagree about the file name; that module already owns `sessionFile`,
`viewerFile` and `ctlSocket`, and `Launch` imports it, so the alternative was a
second spelling.

Limit, stated rather than discovered: on a machine without `/proc` the scan
finds nothing and kills nothing. That is the same limitation `sessionAlive` and
`Reaper.takeDown` already have, because all three are this scan.

Measured: a new case in `test/Sessions_test.res` plants two real children whose
`$0` carries the two keys -- a compositor and a vnc the record does not name --
with a zombie's pid in the record, and asserts teardown kills both and deletes
the record. It fails on the old code, which signalled the zombie and reported
success. The three existing teardown cases now plant their child under
`session.ctlSocket` so that the process the test means is the process the scan
finds.

### What the audit found, and what changed

An adversarial review of the first patch found two measured defects in the scan
it added, and one of them was worse than the bug being fixed:

- **An empty key matched every process on the machine.** `pidsRunning` searched
  the command line for the fragment, and `String.includes("")` is true of
  everything -- so a record with `ctl_socket=` and no value turned teardown into
  SIGTERM and then SIGKILL against every process the user owns. Measured at the
  time: 534 of 536 pids. `pidsRunningAny` now drops empty fragments, and a case
  in `test/Sessions_test.res` pins it.
- **A non-ASCII state directory was invisible to the scan.** `/proc/pid/cmdline`
  is read as `latin1` (a byte-for-byte mapping) while the fragment was a UTF-16
  string, so `文档` could never match. This bug predates the ticket -- it is
  `sessionAlive` and `Reaper.takeDown` too -- but teardown depending on the scan
  made it fatal: nothing found, nothing killed, record deleted. Fixed in
  `Node.latin1Bytes`, with a case that plants a child under a non-ASCII `$0`.
- **`forget` could delete a record a newer session had just written.** The wait
  for a wedged process is up to four seconds, and the first patch deleted the
  record without looking at it again. `forgetIfStillOurs` now leaves a record
  that no longer describes the session being torn down, and a case holds it.
- **Two more were tidied**: `processesOf` scanned /proc twice and then
  O(n^2)-deduplicated itself, and `Launch.sessionConfig` (a template) sat one
  letter from `NestedSessions.sessionConf` (a path) -- now `Launch.swayTemplate`.

Two limits are stated at the code rather than fixed, because each fix costs more
than it buys: the compositor's key is one config path per state directory, so a
session starting *inside* the teardown wait cannot be told apart from the one
being torn down (the invariant is one session per state directory, which
`reapStale` keeps before every start); and a pre-063 `cage` session's compositor
is no longer stopped, since `cage -- <script>` carries no config path to scan
for and restoring it means signalling a recorded pid that may have been recycled.
