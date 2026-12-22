// Imperative shell: which session owns which tab, and when a tab's time is up.
//
// The lane registry (ticket 040) is gone. A lane was a bearer token the caller
// minted, carried on every call, and was supposed to destroy when finished;
// ticket 079 measured what that became in practice (twelve lanes opened for one
// script each, none destroyed), and 080 measured the fleet case (46 page
// targets, 26.8 GB RSS). Ticket 094 dropped the token: the MCP stdio connection
// already has one owner -- each client process gets its own `passenger serve`
// -- so the session *is* the scope, and the server owns tab lifetime instead of
// asking a caller to remember it.
//
// Two lifetimes replace the 30-minute lane TTL, and both count from a tab
// rather than from a lane:
//
//   - a `script` that names no tab and asks to keep nothing closes its page
//     before it returns (Service.run calls `closeOne`);
//   - a kept tab is closed by the sweep after `idleS` with no call naming it,
//     whatever the session it belongs to is doing.
//
// **Why sqlite.** More than one server process writes here at once, and the
// watchdog is a third: it must see the tabs and claims the servers wrote, and
// settle whether a claim still has a live process behind it.
//
// **Why not a BrowserContext per session.** That is the elegant answer and it
// is disqualified: CDP browser contexts are incognito-like, separate cookie jar
// and storage, and the one warm logged-in profile is the entire point of the
// tool. Written down so it is not rediscovered as a good idea.
//
// **Chrome owns existence; this owns ownership.** A row here is meaningful only
// while Chrome still reports the target. Target ids are not reused across a
// restart, so the tables are dropped when the daemon starts rather than
// carrying an epoch column: there is no reading of an old epoch that is ever
// useful.

