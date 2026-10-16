---
id: 087
title: The session takes whatever wayvnc is on PATH
labels: [wayfinder:task]
status: closed
assignee: lyh (via Claude)
blocked_by: []
---

## Rulings — recorded 2026-10-16

**1. `PASSENGER_WAYVNC` is opt-in; unset means PATH, and PATH is then checked.**
There is no default that names a nix store path — a default pointing into the
flake is wrong the moment someone ships without nix, which is exactly
[083](083-one-file-with-bun.md)'s point. So: unset `PASSENGER_WAYVNC` keeps
today's resolution (bare `wayvnc` off the spawning process's `PATH`), and the
check is what protects that path. Set, it names an absolute path, the shape
`PASSENGER_CHROME` / `Config.chromeBin` already has.

This is why "pin it by absolute path" was the tempting answer and is not this
one: pinning replaces one environment-dependent answer with another
environment-dependent default. The owner's symlink at `~/.local/bin/wayvnc`
stops being a workaround and becomes just another way of naming a good build.

**2. The check is a deny-list read off `--version`, keyed on the `neatvnc`
line.** Measured 2026-10-16, which is more than this ticket knew when it was
written — `wayvnc --version` reports the library that actually contains the bug:

    /usr/bin/wayvnc   wayvnc: v0.10.2-bb83745 (makepkg)      <- segfaults
                      neatvnc: v1.0.3-783437a (makepkg)
                      aml: v1.0.0-0-g685035c (makepkg)

    flake wayvnc      wayvnc: 0.10.1                          <- works
                      neatvnc: 1.0.1

So the refused set is the released neatvnc line this ticket's own root cause
describes: `8e0d2260` is master-only, and "`v1.0.2` still declares the
4-argument `crypto_hash_many`" means 1.0.2 *and* 1.0.3 are the versions known
to carry it. Refuse those two, name the reason and the remedy
(`PASSENGER_WAYVNC`) in the error, and say in the comment that this is a policy
about someone else's bug with an expiry — the entry goes when a released
neatvnc carries the fix.

**It fails open.** Unparseable or absent `--version` output is *allowed*, not
refused: a deny-list refuses what it recognises, and `PASSENGER_WAYVNC` is
opt-in so it will get pointed at wrappers and at other VNC servers that print
nothing at all. A check that refused those would turn the escape hatch into a
way to brick the tool.

**3. The refusal happens in `plan`, and must not happen in `available`.**
`Launch.nested.available` (`Launch.res:171`) answering false does not refuse a
session — it hands the job to the next backend, which is the *visible* browser
on the human's own desktop. "Refuse the start" quietly becoming "start a
visible Chrome instead" is worse than the bug. So: a wayvnc that is **missing**
keeps today's behaviour (not available, fall back), and a wayvnc that is
**present but known-bad** refuses loudly with a named error out of `plan`.

**4. The resolved path is written into the generated script.**
`assets/session/session.sh:17` runs the bare word `wayvnc`; it becomes a
placeholder like `{chrome}` is, filled from the resolved path in
`Launch.nested.plan`. This is forced rather than chosen — with the override
unset it makes the script's PATH question and `available()`'s PATH question the
same question, and with it set it is the only thing that makes the override do
anything at all. It also means a reader of the generated script can see which
build the session got, which is the one fact that was missing for two sessions.

## Question

The generated session script runs bare `wayvnc`, so which wayvnc serves the
session -- and therefore whether the handoff works at all -- is decided by the
PATH of whichever process spawned the server. On this machine that decided it
wrongly, and the handoff was dead for two sessions before anyone understood
why.

Found while closing [086](086-live-session-with-no-vnc-behind-it.md), which
fixed the silence around a missing VNC. The silence was real; so was the
missing VNC, and this is the cause of it.

### What was measured

