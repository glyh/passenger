---
id: 094
title: A session owns its tabs, and one-shot scripts close their page
labels: [wayfinder:task]
status: closed
assignee: lyh (via pi)
blocked_by: []
---

## Question

Should a lane stay a bearer token the caller has to carry from call to call,
or should the MCP session own its tabs and the server own their lifetime?

Measured on 2026-12-22 from the `pi` session store (`~/.pi/agent/sessions`,
2026-11-01 → 2026-12-22, parsing every actual passenger tool call — both
`codemode` `tools.mcp__passenger__*` and native `mcp__passenger`):

- 100 sessions used passenger; 75 of them were subagents.
- ~154 `openLane` against ~74 `destroyLane` → **~73 lanes opened and never
  destroyed**; 46 sessions (15 main, 31 subagent) ended with more opens than
  destroys. 079/080 measured the same hole on 2026-09-28: 12 lanes, `40 open,
  1 orphan`, and 46 page targets holding 26.8 GB RSS on a 30 GiB machine,
  cleared over CDP because `destroyLane` was never usable by anyone who had
  the id.
- 1,548 `script` calls; **1,115 (72%) passed no `tab`** → each minted a fresh
  tab. `Session.page` only reuses an `about:blank` tab, so once the lane's tabs
  are navigated every no-tab call adds one. Cleanup was called 18 times in
  the whole window (`closeTabs` 18 / `closeAllTabs` 8, including subagent
  calls).
- **Every `pi` process spawns exactly one `passenger serve`** (5/5 in `ps`), and
  subagents share that connection. So the server already has a real scope —
  the MCP connection, one per client process — and a lane id is a fake one:
  a string only the minting caller has, undiscoverable by everyone else, and
  passable by anyone who has it. 040's "a lane owns its tabs" is thus a
  capability, not an identity, and its refusal to list lanes removed
  reclamation without making isolation a property.

## The ruling

Decided by the owner 2026-12-22: **drop the lane; the session (the server
process, i.e. the MCP connection) owns its tabs; the server owns their
lifetime.** A `script` that names no `tab` and asks to keep nothing is
one-shot and closes its page when it returns. Cross-session isolation comes
from the process boundary, which every MCP stdio client already provides.

## The shape

Six tools instead of ten. Gone: `openLane`, `setTtl`, `destroyLane`,
`closeAllTabs`. No tool takes a `lane` argument anywhere.

| tool | contract |
| --- | --- |
| `script(source, tab?, keep?, operationTimeoutSeconds?, checkWall?)` | drives `tab`; with no `tab` opens a fresh page, which is **closed on return** unless `keep: true` or the call ended `blocked`. Returns `tab` when the page was kept. |
| `listTabs()` | the kept tabs of this session (parent and subagents together): `tab`, `url`, `title`. |
| `closeTabs(tabs)` | closes these tabs of this session by id. Naming them is still required. |
| `showBrowser(tab?, waitSeconds?, until?, notifyHuman?)` | presents the browser; pins `tab` while the claim stands. No `ttlMinutes`. |
| `hideBrowser()` | releases this session's screen claim. Closes nothing. |
| `browserStatus()` | as today, minus lane-shaped fields. |

**Ownership.** A tab row carries an owner session id. A tab is reachable by a
session when it is that session's, or unowned. A tab owned by another session
is `TAB_NOT_FOUND`, identical to one that never existed — the same refusal
rule as today, enforced by the connection instead of by a string. "Unowned"
takes over `orphan`'s role: a tab a human opened during a handoff has no
opener to trace and stays readable and closable by any session (the junk
drawer). Tabs opened by a script's `window.open` / `target="_blank"` are
adopted by the session whose call caused them, via the opener chain as today.

**Lifetime.** Server-owned, not caller-owned.

- One-shot pages close at the end of the call that opened them (except the
  `blocked` case below). Nothing to remember, nothing to leak.
- Kept tabs (`keep: true`, or a `tab` passed back) are reaped by the watchdog
  after a fixed idle window — **900 s**, counted from the last call that named
  the tab, not from the last lane call. A pinned tab is skipped while
  `showBrowser`'s claim stands. This replaces both the 30-minute lane TTL and
  `setTtl`; the `PASSENGER_IDLE_STOP` browser stop is untouched.
- The one-shot page of a call that ends `blocked` **stays open** and comes back
  in `tab`: a wall page is the tab the human needs, and closing it would take
  the captcha away. Popups the call opened stay with it.
- The keeper invariant stays: whichever path closes tabs, Chrome keeps its
  last page (it exits without one, taking the daemon and the warm session).
  A held-back page is left unowned.

**The screen.** Still refcounted across processes (sqlite) so one session's
`hideBrowser` cannot dismiss another's human, but a claim is now one per
session, not one per lane. Summoning a human pins the tab being shown, so the
idle reaper cannot close it while someone is solving a captcha in it.

