---
id: 090
title: stopAll kills the pids in the record, and the session's live ones are different ones
labels: [wayfinder:task]
status: open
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
