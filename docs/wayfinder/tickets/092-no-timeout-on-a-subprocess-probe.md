---
id: 092
title: Proc.run and Proc.status can hang forever, and a session start now depends on one
labels: [wayfinder:task]
status: closed
assignee: lyh (via Claude)
blocked_by: []
---

## Question

`Proc.run` and `Proc.status` (`src/runtime/Proc.res:46`, `:63`) call `spawnSync`
with `{encoding, env}` and **no `timeout` and no `killSignal`**, so a child that
never exits blocks the caller forever. No call site adds one either — the three
that existed before this ticket were `Geometry` (wlr-randr, wayland-info),
`Notify` and `Assets`.

[087](087-the-session-takes-whatever-wayvnc-is-on-path.md) adds the fourth and
is the first one where it matters, because it is **on the path to a session
starting**:

    switch Proc.run(vnc, ["--version"])->neatvncVersion {

`plan` runs that on every nested start. A `wayvnc` that hangs on `--version` — a
wrapper waiting on something, a binary stuck on a fifo, an NFS-mounted path —
does not fail the session: it makes `openLane` and every `script` behind it
never return. That is the failure this project names as the worst kind, and 085
exists because "the first symptom is a caller waiting".

Measured 2026-10-16: `spawnSync` was passed exactly `{"encoding":"utf8","env":…}`
at all four call sites; `Proc.run`'s own comment considers only the case of a
tool that will not start ("Failures are swallowed... a missing tool should cost
sharpness, not the browser"), which is the failure it was written against, not a
tool that starts and does not stop.

## What to decide

- **One field, repo-wide, or a per-call parameter?** `spawnSync` takes
  `timeout` and `killSignal` directly, so a default in `Proc.run`/`Proc.status`
  fixes all four call sites at once. A per-call override is more honest about
  the fact that a version probe and a `wlr-randr` query want different budgets.
- **What a timeout means to each caller.** `Proc.run` returns `""` for anything
  that could not run, and 087 relies on that: `""` fails open, so a timed-out
  probe would *allow* the build it could not identify. Whether that is right for
  a policy about a segfaulting library is worth stating on purpose rather than
  inheriting from the missing-tool case.
- **Whether `plan` should be probed at all, or the check moved.** A `wayvnc`
  that has to be started to be asked about itself is a cost on every session
  start; the alternative is 086's runtime report at handoff time, which was
  rejected in 087 as honest-but-late.

## How it was found

By the fork implementing 087, which was told not to invent a timeout mechanism
and reported the gap instead. Recorded here rather than left in a report.

## Answer

**One default in `Proc`, overridable per call.** `Proc.probeMs` is 10 s, passed
as `timeout` by both `run` and `status`; `~timeoutMs` exists because the test
needs a 200 ms budget and a caller with a slower tool may too. No call site sets
it today, and none of the four wants a different one: every caller returns in
well under a second when it returns at all, so the budget only ever fires on the
pathological case.

**A timed-out probe answers nothing.** `run` returns `""` for a child it killed,
not the partial stdout it managed first -- half a version report is worse than
none, because `neatvncVersion` would parse it. `status` answers `None`, `status`
being null on a killed child. Both therefore fail open, which is what 087
already did when the probe could not run at all: the session goes ahead with a
`wayvnc` it could not identify, and that is stated at the binding rather than
inherited from the missing-tool case.

**`plan` keeps its probe.** 087 rejected moving the check to 086's runtime
report for being honest-but-late, and a bounded probe is the smaller change.

Measured: `test/Proc_test.res`, three cases against real children, including
`sh -c 'echo hi; exec sleep 30'` returning `""` in 201 ms rather than in thirty
seconds. The failing behaviour was the whole `openLane` path hanging, so the
test asserts on wall clock as well as on the empty answer.
