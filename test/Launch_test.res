// What the nested backend writes before anything starts.
//
// The oracle was `tests/Passenger.Tests/LaunchTests.cs`, all twelve cases; that
// tree is gone with ticket 071 and these are the cases now. `plan`
// is the one part of the launch path that can be checked without a compositor:
// it is a nearly-pure function from the Chrome argv to two generated files and an
// argv, and everything it gets wrong is invisible until a real session comes up
// wrong. Ticket 063 moved it from cage to sway, which split what used to be one
// file into a config and a script that have to agree with each other.
//
// A thirteenth case lived here for as long as two trees did: the assets were
// copied from the C# side's embedded ones, and it compared the copies so an edit
// to one that missed the other failed rather than shipping a session script and
// a sway config that disagree. It was written to delete itself when the C# tree
// went, and ticket 071 took both.

@module("node:fs") external mkdtempSync: string => string = "mkdtempSync"
@module("node:os") external tmpdir: unit => string = "tmpdir"

@val @scope("process") external procEnv: Dict.t<string> = "env"

Config.stateDir := mkdtempSync(tmpdir() ++ "/passenger-launch-")

// The two `wayvnc --version` reports measured on this machine, verbatim (ticket
// 087): the Arch build that segfaults on every connection, and the flake's that
// serves them. Nothing below may depend on which wayvnc this machine happens to
// have -- that is the whole subject of the ticket.
let archWayvnc =
  "wayvnc: v0.10.2-bb83745 (makepkg)\nneatvnc: v1.0.3-783437a (makepkg)\naml: v1.0.0-0-g685035c (makepkg)\n"
let flakeWayvnc = "wayvnc: 0.10.1\nneatvnc: 1.0.1\n"

// A directory of executables of this suite's own, each printing the report it
// was named with. Real processes rather than fixture text in a seam: `plan`
// runs the real `--version` probe, so the fake is what the probe runs. printf
// and not `cat` because some cases below pin PATH to the fake directory alone,
// where there is no `cat` to find -- printf is a shell builtin. The fixture
// reports carry no single quotes.
let fakeBin = reports => {
  let dir = mkdtempSync(tmpdir() ++ "/passenger-fake-")
  reports->Array.forEach(((name, report)) => {
    let path = Fs.join(dir, name)
    Fs.writeFileSync(path, `#!/bin/sh\nprintf '%s' '${report}'\n`)
    Fs.chmodSync(path, 0o755)
  })
  dir
}

// The suite's default wayvnc: a known-good build of its own making, so every
// planned() below is independent of the machine and of PATH.
Config.wayvncBin := Some(Fs.join(fakeBin([("wayvnc", flakeWayvnc)]), "wayvnc"))

let planned = async () => {
  let plan = await Launch.nested.plan(["chrome", "about:blank"])
  (
    plan,
    Fs.readText(NestedSessions.sessionConf())->Option.getOr(""),
    Fs.readText(Launch.sessionSh())->Option.getOr(""),
  )
}

T.testAsync("sway is started on the generated config", async () => {
  let (plan, config, _) = await planned()
  T.equal(plan.argv, ["sway", "-c", NestedSessions.sessionConf()])
  // The script cannot be passed as an argument the way `cage -- script` took it,
  // so the config has to be the thing that starts it.
  T.ok(config->String.includes(`exec ${Launch.sessionSh()}`))
})

T.testAsync("the config and the script name the same output", async () => {
  let (_, config, script) = await planned()
  // Two files now have an opinion about which output exists, and wayvnc serving
  // one that sway did not create is a black screen with everything reporting
  // healthy -- the exact failure this project started from.
  T.ok(config->String.includes(`output ${Launch.output} resolution ${Launch.mode}`))
  T.ok(script->String.includes(`-o ${Launch.output}`))
})

T.testAsync("the compositor is told to go when chrome does", async () => {
  let (_, _, script) = await planned()
  // cage exited with its child and sway does not, so this is the line that keeps
  // a dead Chrome from leaving a live compositor holding the port.
  T.ok(script->String.includes(`wait "$chrome_pid"`))
  T.ok(script->String.includes("swaymsg exit"))
})

