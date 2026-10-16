---
id: 089
title: A live browser reads as a stale session, so showBrowser reports NO_PRESENTER with the wrong cause
labels: [wayfinder:task]
status: closed
assignee: lyh (via Claude)
blocked_by: []
---

## Rulings — recorded 2026-10-16, before the work started

Both decisions below are settled. Implement them; do not re-open them, and do
not invent a third one. Anything that still looks undecided when you get there
is a question to stop on, not to answer.

**1. Liveness is an observation of the profile, not a number in a file.**
`NestedSessions.sessionAlive` (`:126`) stops being
`isAlive(session.chromePid)` and becomes a `/proc` scan for a process whose
command line holds `Config.profileDir()` — `pidsRunning` (`:367`) already does
exactly this and is already in the file. `chromePid` stays, demoted to a hint:
`requireVnc`'s coredump attribution and error detail still name it, and so does
`stopAll`'s teardown.

The rejected alternative was `isListening(cdpHost, cdpPort)`: constant-time, but
it answers "something is listening on 9222", which is not the same question as
"our browser is up", and it makes the predicate async where `live()` is sync at
six call sites today (`Main.res:552`, `Present.res:68,93,229,287`,
`NestedSessions.res:459`).

Two things to check rather than assume: that the session script passes exactly
`Config.profileDir()` in `--user-data-dir=` (the 089 repro shows that spelling,
but the scanner matches a substring of the real argv), and that no other process
the tool starts carries the same fragment — the viewer window runs on
`Config.viewerProfile()`, which is a *different* directory, so this should be
free. Say so in a test rather than in a comment.

**2. Scope is the reading half only.** Where `stopAll` SIGTERMs
`[vncPid, compositorPid]` (`:426`) while the live sway and wayvnc are different
processes, that is filed as [090](090-teardown-kills-pids-that-are-already-dead.md)
and **not touched here**. `forget`, `waitForExit` and the SIGKILL escalation stay
as they are.

## What the rulings make true, and must be tested

- **`session` reads `live` in the reproduced state** — a record whose pids are
  all dead while a process holds the profile.
- **`vnc` reports `dead`, not `none`.** `Present.vncProbe` (`:92`) bases `Absent`
  on there being no *readable record* (`NestedSessions.current()` is `None`),
  and `Dead` on a readable record whose endpoint is not listening. `none` then
  means what [086](086-live-session-with-no-vnc-behind-it.md)'s Answer says it
  means — no nested session at all — instead of asserting that about a machine
  that has one.
- **`VNC_NOT_SERVING` wins over `NO_PRESENTER`.** In `window.present`
  (`Present.res:228`) `requireVnc()` already runs before the
  `live->Option.isNone` branch at `:229`, but it could only ever *throw* on
  `Dead`, which the old predicate made unreachable for a record whose browser
  pid had gone — so on this path it never ran and the caller got NO_PRESENTER
  with a false cause. Nothing needs reordering; what is needed is a test that
  asserts the code, because the ordering has never once been exercised.

## Question

A session whose browser is alive and being used is classified `stale`, because
liveness is decided by a pid read out of `session.env` — and that pid is not the
browser's. Everything downstream follows from that one predicate:

    let sessionAlive = session => isAlive(session.chromePid)   // NestedSessions.res:126
    let live = () => current()->Option.filter(sessionAlive)    // NestedSessions.res:193

- `browserStatus.session` reads `"stale"` (`Main.res:552`)
- `browserStatus.vnc` reads `none` — which 086 defined as *a configuration with
  no nested session at all*, and this machine has one
- `Present.select()` finds no available `window` presenter, falls through to
  `none`, and `Present.res:242` raises `NO_PRESENTER` — message: "no live
  browser session" — **before `requireVnc()` runs**

That last line is the cost. 086 built `VNC_NOT_SERVING` so that a handoff with
no VNC behind it would name the endpoint, the recorded wayvnc pid, the core
file and `session.log`. On this path it never runs. The caller is told the
browser session is gone — which is false — and the one remedy that message
suggests, starting a fresh browser, cannot help.

This is not 086 (the silence around a missing VNC) and not 087 (the PATH that
picks a wayvnc that segfaults on connect). Both can be true, both can be fixed,
and this still happens.

## Repro

On this machine, 2026-10-15, with a session up and serving `script` calls:

    $ . ~/.local/share/passenger/session.env
    $ echo $chrome_pid                       # 3666626
    $ ps -p $chrome_pid                      # (nothing) -> DEAD
    $ pgrep -af 'user-data-dir=/home/lyh/.local/share/passenger/chrome-profile'
    3666594 /opt/google/chrome/chrome --ozone-platform=wayland \
            --remote-debugging-port=9222 --user-data-dir=.../chrome-profile

    $ ps -p $compositor_pid                  # 3666314 -> DEAD
    $ pgrep -a sway
    3666313 sway -c /home/lyh/.local/share/passenger/sway.conf

