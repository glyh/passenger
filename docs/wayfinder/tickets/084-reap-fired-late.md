---
id: 084
title: A reap fired 25 minutes past a horizon the tick cannot explain
labels: [wayfinder:research]
status: closed
assignee: lyh (via Claude)
blocked_by: []
---

## Question

A reap fired **25 minutes late**, and the tick cannot account for it. From
`browserStatus` on 2026-10-01, after the browser had been stopped:

    lastIdleStop: "browser stopped at 2026-10-01T08:04:08.293Z
                   -- nobody had used it for 205 min"

The horizon in effect was 180 minutes — the old `10800` default, because
`idleStopS` is read in `Reaper.summon` (`Reaper.res:119`) and so is **captured
by the watchdog process at spawn**. The watchdog that fired predated 081's move
to 2700. `Watchdog.tickMs` is `60_000` (`Watchdog.res:24`), so a 180-minute
horizon should have fired within a minute of it passing, not twenty-five.

Alongside that, one design fact worth writing down before it is rediscovered as
a bug: **changing `PASSENGER_IDLE_STOP` — including by changing its default —
does not affect a browser whose watchdog is already running.** The new value
applies from the next Chrome start. 081's answer does not say so, and a reader
who changes the default and watches three hours go by will conclude the change
did not work.

## Suspects, none of them measured

1. **The guards held it off, silently.** `Reaper.decide` requires
   `claims->Array.length == 0 && occupied->Array.length == 0` *as well as* the
   horizon. A lane holding a live tab, or a screen claim, defers the reap and
   records nothing — and the tombstone reports only the idle figure, so the
   deferral is invisible from outside.
2. **The tick threw for a stretch.** `Watchdog.res:82` — *"A tick that throws
   does not end the watch: sqlite is contended by every..."* — so a contended
   registry retried once a minute looks from outside exactly like a late reap,
   and nothing counts the failures.
3. **The stop sequence is slow.** The reap pings the desktop, dismisses, and
   runs the shared teardown. If the tombstone's `now` is the *write* time rather
   than the *decision* time, that difference is teardown latency, not idleness —
   in which case the number in the message is measuring the wrong thing.
4. **The 205 is honest and the arithmetic is elsewhere.** 081 documents that a
   swept lane's row is deleted, so `MAX(touched_at)` falls back to older
   reserved rows and idle *"keeps growing across the sweep"*. So 205 may be
   true of a fallback row while the horizon that actually mattered was a
   different one.

## To decide

- **What the tombstone should say.** Today it carries one number with one
  meaning. Either it reports both times — decided-at and written-at — and the
  guards' state at the decision, or the next person re-derives all of this from
  nothing.
- **Whether a deferred reap should be visible.** A reap held off by an occupied
  lane is correct and silent by design; a reap held off for 25 minutes by
  something that is *not* a lane is watts. Only one of those deserves silence,
  and 078 is the ticket that says so.

## Acceptance

A number rather than a theory: the 25 minutes attributed to one suspect by a
measurement someone else can rerun, and the tombstone carrying whatever made
the attribution possible. If it turns out to be reporting only, say so and
close this; if it is a real delay, the fix belongs with 078.

## Constraints

Up to 25 minutes is up to 25 minutes of an unthrottled browser per reap — this
is a 078 ticket wearing 084's name. Do not reopen "stop Chrome more often":
076 answered that.

## Answer

Built: the tombstone now carries the facts that make a late reap attributable
on the next occurrence, and the unordered suspects are written into its line
as fields rather than inferred later from nothing.

`Watchdog` now carries a `Reaper.watch` across ticks (`startWatch`,
`noteTick`, `noteFailure` — pure, so all the arithmetic is in `test/Reaper_test.res`):
ticks, failures plus the last error message, the largest wall-clock gap between
ticks **and** the largest monotonic gap, when the largest wall gap happened, and
the longest stretch during which the horizon had passed but a claim, live tab or
unanswered Chrome held the reap — with its reason. On fire, `Reaper.writeNote`
writes the old sentence plus one bracketed line: decided-at, written-at with
the ms difference, the horizon actually in force, the `newestTouch` timestamp
the idle figure was measured from, occupancy at the decision (`Known n sessions`
or `Unknown`), how long this watchdog had been watching, ticks/failures/last
error, wall-vs-monotonic max tick gap, and held time/reason. `Reaper.noteText`
is pure and pinned in tests. Suite 188/188.

### Which suspect is which number now

1. **Guards held it** — `held 25m by ...` (`1 screen claim(s)`, `N live
   tab(s) in M session(s)`, or `chrome not answering`, and their combination).
   A legitimate hold is still silent on the desktop; it is now visible in the
   note, which is what the ticket asked.
2. **The tick threw** — `N failed, last error ...` while the wall and monotonic
   gaps stay normal (~60s). Before, `Watchdog.watch` threw the error away.
3. **Stop latency / write-time vs decision-time** — recorded separately:
   `decided <ISO> (written +Nms)`. Both readings were already taken before
   `takeDown` in the shipped code (`idleS` from the decision's `now`, the note
   right after), so this suspect was not the 25 minutes; the field now proves
   that rather than relying on a reading of the source.
4. **`newestTouch` fallback arithmetic** — `newest touch <ISO>` is now in the
   note. Note this suspect cannot produce a *late* reap: a stale older touch
   makes idle look larger, hence earlier; and in today's `Tabs`, `sessions`
   rows are never swept or deleted (only `reset` on a fresh Chrome), so the
   `MAX(touched_at)` fallback premise belongs to the pre-094 `Lanes` code.
   Recorded anyway so the arithmetic is checkable.
5. **Suspend or a stalled event loop (not in the ticket, added because it is
   the one shape a tick-count alone cannot see)** — wall gap >> monotonic gap
   is a suspend (Node's timers and `performance.now()` are on a clock that
   stops during suspend while the registry's `Date.now()` clock jumps on
   resume); both large is a stalled/frozen process. That is recorded as
   `max tick gap 25m wall vs 60s mono at <time>`.

### Honest limit

The historical 25 minutes cannot be retro-attributed: no journal entries from
that window survived on this machine (checked during this work). What is
verifiable is the pairing of the four remaining suspects with printed numbers,
and a rerunnable check: read those fields at the next late reap. Whatever is
real there belongs with 076/078's family — this ticket is reporting, as its
Acceptance allowed.

Also written down where it will be found: `Config.idleStopS` now says in its
comment that the watchdog **captures `PASSENGER_IDLE_STOP` at spawn**, so
changing the value (including its default) applies from the next Chrome start,
not to a browser already being watched — the design fact the ticket asked to
have on the record before it is rediscovered as a bug.
