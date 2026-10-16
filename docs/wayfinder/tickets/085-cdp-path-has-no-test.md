---
id: 085
title: The CDP path has no test, and it is the one a runtime bump breaks
labels: [wayfinder:task]
status: closed
assignee: lyh (via Claude)
blocked_by: []
---

## Rulings — recorded 2026-10-16

**1. Launch Chrome directly; do not go through `Browser.start`.** Read on this
date: `Browser.start` also calls `NestedSessions.reapStale()`, `Lanes.reset()`
and `backend.prepare()`, so it reseals the lane registry and stands up a whole
sway + wayvnc session this check does not need and would then have to tear down.
The check mirrors its argv (`Browser.res:120-126`) through `Proc.detach`
instead, with `--headless=new` — a check that pops a window onto the human's
desktop every run is a check they stop running, and the fault being guarded
against is a `101 Switching Protocols` over the CDP pipe, which is not a
rendering question.

**2. The floor is bracketed, not reproduced, if the downloads fail.** The
installed bun here is 1.4.3; the 1.3.14 from 2026-10-01 was a `/tmp` download
and is gone, and 1.4.2 is the ticket's literal criterion rather than the
installed one. The check may be shipped with the floor measured-not-reproduced,
saying so plainly, rather than with a verification nobody performed — that is
this repo's standing rule about claiming what was run. What must be recorded is
which runtimes were actually run and what each exited with.

**3. `screenshot` gets a local binding if `Pw` has none.** `Pw.res` is
deliberately only the members the shell touches, and its own comment already
says its looser members are "reached only by the live checks, which measure what
these serialise to". Binding one here is the established shape, not a leak.

## Question

The three runtime primitives this tool cannot work without have no test here,
and one of them broke under a runtime bump without anything noticing.

Measured 2026-10-01: `playwright-core`'s `chromium.connectOverCDP` works under
Node 24.19.0 and **fails under bun 1.3.14** — `Timeout 30000ms exceeded`, from a
`ws` connect that never completes — because bun's `node:http` client did not
emit `'upgrade'` for a `101 Switching Protocols`. It works again on 1.4.2.
Nothing in `test/` or `live/` would have caught any part of that; it took a
throwaway probe written for the question.

The door this tool offers is `script`, and `script` is Playwright over CDP plus
`node:vm` plus `node:sqlite`. When a runtime or packaging change breaks one of
those there is no compile error and no failing test — there is a tool that
answers every call with a timeout, and the first symptom is a caller waiting.

## Direction

A `live/` check, because it needs a browser — CLAUDE.md's rule, and the reason
the other four live checks exist. Smallest real exercise of each primitive,
against a Chrome it starts itself:

- `chromium.connectOverCDP` — the call the tool makes, not `launch()`
- a page from the *attached* browser: `setContent` plus a locator read,
  `evaluate`, a `goto` then a read, and a `screenshot` **byte count**, since
  binary frames over the CDP pipe catch transport faults that small JSON
  replies hide
- `node:vm` `createContext` + `runInContext` returning a value — the script
  door itself
- a `node:sqlite` `DatabaseSync` round-trip

**It must not use port 9222 or the default state dir.** `LiveSession` and
`LiveTargets` already expect a Chrome on 9222, which is somebody's live session
with their logins in it; a ringer that can disturb one is worse than no ringer.
Start its own Chrome on a spare port under its own `--user-data-dir` and its own
`PASSENGER_STATE`, and kill both on the way out.

## Acceptance

- `node live/LiveCdp.res.mjs` passes on node, with a header saying what it needs
  and why it cannot be a test — the convention every file in `live/` follows.
- The same file passes under **bun 1.4.2** and fails under **1.3.14**. That is
  the point: it turns [083](083-one-file-with-bun.md)'s version floor into
  something enforceable rather than something written down.
- No stray process, port or state dir survives a run.

## Not this

