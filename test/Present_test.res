// What the VNC endpoint is measured to be, and what the presenters do when the
// measurement is "dead" (ticket 086).
//
// No C# oracle: this module never had a suite of its own, and the bug is newer
// than the port anyway. What is under test is the half of the handoff a human
// pays for -- the difference between "the session plans to serve VNC on this
// port" and "something is listening" -- which used to be no difference at all:
// wayvnc segfaulted eighty-two minutes into a live session, and every call a
// human's agent makes (`showBrowser`, `browserStatus`) reported the screen as
// working while the viewer sat on "reconnecting".
//
// State is redirected to a temp dir for the reason Sessions_test gives: a test
// that read the developer's real session record would assert against a machine
// it does not own.
//
// Liveness used to be stubbed here -- `NestedSessions.alive := (_ => true)` beside
// every case, so a record would read as a live session without a compositor to
// wait for. Ticket 089 made those lines no-ops: liveness moved off the record's
// pids to observing who holds the browser profile, and `vncProbe` does not
// consult liveness at all -- `Absent` is "no record at all". So the stubs are
// deleted rather than left to mislead, and the case about a gone browser says
// so with its pids.

@module("node:fs") external mkdtempSync: string => string = "mkdtempSync"
@module("node:os") external tmpdir: unit => string = "tmpdir"

Config.stateDir := mkdtempSync(tmpdir() ++ "/passenger-present-")

type server
@module("node:net") external createServer: unit => server = "createServer"
@send external listen: (server, int, string, unit => unit) => unit = "listen"
@send external closeServer: (server, unit => unit) => unit = "close"
@send external address: server => {"port": int} = "address"

/// A port nothing holds, for the sessions that are supposed to find it dead.
let freePort = async () => {
  let probe = createServer()
  await Promise.make((resolve, _reject) => probe->listen(0, Config.vncHost.contents, () => resolve()))
  let port = (probe->address)["port"]
  await Promise.make((resolve, _reject) => probe->closeServer(() => resolve()))
  port
}

/// A session record naming `port`, in the session script's own spelling.
///
/// Pids are parameters because one case here is about a browser pid that has
/// gone; the rest name `1` and nothing reads them -- liveness is not the
/// record's to say any more (ticket 089).
let writeRecord = (~chromePid=1, ~compositorPid=1, ~vncPid, ~port) => {
  Fs.mkdirp(Config.stateDir.contents)
  Fs.writeFileSync(
    NestedSessions.sessionFile(),
    [
      `compositor_pid=${compositorPid->Int.toString}`,
      `chrome_pid=${chromePid->Int.toString}`,
      `vnc_pid=${vncPid->Int.toString}`,
      `vnc_host=${Config.vncHost.contents}`,
      `vnc_port=${port->Int.toString}`,
      `ctl_socket=${NestedSessions.ctlSocket(port)}`,
      "wayland_display=wayland-test",
    ]->Array.join("\n"),
  )
}

let clean = () => {
  Fs.delete(NestedSessions.sessionFile())
  NestedSessions.coredumpDir := "/var/lib/systemd/coredump"
}

/// What a call did when it refused, as data rather than as a throw.
let refusalOf = async call =>
  switch await call {
  | _ => None
  | exception Errors.Passenger({code, message, detail}) => Some((code, message, detail))
  }

/// What `requireVnc` did -- the one refusal every presenter shares.
let refusal = () => refusalOf(Present.requireVnc())

T.testAsync("with no session there is no VNC endpoint at all", async () => {
  clean()
  // `none`, not `dead`: nothing was ever planned, so there is nothing to
  // mourn -- and nothing to refuse, which is the presenters' own case.
  T.equal(await Present.vncState(), "none")
  await Present.requireVnc()
})

T.testAsync("a recorded session whose port nothing answers is dead", async () => {
  clean()
  let port = await freePort()
  writeRecord(~vncPid=4242, ~port)
  T.equal(await Present.vncState(), "dead")
  // Refused, and the refusal names the endpoint it would have handed over.
  switch await refusal() {
  | None => T.ok(false) // a dead endpoint was presented as a working handoff
  | Some((code, message, detail)) =>
    T.equal(code, VncNotServing)
    T.ok(message->String.includes(port->Int.toString))
    let d = detail->Option.getOr("")
    T.ok(d->String.includes("4242")) // the pid that is gone
    T.ok(d->String.includes("session.log")) // where whatever it said would be
  }
})

T.testAsync("a recorded session with something listening is serving", async () => {
  clean()
  let held = createServer()
  await Promise.make((resolve, _reject) => held->listen(0, Config.vncHost.contents, () => resolve()))
  let port = (held->address)["port"]
  writeRecord(~vncPid=4242, ~port)
  T.equal(await Present.vncState(), `serving ${Config.vncHost.contents}:${port->Int.toString}`)
  // The one case where a viewer URL is a promise the tool can keep.
  await Present.requireVnc()
  await Promise.make((resolve, _reject) => held->closeServer(() => resolve()))
})

