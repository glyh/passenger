// The reaping decision, without a browser and without a clock.
//
// The whole point of `Reaper.decide` being a function of its arguments is
// that the horizon can be crossed here in one line instead of in three
// hours. Nothing in this file spawns anything: the watchdog's lifecycle --
// that it is spawned once, that it exits when Chrome goes, that it pings
// before it tears down -- needs a real browser and lives in
// `live/LiveWatchdog.res`.
//
// New with ticket 077; there is no C# oracle for any of it.

let idle = 100
let blind = Int.toFloat(idle * Reaper.blindMultiple)

// Facts that say "reap it": nothing on screen, no session holding a tab, and
// the last touch older than the horizon. Each case moves one of them.
let at = (
  ~now=1000.0,
  ~newest=1000.0 -. Int.toFloat(idle),
  ~idleStopS=idle,
  ~claims=[],
  ~occupied=Reaper.Known([]),
  ~blindSince=None,
  (),
) => Reaper.decide(~now, ~newest, ~idleStopS, ~claims, ~occupied, ~blindSince)

T.test("fires when the horizon has passed and nothing is held", () =>
  T.equal(at(), Reaper.Fire)
)

T.test("waits a second short of the horizon", () =>
  T.equal(at(~newest=1000.0 -. Int.toFloat(idle) +. 1.0, ()), Reaper.Wait)
)

T.test("a screen claim holds the reap off", () => T.equal(at(~claims=["human"], ()), Reaper.Wait))

T.test("a session with a live tab holds the reap off", () =>
  T.equal(at(~occupied=Reaper.Known([("L1", 1)]), ()), Reaper.Wait)
)

T.test("zero means never, however long it has been idle", () =>
  T.equal(at(~idleStopS=0, ~newest=0.0, ()), Reaper.Wait)
)

// The blind path. Chrome answering nothing is the wedge `stop` exists for,
// and the sighted reap can never fire on it -- so silence itself is the
// evidence, at eight times the horizon.
T.test("silence alone does not fire, however idle", () =>
  T.equal(at(~occupied=Reaper.Unknown, ~newest=0.0, ()), Reaper.Wait)
)

T.test("silence for the blind horizon fires blind", () =>
  T.equal(
    at(~occupied=Reaper.Unknown, ~newest=1000.0 -. blind, ~blindSince=Some(1000.0 -. blind), ()),
    Reaper.FireBlind,
  )
)

T.test("a retry against a wedged browser is use, and holds the blind reap off", () =>
  T.equal(
    at(~occupied=Reaper.Unknown, ~newest=999.0, ~blindSince=Some(1000.0 -. blind), ()),
    Reaper.Wait,
  )
)

T.test("silence shorter than the blind horizon is a stall, not a wedge", () =>
  T.equal(
    at(~occupied=Reaper.Unknown, ~newest=0.0, ~blindSince=Some(999.0), ()),
    Reaper.Wait,
  )
)

T.test("a claim stops even the blind reap", () =>
  T.equal(
    at(
      ~occupied=Reaper.Unknown,
      ~newest=0.0,
      ~blindSince=Some(0.0),
      ~claims=["human"],
      (),
    ),
    Reaper.Wait,
  )
)

// The silence clock itself: started by the first unanswered round, held
// across the ones after it, and cleared the moment Chrome speaks again.
T.test("the first unanswered round starts the silence clock", () =>
  T.equal(Reaper.nextBlindSince(~occupied=Reaper.Unknown, ~current=None, ~now=50.0), Some(50.0))
)

T.test("later unanswered rounds keep the first one's timestamp", () =>
  T.equal(
    Reaper.nextBlindSince(~occupied=Reaper.Unknown, ~current=Some(50.0), ~now=900.0),
    Some(50.0),
  )
)

T.test("one answer clears the silence clock", () =>
  T.equal(Reaper.nextBlindSince(~occupied=Reaper.Known([]), ~current=Some(50.0), ~now=900.0), None)
)

// --- ticket 084: a reap that lands late must say why ----------------------

T.test("a tick below the horizon was not held by anything", () =>
  T.equal(
    Reaper.heldReason(
      ~idleStopS=idle,
      ~idle=10.0,
      ~claims=[],
      ~occupied=Reaper.Known([]),
    ),
    None,
  )
)