T.testAsync("the compositor binds no keys", async () => {
  let (_, config, _) = await planned()
  // sway is here to composite and for nothing else: every key the human presses
  // in a handoff belongs to the browser. sway has no bindings compiled in and
  // `-c` keeps the distribution's config out, so the only way one arrives is
  // someone adding it here.
  //
  // Directives only: a comment is free to name what it promises not to do, and
  // the first version of this test caught the comment saying so.
  let directives =
    config
    ->String.split("\n")
    ->Array.map(l => l->String.trim)
    ->Array.filter(l => l != "" && !(l->String.startsWith("#")))
  ["bindsym", "bindcode", "bindswitch", "bindgesture", "floating_modifier"]->Array.forEach(verb =>
    T.ok(!(directives->Array.some(l => l->String.includes(verb))))
  )
})

T.testAsync("chrome's argv is quoted into the script", async () => {
  let (_, _, script) = await planned()
  // A URL with a shell metacharacter in it is an ordinary URL.
  T.ok(script->String.includes("'chrome' '--ozone-platform=wayland' 'about:blank' &"))
})

T.testAsync("chrome is told which platform it is launching into", async () => {
  let (_, _, script) = await planned()
  // The session serves Wayland and nothing else. Chrome used to be left to work
  // that out, and did -- from a flag the developer's personal chrome-flags.conf
  // happened to supply. On any other host it would have fallen back to X11,
  // meaning Xwayland or nothing at all.
  T.ok(script->String.includes("'--ozone-platform=wayland'"))
})

T.testAsync("the host's chrome flags file is kept out of the session", async () => {
  let (_, _, script) = await planned()
  // The distribution's wrapper splices $XDG_CONFIG_HOME/chrome-flags.conf into
  // argv, so a personal dotfile was deciding what the nested browser was -- down
  // to --touch-events, which a page can read.
  T.ok(script->String.includes(`XDG_CONFIG_HOME="$chrome_config"`))
  T.ok(script->String.includes("chrome-flags.conf"))
  // A mirror, not a blank: the fonts and the fontconfig that picks them are the
  // whole reason this tool runs on the host rather than in a container.
  T.ok(script->String.includes("ln -s"))
})

T.test("the ime is the human's own", () => {
  // Not a second instance: the fcitx5 already running for the human's desktop is
  // asked to serve a session display as well, so the session gets the real
  // config and the real learned dictionary rather than a copy. The call is
  // made when a viewer is presented, not at session start (096/097).
  let args = Launch.imeArgs("wayland-4")
  T.ok(args->Array.join(" ")->String.includes("org.fcitx.Fcitx.Controller1.OpenWaylandConnection"))
  T.ok(args->Array.join(" ")->String.includes("string:wayland-4"))
  T.ok(args->Array.join(" ")->String.includes("--dest=org.fcitx.Fcitx5"))
  T.ok(!(args->Array.join(" ")->String.includes("dbus-run-session")))
  T.ok(!(args->Array.join(" ")->String.includes("XDG_CONFIG_HOME")))
})

T.test("no ime is an ordinary outcome", () => {
  // Asked for none, and none to be had: both are a session that simply cannot
  // compose, which is what every session was before ticket 066.
  T.ok(!Launch.wantsIme("none", ~available=true))
  T.ok(!Launch.wantsIme("fcitx5", ~available=false))
  T.ok(Launch.wantsIme("fcitx5", ~available=true))
})

T.testAsync("the session script does not attach an ime at start", async () => {
  // 096: attaching fcitx5 at session start gave Chrome's main thread a seat
  // capability storm for half an hour. The generated script must carry no
  // OpenWaylandConnection call now; only presenter.present() attaches.
  let (_, _, script) = await planned()
  T.ok(!(script->String.includes("OpenWaylandConnection")))
  T.ok(!(script->String.includes("dbus-send")))
})