Two wayvnc builds are on this machine. A hand-rolled WebSocket+RFB client was
pointed at each, with nothing else varied:

    /usr/bin/wayvnc 0.10.2   (Arch, neatvnc 1.0.2, nettle 4)
        client connects -> SIGSEGV, exit 139, segfault at 0 ip 0

    nix wayvnc 0.10.1        (flake, neatvnc 1.0.1)
        client connects -> RFB version, security type 1, ServerInit 800x450
                           "WayVNC", framebuffer updates, process alive

`coredumpctl` agrees, twice: `wayvnc[787512]` at 18:17 and `wayvnc[854803]` at
20:15, each within a second of a viewer connecting. The crash is in
`libneatvnc` and happens **during the WebSocket upgrade** -- before a single
RFB byte, so a bare HTTP upgrade is enough and no VNC client is required.

Upstream knows: [neatvnc #177](https://github.com/any1/neatvnc/issues/177)
(closed) -- `ws_handshake()` passes the pre-nettle-4 argument list, so the
digest size lands in the `enum crypto_hash_type` parameter and a NULL `update`
pointer is called. The fix, `8e0d2260`, is on master only: `v1.0.2` still
declares the 4-argument `crypto_hash_many` and does not contain the fix, so the
released 1.0.x line is nettle-3 code and **Arch's package is a nettle-4 build
of it**. That is why the flake's 0.10.1 works and the distribution's 0.10.2
does not, and it is not something this repo can patch.

### Why the session got that one

    PATH=/home/lyh/.local/bin:/nix/var/nix/profiles/default/bin:...:/usr/bin

Read out of the live `session.sh`, and there is no nix *store* wayvnc on it, so
bare `wayvnc` falls through to the Arch package. The dev shell's PATH has the
store one first. A server launched by a client that is not in the dev shell
does not -- which is [083](083-one-file-with-bun.md) arriving by a route the
ticket did not name: shipping one file and stopping needing nix also stops the
session inheriting the flake's tools, and the first of them to matter was this
one.

`Launch.nested.available` gates on `which("wayvnc")->Option.isSome`, which is
the same PATH question asked at plan time and answers yes for a build that
segfaults on any connection.

## What to decide

- **Pin it, or check it?** `Config.chromeBin` already shows the shape for the
  analogous problem (`PASSENGER_CHROME`, an absolute path). A `PASSENGER_WAYVNC`
  defaulting to the flake's is the same move; the flake already puts wayvnc in
  the package closure, so the path exists -- it is only `nix run` that puts it
  on PATH, and 083's whole point is not needing `nix run`.
- **Should a version be refused?** 0.10.2 is not always broken -- it is broken
  as Arch builds it, against nettle 4 with an unfixed handshake. A version
  check is cheap to state and is a policy about someone else's bug, which this
  project has generally declined. The alternative is to let it start and let
  086's `VNC_NOT_SERVING` say so, which is honest but late: the human is
  already being asked to help by then.
- **Should this fail the start?** 086 left it open and this makes it sharper.
  Today a session with a dead VNC comes up looking healthy and reads pages
  fine; only being looked at is broken. Whether that is a failure is a
  judgement about what the tool is for, and 086's error now reports it either
  way.
- **The workaround on this machine, recorded so it is not mistaken for the
  fix:** a symlink at `~/.local/bin/wayvnc` (first on the session's PATH)
  pointing at the flake's 0.10.1, an indirect GC root under
  `~/.local/share/passenger/pins/` so `nix-collect-garbage` cannot take it, and
  `session.env`'s `vnc_pid` repaired by hand to the restarted server so
  teardown still names it.

## Answer

**Closed: the wayvnc is resolved, checked and *named* — the generated script runs
an absolute path, and a build carrying the bug refuses the start.**
Implementation `28ee2ee`, merged `9c09cae`; suite **166/166** (157 from 089 plus
this ticket's 9) run by the integrator on trunk.

**What changed.** `Config.wayvncBin` (`ref(raw("PASSENGER_WAYVNC"))`), the shape
`chromeBin` already has, with **no default naming a store path** — a default
pointing into the flake is wrong the moment someone ships without nix, which is
083's point. `Launch.wayvnc()` resolves it once, and `Launch.nested.plan` writes
the result into `assets/session/session.sh`'s `'{vnc}'` placeholder: the bare
word that stood there asked the PATH question a third time and answered it
wrongly for two sessions running. A new `WAYVNC_UNUSABLE` (`WayvncUnusable` in
`Errors.res`) carries the refusal.

**The check is a deny-list read off `--version`, keyed on the `neatvnc` line** —
`neatvncVersion` / `neatvncRefused`, pure and at the top of `Launch.res` the way
`Geometry.res` keeps its parsers. It refuses **1.0.2 and 1.0.3**, the released
line carrying `ws_handshake`'s pre-nettle-4 argument list (upstream neatvnc#177;
the fix `8e0d2260` is in no release), and **fails open**: an absent, unparseable
or foreign `--version` report is allowed through, because the override is opt-in
and will be pointed at wrappers and other servers, and a check that refused those
would turn the escape hatch into a way to brick the tool. The comment says the
entry expires when a released neatvnc carries the fix.

**The refusal is in `plan`, never in `available`** — answering false there
refuses nothing, it hands the job to the next backend and the session comes up
without a screen (or, hidden, as `CANNOT_HIDE` blaming "install sway + wayvnc").
A **missing** wayvnc keeps today's answer (not available, fall back); a
**present-but-known-bad** one selects the backend and refuses by name.

**Verified against the real binaries on this machine**, which is the half the
suite cannot do because it uses fakes by design (`/tmp` probe, not committed):

    /usr/bin/wayvnc  (neatvnc 1.0.3)  -> REFUSED  "wayvnc at /usr/bin/wayvnc is built
                                        against neatvnc 1.0.3, which segfaults during
                                        the WebSocket upgrade on every connection; set
                                        PASSENGER_WAYVNC to a wayvnc built against a
                                        working neatvnc"
    flake wayvnc     (neatvnc 1.0.1)  -> ACCEPTED, and session.sh carries
                                        '/nix/store/199pyc…-wayvnc-0.10.1/bin/wayvnc'
    override missing                  -> REFUSED, naming PASSENGER_WAYVNC

The nine new cases pin: the two measured reports parse to `1.0.3` / `1.0.1`; the
deny-list refuses exactly those releases and nothing else; the script runs the
resolved path and *not* the bare word; the override reaches the script; a good
build passes; `banana` and `""` pass (failing open); a known-bad build refuses
with the version, the reason and the remedy; an override naming nothing refuses;
and `available()` is about existence, never which build.

**One judgment call, and it is required rather than invented.** A *set but
unresolvable* `PASSENGER_WAYVNC` makes `available()` **true** so `plan` can
refuse by name; the alternative was the start dying as `CANNOT_HIDE` blaming
"install sway + wayvnc", silent about the override — ruling 1's own bug class in
another spelling. It is pinned by the availability test.

**Owed, and filed rather than left in a report:** the `--version` probe is
**not bounded** — `Proc.run` passes `spawnSync` no timeout — so a wayvnc that
hangs on `--version` hangs `plan`, and with it every `openLane` and `script`
behind it. That is [092](092-no-timeout-on-a-subprocess-probe.md). Also unverified:
no end-to-end handoff has been taken through a live wayvnc since this landed, and
the "no wayvnc on PATH" text (reachable only via `PASSENGER_WM=nested`) has no
test. Quoting follows the `{state}`/`{chrome}` single-quote convention, so a path
containing `'` would break the script exactly as it already would elsewhere.

**Consequence for the workaround on this machine.** The `~/.local/bin/wayvnc`
symlink still works and is now simply one way of naming a good build. Without it,
the Arch build is refused at start with the message above instead of producing a
handoff that dies two sessions later. What has *not* changed: this takes effect at
the next session start, so a session already running keeps the script it was
started with.