`passenger_script` kept working throughout — Playwright attaches to the CDP port
and never consults this record. So the browser is live by every measure except
the one the tool uses:

    showBrowser    -> NO_PRESENTER, "no live browser session"
    browserStatus  -> daemon: up, session: stale, vnc: none, viewer: down,
                      tabs: 6 open, screenClaims: 1

### The same machine, a fresh session (measured the same day)

After the browser was killed and started again by hand, every field the broken
state had wrong reads right:

    . ~/.local/share/passenger/session.env
    ps -p $compositor_pid   # 3674468 sway -c .../sway.conf
    ps -p $chrome_pid       # 3674625 /opt/google/chrome/chrome --ozone-platform=wayland \
                            #   --remote-debugging-port=9222 --user-data-dir=.../chrome-profile
    ps -p $vnc_pid          # 3674485 wayvnc --render-cursor --websocket -o HEADLESS-1 ...

    showBrowser    -> opened google-chrome-stable on http://127.0.0.1:6080/?ws=127.0.0.1:5900
    browserStatus  -> session: live, vnc: serving 127.0.0.1:5900, viewer: up

**The record is written correctly.** All three pids name live processes at
session start, and the recorded `chromePid` *is* the browser's own main process
(`/opt/google/chrome/chrome` -- which is the pid the wrapper's `exec` preserved,
not an intermediate). The divergence happens **later in the session's life**, on
a record nothing rewrites.

That is also why "record the right pid" cannot be the fix, and the fresh
measurement is what settles it: the pid that is right at write time is the very
one that goes stale.

`screenClaims: 1` appears in *both* states -- including with `daemon: down`
before anything had been started -- and it survived a full kill and restart of
 the browser. It is not in memory: `lanes.db` has a `screen_claims` table, so a
leaked claim is durable. [079](079-a-forgotten-lane-cannot-be-reclaimed.md) may
already carry that half; it is listed here because both states reported it.

## What has not been established

**What replaces the browser process, and when.** Not the launcher: on this
machine `/usr/bin/google-chrome-stable` ends in

    exec /opt/google/chrome/google-chrome $CHROME_USER_FLAGS "$@"

so an exec does not change the pid -- and the fresh-session measurement above
confirms it, since the recorded `chromePid` *is* `/opt/google/chrome/chrome`.
Chrome relaunching itself mid-session was the shape that fitted, and **it was
tested and did not happen.** A poll watched `session.env`'s `chromePid` for a
full hour on a healthy session -- 21:59:50 to 23:00 -- and the pid never died:
`session: live`, `vnc: serving 127.0.0.1:5900` throughout. So this is **not
decay**. A session left alone does not go stale, and whatever produces the
broken state is an event.

**Reproduced, and this time measured.** The shape came back the same evening,
after the browser idle-stopped and a `script` call started a fresh one:

    session.env, written 2026-10-16 10:45:48     live
    compositor_pid=3769427   (DEAD)              sway    3769428
    vnc_pid=3769472          (DEAD)              wayvnc  3769460
    chrome_pid=3769742       (DEAD)              chrome  3769694

    browserStatus -> daemon: up, session: stale, vnc: none, tabs: 3 open
    showBrowser   -> NO_PRESENTER
    ss -ltnp      -> wayvnc bound on 127.0.0.1:5900

Three things this settles that the first sighting could not:

- **`vnc: none` is wrong on its own terms.** 086 fixed `none` as "a
  configuration with no nested session at all", and here there is a nested
  session with a wayvnc **bound on 5900** -- `ss` says so while the field says
  none. That does not depend on how `session` is judged, and it is the half of
  this worth fixing first.
- **The record is never repaired.** `session.log`'s first line names the same
  dead compositor as `session.env` -- `=== session starting, display wayland-3,
  compositor 3769427 ===` -- so the two agree with each other and both
  disagree with the machine.
- **The browser was started after the record was written:** `session.env` is
  dated 10:45:48 and the live Chrome had been up 77 seconds when this was read.
  Whatever writes that file did not do so for the browser that is serving.

The earlier "two sessions racing for the port" reading is **withdrawn**. It was
pid arithmetic, and this reproduction has the live processes serving fine with
5900 held -- nothing lost a bind here.

`compositor_pid` diverges the same way (in the broken session: recorded 3666314,
live 3666313) -- a second instance of the same predicate, not a second cause.

## Why the fix is not "record the right pid"

A pid captured from `$!` is bookkeeping about an intention. What is wanted is an
observation, and this codebase already has the shape: 086 had `isListening`
probe the VNC endpoint rather than trust `session.vncPort`. The same move here
is to ask whether anything holds the profile or the CDP port — both of which are
in the process table and in `/proc` no matter how many processes were forked on
the way in.