T.testAsync("no placeholder survives into what is written", async () => {
  let (_, config, script) = await planned()
  // `{state}` once outlived its only user and reached the disk in the script's
  // very first line -- a redirect into a directory named "{state}", which kills
  // the shell before it can say so. The session came up with a compositor, no
  // browser, and no log to explain it.
  [config, script]->Array.forEach(written =>
    switch written->String.match(%re("/\{[a-z][a-z0-9_]*\}/")) {
    // Named in the failure rather than merely counted, because the useful half
    // of this test is *which* placeholder was never substituted.
    | Some(m) => T.equal(m->Array.get(0)->Option.getOr(None), None)
    | None => T.ok(true)
    }
  )
})

T.testAsync("the session keeps a log", async () => {
  let (_, _, script) = await planned()
  // Everything the session said about itself used to go to /dev/null, which is
  // how a wayvnc that could not bind and a compositor that refused to exit both
  // passed for a healthy session.
  T.ok(script->String.includes("session.log"))
  T.ok(script->String.includes("swaymsg exit || echo"))
})

T.testAsync("the script is executable", async () => {
  let _ = await planned()
  T.ok(Launch.isExecutable(Launch.sessionSh()))
})

T.testAsync("a control socket path the kernel cannot take is refused", async () => {
  // A unix socket path lives in `sun_path`, 108 bytes on Linux with the NUL
  // counted, and one byte past that wayvnc dies with "File name too long" into
  // a pipe nobody reads -- the session then reports itself fine with a
  // compositor and no VNC at all (ticket 064). So the plan refuses the path
  // instead of composing files nothing can bind.
  let saved = Config.stateDir.contents
  let deep = saved ++ "/" ++ String.repeat("deep", 30)
  Config.stateDir := deep
  // Pinned to a five-digit port so the length the refusal names is knowable
  // here: `freePort` scans upward from this, and every port it can land on has
  // the same width. Restored before anything asserts, so a failed assertion
  // cannot leave a mutated config for the cases after this one.
  let savedPort = Config.vncPort.contents
  Config.vncPort := 25900
  let outcome = switch await planned() {
  | _ => None
  | exception Errors.Passenger({code, message}) => Some((code, message))
  }
  Config.stateDir := saved
  Config.vncPort := savedPort
  switch outcome {
  | None => T.ok(false) // the plan accepted a path no one can bind
  | Some((code, message)) =>
    T.equal(code, SocketPathTooLong)
    // The two numbers and the code, and no prose: wording is free to change.
    // The length is checked against the composed path -- deep ++ "/" ++
    // "wayvnc-" ++ five digits ++ ".sock" is 18 bytes past the state dir.
    T.ok(message->String.includes("107"))
    T.ok(message->String.includes(Int.toString(String.length(deep) + 18)))
  }
})

T.testAsync("a control socket path long only in bytes is refused", async () => {
  // The same refusal, aimed at the unit it is measured in: `sun_path` is bytes,
  // so the kernel counts the UTF-8 length, while `String.length` counts code
  // units -- a path of CJK directories is up to three bytes per code unit and
  // sails past 107 while its code-unit length says it is fine (ticket 064).
  // This path is exactly that split: under the limit by code units, over it by
  // bytes.
  let saved = Config.stateDir.contents
  let deep = saved ++ "/" ++ String.repeat("文档", 15)
  Config.stateDir := deep
  // Pinned for the same reason as above, and restored before anything asserts.
  let savedPort = Config.vncPort.contents
  Config.vncPort := 25900
  let outcome = switch await planned() {
  | _ => None
  | exception Errors.Passenger({code, message}) => Some((code, message))
  }
  Config.stateDir := saved
  Config.vncPort := savedPort
  // The split between the two measures is the whole point of the case, so it
  // is asserted: a path over the limit by both proves nothing here.
  T.ok(String.length(deep) + 18 <= 107)
  switch outcome {
  | None => T.ok(false) // the plan accepted a path no one can bind
  | Some((code, message)) =>
    T.equal(code, SocketPathTooLong)
    T.ok(message->String.includes("107"))
    T.ok(message->String.includes(Int.toString(Node.byteLength(deep) + 18)))
  }
})