T.test("a screen claim past the horizon is named", () =>
  T.equal(
    Reaper.heldReason(
      ~idleStopS=idle,
      ~idle=Int.toFloat(idle),
      ~claims=["human"],
      ~occupied=Reaper.Known([]),
    ),
    Some("1 screen claim(s)"),
  )
)

T.test("live tabs and claims past the horizon are both named", () =>
  T.equal(
    Reaper.heldReason(
      ~idleStopS=idle,
      ~idle=Int.toFloat(idle),
      ~claims=["human"],
      ~occupied=Reaper.Known([("L1", 2), ("L2", 1)]),
    ),
    Some("1 screen claim(s) and 3 live tab(s) in 2 session(s)"),
  )
)

T.test("a browser that stopped answering is named as held too", () => {
  T.equal(
    Reaper.heldReason(
      ~idleStopS=idle,
      ~idle=Int.toFloat(idle),
      ~claims=[],
      ~occupied=Reaper.Unknown,
    ),
    Some("chrome not answering"),
  )
  T.equal(
    Reaper.heldReason(
      ~idleStopS=idle,
      ~idle=Int.toFloat(idle),
      ~claims=["human"],
      ~occupied=Reaper.Unknown,
    ),
    Some("1 screen claim(s) and chrome not answering"),
  )
})

T.test("a tick's wall and monotonic gaps are tracked separately", () => {
  // The shape that can explain 25 minutes: wall time ran while this process's
  // own clock barely moved -- a suspend. A stalled event loop moves both.
  let w = Reaper.startWatch(~now=0.0)
  let w = Reaper.noteTick(~watch=w, ~now=900.0, ~mono=60.0, ~held=None)
  let w = Reaper.noteTick(~watch=w, ~now=2400.0, ~mono=120.0, ~held=None)
  T.equal(w.ticks, 2)
  T.equal(w.maxGapS, 1500.0)
  T.equal(w.maxMonoGapS, 60.0)
  T.equal(w.maxGapAt, Some(2400.0))
})

T.test("a held stretch past the horizon is measured and remembered", () => {
  let w = Reaper.startWatch(~now=0.0)
  let w = Reaper.noteTick(~watch=w, ~now=900.0, ~mono=60.0, ~held=Some("1 screen claim(s)"))
  let w = Reaper.noteTick(~watch=w, ~now=2400.0, ~mono=120.0, ~held=Some("1 screen claim(s)"))
  T.equal(w.heldS, 1500.0)
  T.equal(w.heldBy, Some("1 screen claim(s)"))
})

T.test("a throwing tick is counted and its error kept", () => {
  let w = Reaper.startWatch(~now=0.0)
  let w = Reaper.noteFailure(~watch=w, ~now=60.0, ~mono=60.0, ~error="database is locked")
  T.equal(w.ticks, 1)
  T.equal(w.failures, 1)
  T.equal(w.lastError, Some("database is locked"))
})

T.test("the tombstone carries the facts that attribute a late reap", () => {
  let w = Reaper.startWatch(~now=0.0)
  let w = Reaper.noteTick(~watch=w, ~now=900.0, ~mono=60.0, ~held=Some("1 screen claim(s)"))
  let w = Reaper.noteTick(~watch=w, ~now=2400.0, ~mono=120.0, ~held=Some("1 screen claim(s)"))
  let w = Reaper.noteFailure(~watch=w, ~now=2460.0, ~mono=180.0, ~error="database is locked")
  let note =
    Reaper.noteText(
      ~stopped={
        blind: false,
        idleS: 12300.0,
        decidedAt: 2460.0,
        horizonS: 10800,
        newestTouch: 2460.0 -. 12300.0,
        occupied: Reaper.Known([("L1", 1)]),
        watch: w,
      },
      ~writtenAt=2460.5,
    )
  T.ok(note->String.includes("nobody had used it for 205 min"))
  T.ok(note->String.includes("horizon 10800s"))
  T.ok(note->String.includes("decided 1970-01-01T00:41:00.000Z"))
  T.ok(note->String.includes("written +500ms"))
  T.ok(note->String.includes("1 failed, last error database is locked"))
  T.ok(note->String.includes("max tick gap 25m wall vs 60s mono"))
  T.ok(note->String.includes("held 25m by 1 screen claim(s)"))
  T.ok(note->String.includes("occupied known (1 sessions with live tabs)"))
})
