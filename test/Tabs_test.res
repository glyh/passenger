// The tab registry, without a browser.
//
// Everything here is the table and its rules; nothing opens Chrome. Ticket 094
// replaced the lane registry this suite used to cover: a tab belongs to the
// session that opened it (or to nobody), kept tabs are swept after `idleS`, and
// the screen is still refcounted per session.
//
// Its oracle was the ported lane cases, kept where they still say something
// about the new model and rewritten where the model changed.

@module("node:fs") external mkdtempSync: string => string = "mkdtempSync"
@module("node:os") external tmpdir: unit => string = "tmpdir"

Config.stateDir := mkdtempSync(tmpdir() ++ "/passenger-tabs-")

// Chrome's target list, without Chrome. Records what was closed.
type fake = {mutable ids: array<string>, mutable closed: array<string>, mutable wedged: bool}

let fake = {ids: [], closed: [], wedged: false}

let seam: Tabs.chromeTabs = {
  liveTabs: async () =>
    fake.wedged
      ? throw(Errors.Passenger({code: DaemonNotRunning, message: "no daemon", detail: None}))
      : fake.ids,
  close: async tab => {
    fake.closed = fake.closed->Array.concat([tab])
    fake.ids = fake.ids->Array.filter(t => t != tab)
    true
  },
  openers: async () => Dict.make(),
}

let base = 1000.0

// Each test starts on an empty table, a fresh browser and one session "a".
let fixture = () => {
  Tabs.clock := (() => base)
  Tabs.chrome := seam
  Tabs.pidAlive := (_ => true)
  Tabs.reset()
  fake.ids = ["T1", "T2", "T3"]
  fake.closed = []
  fake.wedged = false
  Tabs.me := "a"
}

let test = (name, body) =>
  T.test(name, () => {
    fixture()
    body()
  })

let testAsync = (name, body) =>
  T.testAsync(name, async () => {
    fixture()
    await body()
  })

// --- sessions and ownership -------------------------------------------------

test("session ids are minted fresh and reset with the browser", () => {
  Tabs.me := ""
  let first = Tabs.session()
  Tabs.reset()
  Tabs.me := ""
  let second = Tabs.session()
  T.ok(first != second)
})

test("a tab belongs to the session that adopted it", () => {
  Tabs.adopt("T1")
  T.equal(Tabs.tabsOf(), ["T1"])
  T.equal(Tabs.owner("T1"), Some("a"))
  Tabs.me := "b"
  T.equal(Tabs.tabsOf(), [])
  Tabs.adopt("T1")
  T.equal(Tabs.tabsOf(), ["T1"])
  T.equal(Tabs.owner("T1"), Some("b"))
  Tabs.me := "a"
  T.equal(Tabs.tabsOf(), [])
})

test("an unknown tab has no owner", () => {
  T.equal(Tabs.owner("never-seen"), None)
})

test("touch records this session's liveness and the newest activity", () => {
  Tabs.clock := (() => 100.0)
  Tabs.touch()
  T.equal(Tabs.newestTouch(), 100.0)
  Tabs.clock := (() => 150.0)
  Tabs.me := "b"
  Tabs.touch()
  T.equal(Tabs.newestTouch(), 150.0)
})

// --- the idle clock ---------------------------------------------------------

test("idle means `idleS` seconds since the tab was last used", () => {
  Tabs.adopt("T1")
  T.equal(Tabs.reapable(~at=base +. 899.0), [])
  T.equal(Tabs.reapable(~at=base +. 900.0), ["T1"])
})

test("using a tab restarts its clock", () => {
  Tabs.adopt("T1")
  Tabs.clock := (() => base +. 600.0)
  Tabs.used("T1")
  T.equal(Tabs.reapable(~at=base +. 1000.0), [])
  T.equal(Tabs.reapable(~at=base +. 1500.0), ["T1"])
})

test("a claim pins the tab it is showing", () => {
  Tabs.adopt("T1")
  Tabs.adopt("T2")
  Tabs.claimScreen(~pinned="T1", ())
  T.equal(Tabs.reapable(~at=base +. 1000.0), ["T2"])
})

test("while a claim stands, unowned tabs are left alone", () => {
  // A human's own tab during a handoff is never marked used by any call of
  // ours, and it is not the tab the agent pinned. The claim is the one fact
  // that says a person is in the browser.
  Tabs.adopt("T1")
  Tabs.clock := (() => base +. 500.0)
  Tabs.used("T1")
  Tabs.clock := (() => base)
  Tabs.reconcile(["T1", "HUMAN"], Dict.make())
  T.equal(Tabs.owner("HUMAN"), Some(Tabs.unowned))
  Tabs.claimScreen(~pinned="T1", ())
  T.equal(Tabs.reapable(~at=base +. 1000.0), [])
  Tabs.releaseScreen("a")->ignore
  T.equal(Tabs.reapable(~at=base +. 1000.0), ["HUMAN"])
})

testAsync("a dead session's claim is dropped; the human's is not", async () => {
  Tabs.touch()
  Tabs.claimScreen(~pinned="T1", ())
  Tabs.claimHuman()
  Tabs.pidAlive := (_ => false)
  let _ = await Tabs.sweep()
  T.equal(Tabs.screenClaims(), [Tabs.human])
})

testAsync("a sweep closes an idle kept tab", async () => {
  Tabs.adopt("T1")
  Tabs.clock := (() => base +. 901.0)
  T.equal(await Tabs.sweep(), ["T1"])
  T.equal(fake.closed, ["T1"])
  T.equal(Tabs.tabsOf(), [])
})