// --- which wayvnc runs (ticket 087) ---------------------------------------

T.test("the version parser reads the two reports measured on this machine", () => {
  T.equal(Launch.neatvncVersion(archWayvnc), Some("1.0.3"))
  T.equal(Launch.neatvncVersion(flakeWayvnc), Some("1.0.1"))
})

T.test("the deny-list refuses exactly the neatvnc releases carrying the bug", () => {
  T.equal(Launch.neatvncVersion(archWayvnc)->Option.map(Launch.neatvncRefused), Some(true))
  T.equal(Launch.neatvncVersion(flakeWayvnc)->Option.map(Launch.neatvncRefused), Some(false))
  // The upstream fix 8e0d2260 is in no release, and 1.0.2 and 1.0.3 are the
  // releases known to carry the crash. Everything else is not this policy's
  // business.
  T.ok(Launch.neatvncRefused("1.0.2"))
  T.ok(!Launch.neatvncRefused("1.0.4"))
  // Fails open: a report that names no neatvnc release is not a refusal.
  T.equal(Launch.neatvncVersion(""), None)
  T.equal(Launch.neatvncVersion("banana"), None)
})

let restorePath = savedPath => procEnv->Dict.set("PATH", savedPath->Option.getOr(""))

T.testAsync("the script runs the resolved wayvnc, not the bare word", async () => {
  // The regression this ticket is about: the script ran bare `wayvnc`, so which
  // build served the session was decided by the PATH of whatever spawned the
  // server, and decided wrongly for two sessions running. With no override the
  // resolved PATH answer is what must reach the script -- as the absolute path
  // a reader of the generated script can see and question.
  let saved = Config.wayvncBin.contents
  let savedPath = procEnv->Dict.get("PATH")
  let dir = fakeBin([("wayvnc", flakeWayvnc)])
  Config.wayvncBin := None
  procEnv->Dict.set("PATH", dir)
  let (_, _, script) = await planned()
  Config.wayvncBin := saved
  restorePath(savedPath)
  T.ok(script->String.includes(`'${Fs.join(dir, "wayvnc")}' --render-cursor`))
  T.ok(!(script->String.includes("wayvnc --render-cursor")))
})

T.testAsync("PASSENGER_WAYVNC names the wayvnc the script runs", async () => {
  // The override is opt-in and names one build exactly (the shape
  // PASSENGER_CHROME has). Writing it into the script is the only thing that
  // makes it do anything: without the substitution the script would run the
  // PATH's wayvnc whatever the override said.
  let saved = Config.wayvncBin.contents
  let named = Fs.join(fakeBin([("named-vnc", flakeWayvnc)]), "named-vnc")
  Config.wayvncBin := Some(named)
  let (_, _, script) = await planned()
  Config.wayvncBin := saved
  T.ok(script->String.includes(`'${named}' --render-cursor`))
})

T.testAsync("a good version passes", async () => {
  // The flake's measured build: wayvnc 0.10.1 over neatvnc 1.0.1, which serves
  // connections rather than segfaulting on them.
  let saved = Config.wayvncBin.contents
  let good = Fs.join(fakeBin([("wayvnc", flakeWayvnc)]), "wayvnc")
  Config.wayvncBin := Some(good)
  let outcome = switch await planned() {
  | _ => None
  | exception Errors.Passenger({message}) => Some(message)
  }
  Config.wayvncBin := saved
  switch outcome {
  | None => T.ok(true) // the plan accepted the build that serves connections
  | Some(message) =>
    T.ok(false) // and refused a working build anyway
    ignore(message)
  }
})