**Where it lives.** `Lanes.res` becomes `Tabs.res`: a registry of tabs
(`tab`, `owner`, `last_used`, `pinned`) and screen claims (`owner`); no lanes
table, no TTL, no reserved `orphan`/`human` rows. `Session.pageFor` and
`page` lose the lane argument and check the session owner instead;
`Service.run` drops `Lanes.require`/`touch` and gains the one-shot close (after
`look`, so `blocked` is known); `Reaper.occupiedKnown` counts live tabs not
owned by nobody; `Main.housekeep` no longer requires a lane; `Errors` drops
`LaneNotFound` and `tabNotFound`'s lane fields; `Config.stateDir`'s schema
drops the lanes tables. Tools are described from the schemas, and the skill's
`references/tabs-and-lanes.md` shrinks to what a caller still needs: pass
`tab` back to continue, `keep` to come back to a page, everything else is
collected.

## Acceptance

- No tool schema, docstring, skill or README sentence asks a caller for a lane
  id, names `openLane`/`destroyLane`/`setTtl`/`closeAllTabs`, or describes a
  30-minute lane TTL — except closed tickets and the map's history.
- A `script` with no `tab` and no `keep` leaves no tab behind on a successful,
  non-blocked call; the same call that ends `blocked` returns a `tab` that is
  still open.
- A tab from another session answers `TAB_NOT_FOUND` exactly as a made-up id
  does.
- A kept tab idle past the window is closed by a watchdog tick with no call
  arriving; a tab pinned by `showBrowser` is not.
- The last page is never closed by any of these paths (Chrome stays up).
- `npm test` passes; `Lanes_test` is rewritten for the new registry,
  `Reaper_test` gains the idle-tab rule, `Sessions_test` loses its lane
  fixtures.

## Constraints

- Stealth and the warm logged-in profile are still the product: one Chrome,
  one profile, no per-session browser context, nothing that throws away logins.
- **Do not re-add a token.** The failure was a string that the model had to
  remember and a sibling could not discover; stdio has no caller identity
  below the connection, and the connection is now the scope. A design that
  reintroduces a per-caller handle needs to explain why it will be carried
  this time.
- The one-shot default must not make `script` worse for the sequential reader
  that wants continuity: `tab` from a kept call or `keep: true` is the
  explicit way, and a forgotten `keep` fails visibly (the reply carries no
  `tab`) rather than silently accumulating.

## Not this

- Not a tab budget or a memory ceiling (080 direction 2). One-shot closes and
  the idle reap should make the question moot; a cap can be its own ticket if
  a burst still gets there.
- Not a "list all sessions/lanes" view. 040's objection stands and it would
  not help a subagent that does not know to ask.
- Not the browser reaper's own defects (084) or the per-tab throttle already
  built (088). 084 stays open; 088 is unaffected.
- This answers 079 and 080; 040's lane model is superseded, not refuted —
  what it was protecting (one caller cannot close another's tabs) survives
  as the ownership check above.

## Answer

Built. Six tools remain (`script`, `listTabs`, `closeTabs`, `showBrowser`,
`hideBrowser`, `browserStatus`); `openLane`, `setTtl`, `destroyLane`,
`closeAllTabs` and every `lane` argument are deleted.

- **Registry.** `src/shell/Lanes.res` → `src/shell/Tabs.res`, backed by
  `tabs.db`. `tabs(tab, owner, last_used)` with `owner` the server process's
  session id or `unowned`; `sessions(id, pid, touched_at)` for claim liveness
  and the browser idle clock; `screen_claims(session, pinned)` for the
  refcounted screen and the tab it pins.
- **One-shot.** `Service.run` takes `keep` and, when no `tab` was named, closes
  its page on return unless `keep` or the outcome is `blocked`; `scriptOutcome`
  carries `tab: option<string>` and the reply omits it when the page is gone.
  `Session.pageFor` opens a fresh page for `None` and admits only this session's
  tabs or an unowned one.
- **Idle sweep.** `Tabs.idleS = 900`; `Tabs.sweep` reconciles, drops dead
  sessions' claims (pid checked via `process.kill(pid, 0)`, behind a test seam),
  then closes tabs idle past the window. A tab named in any claim's `pinned`
  column, and every unowned tab while a claim stands, are held back. `Reaper`'s
  presentation half and the watchdog's minute tick both run it. The keeper rule
  survives: the browser's last page is handed to `unowned`, never closed.
- **Wiring.** `Main.housekeep` sweeps and touches the session; `browserStatus`
  reports `N open, M unowned`; `stop` and the browser reap read
  `Tabs.occupied`/`Tabs.newestTouch`. `Errors` drops `LaneNotFound` and
  `tabNotFound` loses its lane; the reaper's note is now delivered on
  `TabNotFound`.

Verified: `npm test` 175/175, including 28 `test/Tabs_test.res` cases (ownership,
idle rule, uses-reset, pin, unowned-during-claim, dead-claim drop, keeper,
reconcile, close, occupied, counts); `npm run build` exits 0. The live checks
were updated to the new door but not run against a real browser here.
