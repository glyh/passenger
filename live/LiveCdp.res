// The three runtime primitives `script` cannot work without, against a Chrome
// this check starts itself: Playwright over CDP, `node:vm`, `node:sqlite`.
//
// Not a test, and it cannot be one. It needs a real browser, so it lives in
// `live/` beside the other checks; and unlike them it exists to be run under
// *whatever runtime is installed* -- which nothing under `test/` ever is. The
// floor it enforces is ticket 083's. Measured 2026-10-01: `playwright-core`'s
// `chromium.connectOverCDP` works under Node 24.19.0 and fails under bun
// 1.3.14 -- `Timeout 30000ms exceeded`, from a `ws` connect that never
// completes, because bun's `node:http` client did not emit `'upgrade'` for a
// `101 Switching Protocols`. It works again on 1.4.2. When a runtime or
// packaging change breaks one of these there is no compile error and no
// failing test -- there is a tool that answers every call with a timeout, and
// the first symptom is a caller waiting. So this file exits non-zero when any
// check fails: the floor is machine-observable rather than written down.
//
// It is safe to run beside somebody's live session, which is the only reason it
// is safe to run at all -- port 9222 and the default state dir are somebody
// else's logins. Both go to a spare port and a temp directory before anything
// starts, Chrome runs under its own profile with `--headless=new` (a window on
// the human's desktop every run is a check they stop running, and the fault
// being guarded against is in the CDP pipe, not the renderer), and the Chrome,
// the port and the directory are all gone before this file exits -- on every
// exit path, a failing check included, in `Session.use`'s shape.
//
// The script door is exercised through `Script.execute`, the real entry: it
// takes a page and nothing else, so no Session or Service wiring is faked here.

@module("node:fs") external mkdtempSync: string => string = "mkdtempSync"
@module("node:fs") external rmSync: (string, {..}) => unit = "rmSync"
@module("node:os") external tmpdir: unit => string = "tmpdir"

// The spare port, the way `Sessions_test.pinPort` takes one: bind on 0, read
// what the kernel gave, let it go. `test/` is not importable from here, so
// these four bindings repeat that file's.
type server
@module("node:net") external createServer: unit => server = "createServer"
@send external listen: (server, int, string, unit => unit) => unit = "listen"
@send external closeServer: (server, unit => unit) => unit = "close"
@send external address: server => {"port": int} = "address"

// The page members `Pw` deliberately does not carry -- its comment says its
// looser members are reached only by live checks measuring what they serialise
// to, and that is what these are for.
type bytes
@send external setContent: (Pw.page, string) => promise<unit> = "setContent"
@send external screenshot: Pw.page => promise<bytes> = "screenshot"
@get external byteLength: bytes => int = "length"
@send external textContent: 'locator => promise<Nullable.t<string>> = "textContent"

@val @scope("process") external killPid: (int, string) => unit = "kill"

// Negative pids throughout: `Proc.detach` makes Chrome a session leader, so
// `-pid` is its process group -- and the group is what must die. Killing only
// the leader left the network service writing profile files on its way out,
// which resurrected the temp dir `rmSync` had just removed.
let alive = pid =>
  switch killPid(-pid, "0") {
  | () => true
  | exception _ => false
  }

let signal = (pid, sig) =>
  switch killPid(-pid, sig) {
  | () => ()
  | exception _ => ()
  }

type proc
@val external process: proc = "process"
@set external setExitCode: (proc, int) => unit = "exitCode"

type outcome = Passed(string) | Rejected(string)

type row = {id: int, name: string}

let failures = ref(0)

let describe = e =>
  switch e {
  | Errors.Passenger({code, message, detail}) => Errors.rendered(code, message, detail)
  | JsExn(j) => j->JsExn.message->Option.getOr("threw with no message")
  | _ => "unknown failure"
  }

/// One line per check: `ok` (with what it measured) or `FAIL` (with why).
/// Anything but `ok` counts towards the exit code.
let check = async (name, run) => {
  let line = switch await run() {
  | Passed(detail) => Some(`${name}: ok` ++ (detail == "" ? "" : ` (${detail})`))
  | Rejected(why) => {
      failures := failures.contents + 1
      Some(`${name}: FAIL ${why}`)
    }
  | exception e => {
      failures := failures.contents + 1
      Some(`${name}: FAIL ${describe(e)}`)
    }
  }
  line->Option.forEach(Console.log)
}