T.testAsync("a dead wayvnc with a core to its name says it crashed", async () => {
  // A segfault writes no stderr, so the session log -- drained since ticket
  // 066 -- says nothing about it, and the process table says only "gone". The
  // core file's name is the one place the death is named, and naming it is
  // what turns "VNC is missing" into "VNC is missing because it crashed".
  clean()
  let port = await freePort()
  writeRecord(~vncPid=4242, ~port)
  let cores = mkdtempSync(tmpdir() ++ "/passenger-cores-")
  Fs.writeFileSync(Fs.join(cores, "core.wayvnc.1000.39be04cd.4242.1791022620000000.zst"), "core")
  NestedSessions.coredumpDir := cores
  switch await refusal() {
  | None => T.ok(false)
  | Some((code, _, detail)) =>
    T.equal(code, VncNotServing)
    T.ok(detail->Option.getOr("")->String.includes("crashed"))
  }
  clean()
})

T.testAsync("a core from an earlier wayvnc is not this one's cause", async () => {
  // The false attribution this check was first written with: any
  // `core.wayvnc.*` file is a file an earlier crash left behind, and naming it
  // blames this death on that one. Two waysvnc dying at different times is the
  // ordinary case on a machine that leaves its cores around.
  clean()
  let port = await freePort()
  writeRecord(~vncPid=4242, ~port)
  let cores = mkdtempSync(tmpdir() ++ "/passenger-cores-")
  Fs.writeFileSync(Fs.join(cores, "core.wayvnc.1000.39be04cd.787512.1791022620000000.zst"), "core")
  NestedSessions.coredumpDir := cores
  switch await refusal() {
  | None => T.ok(false)
  | Some((code, _, detail)) =>
    T.equal(code, VncNotServing)
    T.ok(!(detail->Option.getOr("")->String.includes("crashed")))
  }
  clean()
})

T.testAsync("a dead wayvnc with no core says less, not nothing", async () => {
  // The clause is conditional on the evidence existing: on a machine with no
  // systemd-coredump, or a wayvnc that exited cleanly, the refusal is the
  // same refusal without the crash -- an invented cause is the same lie.
  clean()
  let port = await freePort()
  writeRecord(~vncPid=4242, ~port)
  NestedSessions.coredumpDir := mkdtempSync(tmpdir() ++ "/passenger-cores-")
  switch await refusal() {
  | None => T.ok(false)
  | Some((code, _, detail)) =>
    T.equal(code, VncNotServing)
    T.ok(!(detail->Option.getOr("")->String.includes("crashed")))
  }
  clean()
})

T.testAsync("a record whose browser pid has gone reads dead, not none", async () => {
  // Ticket 089's state: a readable record whose pids are all gone, with
  // nothing answering its port. This used to report `none` -- which 086's
  // Answer fixes as "no nested session at all", said about a machine that has
  // one -- because `vncProbe` judged the record through
  // `NestedSessions.live()`, and a gone browser pid made that `None`. `none` is
  // now no record at all; a record is a session, and this one's endpoint is
  // dead. 4194304 is the pid Sessions_test calls "a pid that is not there".
  clean()
  let port = await freePort()
  writeRecord(~chromePid=4194304, ~compositorPid=4194304, ~vncPid=4194304, ~port)
  T.equal(await Present.vncState(), "dead")
  switch await refusal() {
  | None => T.ok(false) // the 089 misreport: a dead endpoint and no refusal
  | Some((code, message, detail)) =>
    T.equal(code, VncNotServing)
    T.ok(message->String.includes(port->Int.toString))
    let d = detail->Option.getOr("")
    T.ok(d->String.includes("4194304")) // the gone pid, named as a hint
    T.ok(d->String.includes("session.log"))
  }
  clean()
})

T.testAsync("a handoff on that state says VNC_NOT_SERVING, not NO_PRESENTER", async () => {
  // The cost of the misreport: `window.present` got past its VNC check and
  // threw NO_PRESENTER, "no live browser session" -- a false cause on a machine
  // whose browser was answering `script` calls, and a message whose one remedy
  // (start a fresh browser) cannot help. `requireVnc` already runs first and
  // can now throw here; the ordering has never once been exercised, so it is
  // asserted.
  clean()
  let port = await freePort()
  writeRecord(~chromePid=4194304, ~compositorPid=4194304, ~vncPid=4194304, ~port)
  // So that any path past `requireVnc` refuses rather than opening a window on
  // the developer's desktop -- and fails this test by throwing the wrong code.
  Config.viewerBrowser := Some("no-such-browser")
  switch await refusalOf(Present.window.present()) {
  | None => T.ok(false) // presented something from a session nothing serves
  | Some((code, message, _)) =>
    T.equal(code, VncNotServing)
    T.ok(!(message->String.includes("no live browser session")))
  }
  Config.viewerBrowser := None
  clean()
})