T.testAsync("a --version report nothing reads passes", async () => {
  // Ruling 3, failing open: the deny-list refuses what it recognises and
  // nothing else, because the opt-in override will be pointed at wrappers and
  // at other VNC servers that print nothing at all. Refusing those would turn
  // the escape hatch into a way to brick the tool.
  let saved = Config.wayvncBin.contents
  let nonsense = Fs.join(fakeBin([("wayvnc", "banana\n")]), "wayvnc")
  Config.wayvncBin := Some(nonsense)
  let s1 = switch await planned() {
  | (_, _, script) => Some(script)
  | exception _ => None
  }
  let silent = Fs.join(fakeBin([("wayvnc", "")]), "wayvnc")
  Config.wayvncBin := Some(silent)
  let s2 = switch await planned() {
  | (_, _, script) => Some(script)
  | exception _ => None
  }
  Config.wayvncBin := saved
  T.equal(s1->Option.map(s => s->String.includes(`'${nonsense}' --render-cursor`)), Some(true))
  T.equal(s2->Option.map(s => s->String.includes(`'${silent}' --render-cursor`)), Some(true))
})

T.testAsync("a known-bad neatvnc refuses the plan", async () => {
  // The Arch build, measured: wayvnc 0.10.2 over neatvnc 1.0.3 segfaults
  // during the WebSocket upgrade on every connection, before one RFB byte.
  let saved = Config.wayvncBin.contents
  let bad = Fs.join(fakeBin([("wayvnc", archWayvnc)]), "wayvnc")
  Config.wayvncBin := Some(bad)
  let outcome = switch await planned() {
  | _ => None
  | exception Errors.Passenger({code, message}) => Some((code, message))
  }
  Config.wayvncBin := saved
  switch outcome {
  | None => T.ok(false) // the plan accepted a build that segfaults on connect
  | Some((code, message)) =>
    T.equal(code, WayvncUnusable)
    // The version, the reason and the remedy -- the three facts whose absence
    // cost two sessions to work out what was wrong (ticket 087).
    T.ok(message->String.includes("neatvnc 1.0.3"))
    T.ok(message->String.includes("PASSENGER_WAYVNC"))
  }
})

T.testAsync("an override naming nothing refuses the plan", async () => {
  // Ruling 1: an override that does not resolve refuses. It must not quietly
  // fall back to the PATH one -- silently ignoring the override is the same
  // class of bug as silently taking the wrong build.
  let saved = Config.wayvncBin.contents
  let empty = fakeBin([])
  Config.wayvncBin := Some(Fs.join(empty, "wayvnc"))
  let outcome = switch await planned() {
  | _ => None
  | exception Errors.Passenger({code, message}) => Some((code, message))
  }
  Config.wayvncBin := saved
  switch outcome {
  | None => T.ok(false) // the plan ran a wayvnc the override did not name
  | Some((code, message)) =>
    T.equal(code, WayvncUnusable)
    T.ok(message->String.includes("PASSENGER_WAYVNC"))
  }
})

T.test("availability is about existence, never about which build", () => {
  // Ruling 4: a known-bad wayvnc must not make `nested.available()` false --
  // that refuses nothing, it hands the job to the next backend and the session
  // comes up without its screen (a hidden start, as CANNOT_HIDE blaming the
  // wrong thing). The refusal is `plan`'s, pinned above.
  let saved = Config.wayvncBin.contents
  let savedPath = procEnv->Dict.get("PATH")
  Config.wayvncBin := None
  procEnv->Dict.set("PATH", fakeBin([("sway", ""), ("swaymsg", ""), ("wayvnc", archWayvnc)]))
  let badPresent = Launch.nested.available()
  // A missing wayvnc keeps today's answer: not available, fall back.
  procEnv->Dict.set("PATH", fakeBin([("sway", ""), ("swaymsg", "")]))
  let missing = Launch.nested.available()
  // A named override that resolves to nothing is left for `plan` to refuse by
  // name; answering false here would bury that under CANNOT_HIDE's wrong cause.
  Config.wayvncBin := Some(Fs.join(fakeBin([]), "wayvnc"))
  let namedMissing = Launch.nested.available()
  Config.wayvncBin := saved
  restorePath(savedPath)
  T.ok(badPresent) // the known-bad build still selects the backend
  T.ok(!missing) // and a missing one still does not
  T.ok(namedMissing) // a bad override reaches `plan`, which names it
})