/// Checks that could not run count as failures too -- an unrun check is not a
/// passing check, and under the runtime this file exists to catch they would
/// otherwise vanish without a trace.
let notReached = (names, why) =>
  names->Array.forEach(name => {
    failures := failures.contents + 1
    Console.log(`${name}: FAIL (not reached: ${why})`)
  })

let sparePort = async () => {
  let probe = createServer()
  await Promise.make((resolve, _reject) => probe->listen(0, "127.0.0.1", () => resolve()))
  let port = (probe->address)["port"]
  await Promise.make((resolve, _reject) => probe->closeServer(() => resolve()))
  port
}

let main = async () => {
  // Before anything else: never the default state dir, never 9222.
  Config.stateDir := mkdtempSync(tmpdir() ++ "/passenger-livecdp-")
  Config.cdpPort := await sparePort()
  Fs.mkdirp(Config.profileDir())

  // `Browser.start`'s argv, plus `--headless=new` -- not `Browser.start`
  // itself, which would reap stale sessions, reset the tab registry and stand
  // up a sway + wayvnc session this check neither needs nor may disturb.
  let chrome = Proc.detach(
    Config.chromeBin.contents,
    [
      `--remote-debugging-port=${Config.cdpPort.contents->Int.toString}`,
      `--user-data-dir=${Config.profileDir()}`,
      "--no-first-run",
      "--no-default-browser-check",
      "--headless=new",
      "about:blank",
    ],
  )

  // The attach handle, so teardown can detach the way `Session.use` does.
  let browser = ref(None)
  let page = ref(None)

  let runChecks = async () => {
    let up = await Poll.until(~times=40, ~everyMs=250, Targets.isUp)
    await check("chrome (own, headless, spare port)", async () =>
      if up {
        Passed(switch chrome {
        | Some(pid) => `pid ${pid->Int.toString}, answering on ${Config.cdpUrl()}`
        | None => `answering on ${Config.cdpUrl()}`
        })
      } else {
        Rejected(`no answer on ${Config.cdpUrl()} within 10s`)
      }
    )

    // The call the tool makes -- `connectOverCDP`, not `launch()` -- and the
    // endpoint is waited for with the tool's own probe, not a fixed sleep.
    if up {
      await check("connectOverCDP", async () => {
        let attached = await Pw.connectOverCDP(Pw.chromium, Config.cdpUrl())
        browser := Some(attached)
        switch Pw.contexts(attached)->Array.get(0) {
        | None => Rejected("attached, but the browser reports no context")
        | Some(context) =>
          switch Pw.pages(context)->Array.get(0) {
          | Some(p) =>
            page := Some(p)
            Passed(`page ${Pw.url(p)}`)
          | None =>
            let p = await Pw.newPage(context)
            page := Some(p)
            Passed(`opened ${Pw.url(p)}`)
          }
        }
      })
    }

    let pageChecks = [
      ("page setContent + locator read", async () => {
        let p = page.contents->Option.getUnsafe
        await p->setContent("<h1>passenger live cdp</h1>")
        let text = (await Pw.locator(p, "h1")->textContent)->Nullable.toOption->Option.getOr("")
        text == "passenger live cdp" ? Passed(`read ${text}`) : Rejected(`read ${text}`)
      }),
      ("page evaluate", async () => {
        let p = page.contents->Option.getUnsafe
        let n: int = await Pw.evaluate(p, x => x * 2, 21)
        n == 42 ? Passed("42") : Rejected(`got ${n->Int.toString}`)
      }),
      ("page goto + read", async () => {
        let p = page.contents->Option.getUnsafe
        // A data: URL, so this measures the CDP pipe and not someone's network.
        let _ = await p->Pw.goto("data:text/html,<title>cdp-goto</title><p>navigated</p>")
        let title = await Pw.title(p)
        title == "cdp-goto" ? Passed(title) : Rejected(`title ${title}`)
      }),
      ("page screenshot bytes", async () => {
        let p = page.contents->Option.getUnsafe
        // The byte count, not the pixels: binary frames over the CDP pipe catch
        // transport faults that small JSON replies hide.
        let bytes = byteLength(await screenshot(p))
        bytes > 0 ? Passed(`${bytes->Int.toString} bytes`) : Rejected("0 bytes")
      }),
      ("script door (Script.execute)", async () => {
        let p = page.contents->Option.getUnsafe
        let returned: string = await Script.execute("return await Page.title();", p)
        returned == "cdp-goto" ? Passed(returned) : Rejected(`returned ${returned}`)
      }),
    ]

    switch page.contents {
    | Some(_) =>
      // Sequentially: these share one page and one CDP pipe.
      for i in 0 to pageChecks->Array.length - 1 {
        let (name, run) = pageChecks->Array.getUnsafe(i)
        await check(name, run)
      }
    | None =>
      notReached(
        pageChecks->Array.map(((name, _)) => name),
        up ? "connectOverCDP gave no page" : "chrome did not start",
      )
    }

    // Independent of the browser: `node:sqlite`, what the tab registry runs on.
    await check("node:sqlite round-trip", async () => {
      let db = Sqlite.database(":memory:")
      db->Sqlite.exec("CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)")
      db
      ->Sqlite.prepare("INSERT INTO t (id, name) VALUES ($id, $name)")
      ->Sqlite.run({"id": 1, "name": "hello"})
      // Ticket 083's trap is why both halves are asserted: under `bun:sqlite`
      // bare keys like `{"id": ...}` bind nothing, the INSERT writes NULLs and
      // the SELECT returns [] with nothing thrown. `Sqlite` is `node:sqlite`.
      let rows: array<row> = db->Sqlite.prepare("SELECT id, name FROM t")->Sqlite.allBare
      db->Sqlite.close
      if rows->Array.length != 1 {
        Rejected(`${rows->Array.length->Int.toString} rows came back, wanted 1`)
      } else {
        let r = rows->Array.getUnsafe(0)
        r.name == "hello" ? Passed(`id ${r.id->Int.toString}, name ${r.name}`) : Rejected(`name came back ${r.name}`)
      }
    })
  }

  // `Session.use`'s shape: whatever happens above, the attach is dropped and
  // the Chrome this started is killed -- and the throw path is the one nobody
  // remembers, which is exactly why `Session.use` exists.
  let teardown = async () => {
    switch browser.contents {
    | Some(b) =>
      switch await b->Pw.closeBrowser {
      | () => ()
      | exception _ => ()
      }
    | None => ()
    }
    switch chrome {
    | Some(pid) =>
      signal(pid, "SIGTERM")
      if !(await Poll.until(~times=20, ~everyMs=250, async () => !alive(pid))) {
        signal(pid, "SIGKILL")
        ignore(await Poll.until(~times=8, ~everyMs=250, async () => !alive(pid)))
      }
    | None => ()
    }
    rmSync(Config.stateDir.contents, {"recursive": true, "force": true})
  }

  switch await runChecks() {
  | () => ()
  | exception e =>
    // An exception escaping the checks used to end in exit 0: the teardown check
    // below was skipped, so the exit code was never set, and `Promise.ignore` at
    // the bottom swallowed the reason. That is the one outcome this file exists
    // to make impossible -- an unrun check is not a passing check, which is
    // `notReached`'s own rule -- and the paths that reach here (`mkdtempSync`,
    // `Proc.detach`, `Poll.until`) are all "the check could not run".
    failures := failures.contents + 1
    Console.log(`run: FAIL ${describe(e)}`)
  }
  await teardown()

  // Nothing survives the run, and that is a check like the rest -- not a claim.
  await check("teardown (chrome stopped, port free, temp dir gone)", async () => {
    let pidGone = switch chrome {
    | Some(pid) => !alive(pid)
    | None => true
    }
    let problems = []
    if !pidGone {
      problems->Array.push("chrome still alive")
    }
    if await Targets.isUp() {
      problems->Array.push(`port ${Config.cdpPort.contents->Int.toString} still answering`)
    }
    if Fs.existsSync(Config.stateDir.contents) {
      problems->Array.push("temp state dir still on disk")
    }
    problems->Array.length == 0 ? Passed("") : Rejected(problems->Array.join("; "))
  })

  if failures.contents > 0 {
    setExitCode(process, 1)
  }
}

main()->Promise.ignore