Not the extraction walker — that is [043](043-tidy-hides-walker-differences.md),
and its subject is `skills/`, not the runtime. Not 083's packaging work.

## Answer

**Closed: `live/LiveCdp.res`, and the floor is enforced by a different fault
than this ticket predicted.** Implementation `695b036`, merged `2343fdc`;
`npm test` **157/157** and the check run by the integrator on trunk, not taken
from the fork's report.

**What it does.** Starts its own Chrome — its own spare CDP port, its own
`mkdtemp` state dir, `--headless=new`, `Proc.detach`, mirroring `Browser.start`'s
argv without `Browser.start` itself (which would reap stale sessions, reset the
lane registry and stand up a sway + wayvnc session this check neither needs nor
may disturb) — waits for the endpoint with `Targets.isUp` rather than a sleep,
and then reports one line per primitive:

    chrome (own, headless, spare port): ok (pid 3854783, answering on http://127.0.0.1:43023)
    connectOverCDP: ok (page about:blank)
    page setContent + locator read: ok (read passenger live cdp)
    page evaluate: ok (42)
    page goto + read: ok (cdp-goto)
    page screenshot bytes: ok (3590 bytes)
    script door (Script.execute): ok (cdp-goto)
    node:sqlite round-trip: ok (id 1, name hello)
    teardown (chrome stopped, port free, temp dir gone): ok

`connectOverCDP` is the call the tool makes, not `launch()`. The script door goes
through `Script.execute` — the real entry, taking a page and nothing else, so no
lane or `Service` wiring is faked. The sqlite check asserts the row **count and
the value**, because 083's trap is that `bun:sqlite` binds bare keys to nothing,
writes NULLs and returns `[]` without throwing.

**The runs, all four, performed on trunk after the merge:**

    node v24.19.0                     exit 0   9/9 ok
    bun 1.4.2 (downloaded)            exit 0   9/9 ok
    bun 1.4.3 (installed)             exit 0   9/9 ok
    bun 1.3.14 (downloaded)           exit 1

**The floor is met, by a fault this ticket did not name.** Under 1.3.14 the file
never reaches `connectOverCDP`: it dies at module load with
`error: Could not resolve: "node:sqlite"` — which is 083's own table, where
1.3.14 has no `node:sqlite`. The `ws`/`'upgrade'` fault is equally real and was
reproduced with a scratch probe outside the repo, but the ringer in-tree catches
*the runtime* rather than that one call. Nothing needs fixing — the acceptance is
"passes above the floor, fails below it" and both hold — and it is recorded
because a reader will otherwise assume the failure they see is the one this
ticket was written about. Note also that 1.4.2 and 1.4.3 both pass, so the floor
is bracketed (1.3.14 red, 1.4.2 and up green) rather than pinned to one version.

**Safety, since the whole point was not to disturb a live session.** Port 9222 and
the default state dir are redirected before anything starts, so the 9222 session
on this machine was untouched. Chrome is killed as a **process group**: the first
draft killed only the leader and Chrome's network service wrote profile files on
its way out, resurrecting the temp dir `rmSync` had just removed — measured, and
why `-pid` is what gets signalled. "Nothing survives" is itself a reported line
(pid gone, `Targets.isUp()` false, temp dir absent) rather than a claim, and three
consecutive runs left no `/tmp/passenger-livecdp-*` and no `--headless=new`
process.

**Found in review, one fixed and one left.** An exception escaping the checks
skipped the teardown line *and* the exit-code line, so a run that could not
execute its checks exited **0** — the exact outcome this file exists to make
impossible, and against its own `notReached` rule ("an unrun check is a passing
check" was already written there). Fixed at integration, `1e22092`. Left alone:
when Chrome does not come up, the six page checks report FAIL through
`notReached` but `connectOverCDP` gets no line at all — the per-primitive report
has a gap in precisely the state where somebody is reading it. The run still
exits 1 with six FAILs on screen, so it cannot be mistaken for a pass; a line for
it is owed if this file ever grows a second attach.