testAsync("a sweep leaves a tab that is not idle yet", async () => {
  Tabs.adopt("T1")
  Tabs.clock := (() => base +. 400.0)
  T.equal(await Tabs.sweep(), [])
  T.equal(fake.closed, [])
})

testAsync("the last tab in the browser is never closed", async () => {
  // Chrome exits when it loses its final page, taking the daemon and the warm
  // session with it -- so the keeper is handed to nobody rather than closed.
  fake.ids = ["ONLY"]
  Tabs.adopt("ONLY")
  Tabs.clock := (() => base +. 901.0)
  T.equal(await Tabs.sweep(), [])
  T.equal(fake.closed, [])
  T.equal(Tabs.owner("ONLY"), Some(Tabs.unowned))
})

// --- reconciling ------------------------------------------------------------

test("a tab Chrome no longer holds is forgotten", () => {
  Tabs.adopt("GONE")
  Tabs.reconcile([], Dict.make())
  T.equal(Tabs.tabsOf(), [])
  T.equal(Tabs.owner("GONE"), None)
})

test("a popup joins the session that opened it", () => {
  Tabs.adopt("PARENT")
  Tabs.reconcile(["PARENT", "POPUP"], Dict.fromArray([("POPUP", "PARENT")]))
  T.equal(Tabs.owner("POPUP"), Some("a"))
})

test("a tab with no opener is unowned", () => {
  // A human opening tabs during a handoff. Chrome records no opener for them,
  // so there is nothing to trace and guessing would be a heuristic.
  Tabs.reconcile(["HUMAN"], Dict.make())
  T.equal(Tabs.owner("HUMAN"), Some(Tabs.unowned))
})

test("a popup whose opener is unknown is unowned", () => {
  Tabs.reconcile(["POPUP"], Dict.fromArray([("POPUP", "VANISHED")]))
  T.equal(Tabs.owner("POPUP"), Some(Tabs.unowned))
})

test("reconcile leaves settled tabs where they are", () => {
  Tabs.adopt("T1")
  Tabs.reconcile(["T1"], Dict.fromArray([("T1", "SOMETHING")]))
  T.equal(Tabs.owner("T1"), Some("a"))
})

// --- closing ----------------------------------------------------------------

testAsync("closing reaches only this session's tabs", async () => {
  Tabs.adopt("T1")
  Tabs.adopt(~owner="b", "T2")
  T.equal(await Tabs.closeTabs(["T1", "T2"]), 1)
  T.equal(fake.closed, ["T1"])
  T.equal(Tabs.owner("T2"), Some("b"))
})

testAsync("closing when the browser would be emptied keeps the last page", async () => {
  fake.ids = ["ONLY"]
  Tabs.adopt("ONLY")
  T.equal(await Tabs.closeTabs(["ONLY"]), 0)
  T.equal(fake.closed, [])
})

// --- what the screen and the reaper ask --------------------------------------

test("the screen stays up while another session holds it", () => {
  Tabs.claimScreen()
  Tabs.me := "b"
  Tabs.claimScreen()
  T.equal(Tabs.releaseScreen("b"), false)
  T.equal(Tabs.releaseScreen("a"), true)
})

test("releasing a claim nobody holds is not an error", () => {
  T.equal(Tabs.releaseScreen("a"), true)
})

test("claiming twice still needs one release", () => {
  Tabs.claimScreen()
  Tabs.claimScreen()
  T.equal(Tabs.releaseScreen("a"), true)
})

test("the human can hold the screen against a session that never opened one", () => {
  Tabs.claimHuman()
  T.equal(Tabs.releaseScreen("a"), false)
  T.equal(Tabs.releaseScreen(Tabs.human), true)
})

test("force drops every claim, whoever holds it", () => {
  Tabs.claimScreen()
  Tabs.me := "b"
  Tabs.claimScreen()
  Tabs.claimHuman()
  T.equal(Tabs.releaseAllScreens(), true)
  T.equal(Tabs.screenClaims(), [])
})

testAsync("occupied counts live tabs per session and skips unowned", async () => {
  Tabs.adopt("T1")
  Tabs.adopt("T2")
  Tabs.reconcile(["T1", "T2", "T3"], Dict.make())
  T.equal(Tabs.owner("T3"), Some(Tabs.unowned))
  T.equal(await Tabs.occupied(), [("a", 2)])
})

testAsync("occupied ignores rows for tabs Chrome no longer holds", async () => {
  Tabs.adopt("T1")
  fake.ids = fake.ids->Array.filter(t => t != "T1")
  // A row is not work. The sweep that would drop it may not have run.
  T.equal(await Tabs.occupied(), [])
})

testAsync("occupied is empty when Chrome does not answer", async () => {
  Tabs.adopt("T1")
  fake.wedged = true
  // The wedged browser is the case `stop` exists for: a check that cannot
  // complete must not be what stands in its way.
  T.equal(await Tabs.occupied(), [])
})

testAsync("counts reveal open tabs and the unowned ones", async () => {
  Tabs.adopt("T1")
  Tabs.reconcile(["T1", "T2", "HUMAN"], Dict.make())
  fake.ids = ["T1", "T2", "HUMAN"]
  let (open_, unowned) = await Tabs.counts()
  T.equal(open_, 3)
  T.equal(unowned, 2)
})