## What to decide

- **Observation, not bookkeeping.** Is an `isListening`-style probe of the CDP
  port, or a `/proc` scan for the profile, the liveness predicate — with
  `chromePid` demoted to a hint? That fixes the class, not this instance.
- **Should `vnc` report `dead` here?** 086's Answer fixes `none` as "no nested
  session at all". A readable record whose browser is not alive is `dead`.
  Reporting `none` makes the field assert the machine has no session.
- **Which check goes first?** `NO_PRESENTER` currently wins over
  `VNC_NOT_SERVING` on a machine that has a session record. Ordering the VNC
  diagnosis ahead of the no-session one is what makes 086 reachable here at all.
- **Teardown.** `stopAll` (`NestedSessions.res:426`) SIGTERMs
  `[session.vncPid, session.compositorPid]` — two pids measured dead, while the
  compositor they name is running. Whether that falls out of the same
  observation or needs its own ticket is part of this one.

## How it was found

2026-10-15, this machine, from an agent asked to get a human past 京东's PC
login wall so a review could be read. `showBrowser` failed three times with
`NO_PRESENTER` in the same minutes as the agent's own `script` calls succeeded
against the same browser — the tell being that the tool's account of the browser
and the tool's actual use of it cannot both be right.

## Answer

**Closed: liveness is an observation of the profile, and `vnc` reports `dead`.**
Implementation `1e4345e`, cases `104a478`, merged `2f30d3f`; suite **154 → 157**,
all passing. `npm test` run by the integrator at the merge, not taken on the
fork's word.

**What changed.** `NestedSessions.browserProfileArg()` is now the one definition
of `--user-data-dir=<Config.profileDir()>`; `sessionAlive` is
`pidsRunning(browserProfileArg())->Array.length > 0`, keeping the
`session => bool` signature so `live()` and `reapStale` are unchanged. A pid in
the record is bookkeeping about an intention and the question is about the
machine; `chromePid` is demoted to a hint — `requireVnc`'s coredump attribution
and error detail still name it, and so does `stopAll`. `Present.vncProbe` keys
`Absent` on `NestedSessions.current()` — no *record* — instead of on `live()`,
so a readable record whose endpoint answers nothing is `Dead`, and `none` again
means what 086's Answer says it means.

The ordering needed no change and is now asserted instead: `requireVnc()`
already ran at `Present.res:228`, before the `live->Option.isNone` branch — but
it could only throw on `Dead`, which the old predicate made unreachable for a
record whose browser pid had gone, so on the path that cost this ticket it never
ran.

**Boyscout on the way past.** `Browser.res`'s launch argv built the same flag a
second time, so the launch spelling and the scan could still drift — which is
089's symptom with a new cause. The integration commit (`1120233`) points it at
the same definition; the reaper's copy was done in `1e4345e`.

**Evidence.** Three new cases: dead pids with a real process holding the profile
read `live()` (the measured state); two real processes prove the *viewer*'s
profile (`Config.viewerProfile()`) is not matched, since a scanner that matched
both would keep a session live on the strength of a viewer; and a record whose
browser pid has gone reads `vncState() == "dead"` with `VNC_NOT_SERVING`, while
`window.present` on that state refuses with `VNC_NOT_SERVING` and *not*
`NO_PRESENTER` (`viewerBrowser` is poisoned in that case so a regression cannot
open a window on a developer's desktop). The case that asserted the old rule —
"a session whose chrome is gone is not live" — was **rewritten, not deleted**:
its rule changed, and case-for-case fidelity to the old suite is not the goal.
Six `NestedSessions.alive := (_ => true)` stubs in `Present_test.res` were
deleted rather than left to mislead: after this change they decided nothing.

**Not done, deliberately.** Teardown is [090](090-teardown-kills-pids-that-are-already-dead.md):
`stopAll` still SIGTERMs the two recorded pids this ticket measured dead while
the compositor they name runs. And the **event** that replaces the browser
process is still not established — this ticket replaces a bookkeeping number
with an observation and never depended on knowing the instance; an hour of
polling still shows a healthy session does not decay into this.

**Limits worth knowing.** The predicate is a substring match over
`/proc/<pid>/cmdline`, so a process that merely *mentions* the profile path in
its argv — a hand-run `grep`, say — reads the session as live. That is the price
of an observation that survives any number of forks or re-execs on the way in,
and it is the same bet `Reaper.takeDown` already makes. `live()` is now
O(processes) where it used to be one `read`; it is reached from `browserStatus`,
`Present.endpoint`, the presenters and `reapStale` on a cold start, and not from
the per-`script` path. And `Serving` is still reachable with a dead browser — a
record plus a wayvnc bound to a compositor nothing is in — which is the black
screen and not this ticket; on that state `NO_PRESENTER` is telling the truth.