@module("node:crypto") external randomBytes: int => 'buf = "randomBytes"
@send external toHex: ('buf, string) => string = "toString"
@module("node:fs") external mkdirSync: (string, {..}) => unit = "mkdirSync"
@module("node:path") external joinPath: (string, string) => string = "join"
@val @scope("process") external pid: int = "pid"
@val @scope("process") external killRaw: (int, int) => bool = "kill"

/// The screen claim the human at the CLI holds (`passenger show`).
///
/// Not a session and never a tab: `Screen` claims it so an agent's `hideBrowser`
/// cannot dismiss the window a person is looking at, the same refcount 040 built
/// for lanes.
let human = "human"

/// The owner of a tab no session claims -- the junk drawer `orphan` used to be.
///
/// A human's own tab during a handoff has no opener to trace, so nothing can
/// say whose it is; anyone who knows its id may drive it, and the sweep collects
/// it once it is idle. Chrome's about:blank keeper lands here too.
let unowned = ""

/// How long a kept tab may sit unused before the sweep closes it.
///
/// The lane TTL this replaces counted from the last call naming the *lane*, so
/// a lane in active use never expired and every tab abandoned inside it was
/// never collected (079/080). Counting per tab and from the tab's own last use
/// is the fix: an abandoned tab goes even while its session stays busy.
let idleS = 900

type chromeTabs = {
  liveTabs: unit => promise<array<string>>,
  close: string => promise<bool>,
  openers: unit => promise<Dict.t<string>>,
}

/// The real Chrome, over the CDP HTTP endpoint and the browser's own socket.
let liveChrome: chromeTabs = {
  liveTabs: async () => (await Targets.pages())->Array.map(t => t.id),
  close: Targets.close,
  openers: () => Targets.openers(),
}

let chrome = ref(liveChrome)

let dbFile = () => joinPath(Config.stateDir.contents, "tabs.db")

let schema = `CREATE TABLE IF NOT EXISTS tabs (
  tab       TEXT PRIMARY KEY,
  owner     TEXT NOT NULL,
  last_used INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS sessions (
  id         TEXT PRIMARY KEY,
  pid        INTEGER NOT NULL,
  touched_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS screen_claims (
  session TEXT PRIMARY KEY,
  pinned  TEXT NOT NULL DEFAULT ''
);`

// Wall clock, not monotonic: monotonic does not cross processes, and the
// watchdog is another process reading this.
let clock = ref(() => Math.floor(Date.now() /. 1000.0))
let now = () => clock.contents()

/// This server process's session id, minted on first use.
///
/// A ref rather than a constant so the tests can play two peers without a second
/// process, exactly as `clock` and `chrome` are seams. `reset` clears it because
/// a fresh Chrome has none of the tabs any id was holding.
let me = ref("")

let session = () => {
  if me.contents == "" {
    me := randomBytes(8)->toHex("hex")
  }
  me.contents
}

/// One connection, with the schema guaranteed.
///
/// WAL because other writers are other processes, `busy_timeout` because
/// sqlite's default of zero turns the second writer's contention into an
/// immediate "database is locked" rather than a wait. Three writers is the
/// normal case here, not the exotic one.
let open_ = () => {
  mkdirSync(Config.stateDir.contents, {"recursive": true})
  let db = Sqlite.database(dbFile())
  db->Sqlite.exec("PRAGMA journal_mode=WAL")
  db->Sqlite.exec("PRAGMA busy_timeout=10000")
  db->Sqlite.exec(schema)
  db
}

let withDb = f => {
  let db = open_()
  let out = try f(db) catch {
  | e =>
    db->Sqlite.close
    throw(e)
  }
  db->Sqlite.close
  out
}

/// Forget everything. Called when a fresh Chrome starts.
///
/// Not a migration and not a repair: every row here names a CDP target id from
/// a browser that is gone, and those ids are never handed out again.
let reset = () => {
  me := ""
  withDb(db =>
    db->Sqlite.exec(
      "DROP TABLE IF EXISTS screen_claims; DROP TABLE IF EXISTS tabs; DROP TABLE IF EXISTS sessions;",
    )
  )
}

type tabRow = {tab: string, owner: string, last_used: float}
type usedRow = {tab: string, owner: string, last_used: float}
type touchedRow = {touched: Nullable.t<float>}
type pinnedRow = {pinned: string}
type sessionRow = {session: string}
type claimRow = {session: string, pid: Nullable.t<float>}

/// Record that this session is alive and using the tool.
///
/// Runs on entry and on return of every call, so a `script` with a 600s budget
/// still reads as use at both ends, and the browser's idle horizon is measured
/// from the last call anyone made in any process. Also the row a screen claim's
/// liveness is checked through.
let touch = () => {
  let id = session()
  withDb(db =>
    db
    ->Sqlite.prepare(
      "INSERT INTO sessions (id, pid, touched_at) VALUES ($id, $pid, $at) \
       ON CONFLICT(id) DO UPDATE SET pid = excluded.pid, touched_at = excluded.touched_at",
    )
    ->Sqlite.run({"id": id, "pid": pid, "at": now()})
  )
}

let owner = tab =>
  withDb(db => {
    let rows: array<tabRow> =
      db->Sqlite.prepare("SELECT tab, owner FROM tabs WHERE tab = $tab")->Sqlite.all({"tab": tab})
    rows->Array.get(0)->Option.map(r => r.owner)
  })

/// The kept tabs of this session, in the order they were opened.
let tabsOf = () =>
  withDb(db => {
    let rows: array<tabRow> =
      db
      ->Sqlite.prepare("SELECT tab FROM tabs WHERE owner = $me ORDER BY rowid")
      ->Sqlite.all({"me": session()})
    rows->Array.map(r => r.tab)
  })

/// Record that this tab belongs to this session, opening its clock.
let adopt = (~owner=?, tab) =>
  withDb(db =>
    db
    ->Sqlite.prepare(
      "INSERT INTO tabs (tab, owner, last_used) VALUES ($tab, $owner, $at) \
       ON CONFLICT(tab) DO UPDATE SET owner = excluded.owner, last_used = excluded.last_used",
    )
    ->Sqlite.run({"tab": tab, "owner": owner->Option.getOr(session()), "at": now()})
  )

/// Record that a call just used this tab, so the sweep's clock restarts.
let used = tab =>
  withDb(db =>
    db
    ->Sqlite.prepare("UPDATE tabs SET last_used = $at WHERE tab = $tab")
    ->Sqlite.run({"at": now(), "tab": tab})
  )

/// Drop rows for tabs that are gone. Closing is somebody else's job.
let forget = tabs =>
  withDb(db => {
    let stmt = db->Sqlite.prepare("DELETE FROM tabs WHERE tab = $tab")
    tabs->Array.forEach(tab => stmt->Sqlite.run({"tab": tab}))
  })

/// Make the table agree with what Chrome actually holds.
///
/// Two directions. Rows for tabs that are gone are dropped -- a stale row would
/// make `listTabs` promise a tab that closed. And targets with no row are
/// attributed: to the session of whichever tab opened them when Chrome says one
/// did, otherwise unowned.
///
/// Adoption by opener is what keeps `window.open` and `target="_blank"` from
/// leaking: such a target has no row, so nobody can see it, nobody can close it,
/// and the sweep never reaches it -- the sweep collects tabs, and a tab needs a
/// row to be collected.
let reconcile = (live: array<string>, openedBy: Dict.t<string>) =>
  withDb(db => {
    let known = Dict.make()
    let rows: array<tabRow> = db->Sqlite.prepare("SELECT tab, owner FROM tabs")->Sqlite.allBare
    rows->Array.forEach(r => known->Dict.set(r.tab, r.owner))

    let drop = db->Sqlite.prepare("DELETE FROM tabs WHERE tab = $tab")
    known
    ->Dict.keysToArray
    ->Array.forEach(tab =>
      if !(live->Array.includes(tab)) {
        drop->Sqlite.run({"tab": tab})
        known->Dict.delete(tab)
      }
    )

    let insert = db->Sqlite.prepare(
      "INSERT INTO tabs (tab, owner, last_used) VALUES ($tab, $owner, $at)",
    )
    let at = now()
    live->Array.forEach(tab =>
      switch known->Dict.get(tab) {
      | Some(_) => ()
      | None =>
        // An opener whose own row is missing means a chain of popups seen out of
        // order; unowned is the honest answer rather than a guess.
        let opener = openedBy->Dict.get(tab)->Option.getOr("")
        let owner = known->Dict.get(opener)->Option.getOr(unowned)
        insert->Sqlite.run({"tab": tab, "owner": owner, "at": at})
        known->Dict.set(tab, owner)
      }
    )
  })

// --- closing ----------------------------------------------------------------

/// Close one tab, keeping the browser's last page alive.
///
/// **The last tab is never closed.** Chrome exits when it loses its final tab,
/// which would take the daemon and the warm session with it. The page is left
/// open and handed to `unowned` instead, so nothing that asked to close it keeps
/// claiming it. Returns whether it was actually closed.
let closeTab = async tab =>
  switch await chrome.contents.liveTabs() {
  | live =>
    if !(live->Array.includes(tab)) {
      forget([tab])
      false
    } else if live->Array.length <= 1 {
      withDb(db =>
        db
        ->Sqlite.prepare("UPDATE tabs SET owner = $owner WHERE tab = $tab")
        ->Sqlite.run({"owner": unowned, "tab": tab})
      )
      false
    } else {
      let closed = await chrome.contents.close(tab)
      forget([tab])
      closed
    }
  | exception _ => false
  }

/// Close these tabs of this session. Returns how many went.
///
/// Only tabs this session owns are candidates: a tab belonging to another
/// session is not reachable, and a named id it does not own is filtered rather
/// than refused, as `closeTabs` was under lanes.
let closeTabs = async tabs => {
  let mine = tabsOf()
  let doomed = tabs->Array.filter(t => mine->Array.includes(t))
  let closed = ref(0)
  for i in 0 to doomed->Array.length - 1 {
    let tab = doomed->Array.getUnsafe(i)
    if await closeTab(tab) {
      closed := closed.contents + 1
    }
  }
  closed.contents
}

/// Close a tab this session owns if it is not the browser's last page.
///
/// What a one-shot `script` calls on the way out. If the tab was already closed
/// by the script itself, or is the keeper, this answers false and the page is
/// gone or unowned -- either way not something the caller can come back to.
let closeOne = async tab => {
  if tabsOf()->Array.includes(tab) {
    await closeTab(tab)
  } else {
    false
  }
}

// --- the sweep --------------------------------------------------------------

/// A tab's idle rule, in one line and as a function of its arguments so the
/// test can cross a 15-minute window without sleeping.
let idlePast = (~lastUsed, ~at) => at -. lastUsed >= Int.toFloat(idleS)

let screenPinned = () =>
  withDb(db => {
    let rows: array<pinnedRow> =
      db->Sqlite.prepare("SELECT pinned FROM screen_claims WHERE pinned != ''")->Sqlite.allBare
    rows->Array.map(r => r.pinned)
  })

let screenClaims = () =>
  withDb(db => {
    let rows: array<sessionRow> =
      db->Sqlite.prepare("SELECT session FROM screen_claims ORDER BY session")->Sqlite.allBare
    rows->Array.map(r => r.session)
  })

/// Kept tabs whose clock has run out.
///
/// Two tabs are held back from the sweep: the tab a screen claim is showing (a
/// human may be mid-captcha on it), and every unowned tab while any claim stands
/// (a tab the human opened themselves during the handoff is one no tool call of
/// ours will ever mark used). Both are facts about a person being in the
/// browser, which is the one thing the idle clock cannot see.
let reapable = (~at=?) => {
  let at = at->Option.getOr(now())
  let pinned = screenPinned()
  let claiming = screenClaims()->Array.length > 0
  withDb(db => {
    let rows: array<usedRow> =
      db->Sqlite.prepare("SELECT tab, owner, last_used FROM tabs")->Sqlite.allBare
    rows
    ->Array.filter(r =>
      !(pinned->Array.includes(r.tab)) &&
      !(claiming && r.owner == unowned) &&
      idlePast(~lastUsed=r.last_used, ~at)
    )
    ->Array.map(r => r.tab)
  })
}

// --- the screen -------------------------------------------------------------
//
// Lanes divided tabs. They do not divide the compositor, the VNC server or the
// viewer window, and `hideBrowser` used to take no arguments and dismiss the
// presenter globally -- so lane A summoning a human for a captcha and lane B
// calling `hideBrowser` thirty seconds later took the window away mid-solve.
//
// So the screen is refcounted: a claim per session, and the viewer comes down
// when the last one goes. A claim names the tab it is showing, and pins that tab
// against the idle sweep for as long as the claim stands.

let claimFor = (id, pinned) =>
  withDb(db =>
    db
    ->Sqlite.prepare(
      "INSERT INTO screen_claims (session, pinned) VALUES ($session, $pinned) \
       ON CONFLICT(session) DO UPDATE SET pinned = excluded.pinned",
    )
    ->Sqlite.run({"session": id, "pinned": pinned})
  )

/// Claim the screen for this session, pinning `pinned` against the sweep.
let claimScreen = (~pinned=?, ()) =>
  claimFor(session(), pinned->Option.getOr(""))

/// Claim the screen for the person at the CLI.
let claimHuman = () => claimFor(human, "")

/// Drop a claim. True when nobody is left holding the screen.
let releaseScreen = id => {
  withDb(db =>
    db
    ->Sqlite.prepare("DELETE FROM screen_claims WHERE session = $session")
    ->Sqlite.run({"session": id})
  )
  screenClaims()->Array.length == 0
}

/// Drop every claim, whoever holds it. True always -- nobody is left.
///
/// The blunt one, and deliberately not reachable from a tool: an agent that
/// takes the window away from another session's human mid-captcha is the failure
/// the refcount exists to prevent, so this is the CLI's alone, behind `--force`,
/// on the same rule that keeps `stop` off the tool list (ticket 057).
let releaseAllScreens = () => {
  withDb(db => db->Sqlite.exec("DELETE FROM screen_claims"))
  true
}

// Whether a pid is alive, behind a seam the tests can replace: a fake session in
/// a unit test is not a real process. Signal 0 asks without sending; a process
/// this user cannot signal answers EPERM, which still means it exists.
let pidAlive = ref(pid =>
  switch killRaw(pid, 0) {
  | _ => true
  | exception _ => false
  }
)

/// Drop claims whose session process is gone.
///
/// Nothing else would: a session has no TTL, and a claim left behind by a client
/// that died holds the viewer up and the idle-browser reap off forever. The
/// human claim is not a session and `Present.dropStaleHumanClaim` owns it.
let dropDeadClaims = () =>
  withDb(db => {
    let rows: array<claimRow> =
      db
      ->Sqlite.prepare(
        "SELECT c.session AS session, s.pid AS pid FROM screen_claims c \
         LEFT JOIN sessions s ON s.id = c.session",
      )
      ->Sqlite.allBare
    let drop = db->Sqlite.prepare("DELETE FROM screen_claims WHERE session = $session")
    rows->Array.forEach(r =>
      if r.session != human {
        switch r.pid->Nullable.toOption {
        | Some(p) if pidAlive.contents(Float.toInt(p)) => ()
        | _ => drop->Sqlite.run({"session": r.session})
        }
      }
    )
  })

/// Reconcile, drop dead screen claims, then collect every kept tab that has
/// been idle past `idleS`. Returns which tabs were closed.
///
/// Opportunistic: run at the top of any call that touches the registry, and by
/// the watchdog's minute tick, so there is no background thread inside a server
/// process.
let sweep = async () =>
  switch await chrome.contents.liveTabs() {
  | live =>
    reconcile(live, await chrome.contents.openers())
    dropDeadClaims()
    let doomed = reapable()
    let closed = []
    for i in 0 to doomed->Array.length - 1 {
      let tab = doomed->Array.getUnsafe(i)
      if await closeTab(tab) {
        closed->Array.push(tab)
      }
    }
    closed
  | exception _ => [] // no daemon, or it is not answering; nothing to reconcile
  }

// --- what the rest of the side asks -----------------------------------------

/// Total pages Chrome holds, and how many are unowned.
///
/// The one number that reveals tabs nobody is using. A caller sees only its own
/// tabs, so without this there is no view anywhere in the tool that shows tabs
/// piling up. A count is a measurement; ids and owners would be a listing, which
/// is the side of the line agents stay off.
let counts = async () =>
  switch await chrome.contents.liveTabs() {
  | live =>
    let dead = withDb(db => {
      let rows: array<tabRow> =
        db->Sqlite.prepare("SELECT tab FROM tabs WHERE owner = $owner")->Sqlite.all({"owner": unowned})
      rows->Array.map(r => r.tab)
    })
    (live->Array.length, dead->Array.filter(t => live->Array.includes(t))->Array.length)
  | exception _ => (0, 0)
  }

/// Sessions that would lose work if Chrome went away now, each with how many
/// live tabs it holds -- what `stop` refuses on (ticket 057) -- or `None` when
/// the question could not be asked.
///
/// Live tabs, not rows: a row for a tab Chrome no longer has is not work, and
/// the sweep that would drop it may not have run. Unowned tabs are excluded:
/// Chrome is launched with `about:blank` and it lands there on the first
/// reconcile, and counting it would mean a refusal that never lifts.
///
/// The callers want opposite readings of the same failure, which is why the
/// answer and the failure are separable at all. `occupied` below is `stop`'s: a
/// wedged browser is the case `stop` exists for, and a check that cannot
/// complete must not be what stands in the way of a human holding `--force`. The
/// reaper wants the other polarity (ticket 076): a clock that cannot *see* that
/// the tabs are gone does not know the browser is idle, and must skip the round
/// rather than kill what it could not inspect -- so it asks here, where `None`
/// means unknown, and unknown never fires.
let occupiedKnown = async () =>
  switch await chrome.contents.liveTabs() {
  | live =>
    let counts = Dict.make()
    withDb(db => {
      let rows: array<tabRow> =
        db
        ->Sqlite.prepare("SELECT tab, owner FROM tabs WHERE owner != $unowned")
        ->Sqlite.all({"unowned": unowned})
      rows->Array.forEach(r =>
        if live->Array.includes(r.tab) {
          counts->Dict.set(r.owner, counts->Dict.get(r.owner)->Option.getOr(0) + 1)
        }
      )
    })
    Some(
      counts
      ->Dict.toArray
      ->Array.toSorted(((a, _), (b, _)) => String.compare(a, b)),
    )
  | exception _ => None
  }

/// The same question, answering `stop`'s reading of it: unknown is empty, so
/// a wedged browser never stands between a human and `--force`.
let occupied = async () => (await occupiedKnown())->Option.getOr([])

/// The freshest touch in the registry: the last moment anyone, in any session,
/// did anything through this side. This is the reaper's whole measurement of
/// idleness (ticket 076).
///
/// Never empty in practice once anything has called: rows are left in place
/// after a session dies, so idle time keeps growing instead of resetting, and a
/// missing answer reads as "just used", which is the direction that cannot reap
/// anything.
let newestTouch = () =>
  withDb(db => {
    let rows: array<touchedRow> =
      db->Sqlite.prepare("SELECT MAX(touched_at) AS touched FROM sessions")->Sqlite.allBare
    rows->Array.get(0)->Option.flatMap(r => r.touched->Nullable.toOption)->Option.getOr(now())
  })

/// Which owners these tabs belong to, as a phrase for a message about a tab the
/// tool had to free.
let ownersOf = (pages: array<Models.target>) => {
  let owners = []
  pages->Array.forEach(p => {
    let who = owner(p.id)->Option.getOr(unowned)
    if !(owners->Array.includes(who)) {
      owners->Array.push(who)
    }
  })
  owners->Array.sort(String.compare)
  let named = owners->Array.map(o => o == unowned ? "an unowned tab" : `session ${o}`)
  named->Array.length > 0 ? named->Array.join(", ") : "no session"
}