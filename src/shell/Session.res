// Imperative shell: attaching Playwright to the running Chrome, and handing
// back pages.
//
// The C# side wrote this as a class with an `OpenAsync` factory and
// `IAsyncDisposable`, because attaching is async and a constructor cannot be.
// Here it is a record and a set of functions, which is the same shape with the
// ceremony removed -- `open_` is the factory, `dispose` is the `await using`.
//
// Two things the .NET port carried do not survive, and both are the runtime
// rather than the design:
//
//   * There is no driver process. .NET's Playwright talks to a Node driver it
//     spawns, so a wedged attach could be cleared by disposing the driver and
//     making a new one (`RestartDriverAsync`). Here Playwright *is* the process,
//     so there is nothing to restart -- what has to be released instead is the
//     abandoned attach itself, and the only handle on it is the deadline
//     Playwright takes.
//   * That deadline is worth passing here where it was not worth passing there.
//     Ticket 012 measured .NET's `ConnectOverCDPAsync` timeout not being honoured
//     by a driver already wedged mid-attach; in this runtime the same option is
//     a `progress.race` in the same process, with cleanup that closes the CDP
//     transport when it aborts. That is a reading of the library, not a
//     measurement against a wedged tab, so our own race stays as the thing that
//     guarantees this function returns.

type t = {browser: Pw.browser, context: Pw.context}

/// Our own deadline, independent of whatever the library does with its own.
exception Timeout

/// One attach attempt, bounded.
///
/// The timer is cleared on both exits rather than left to fire into a settled
/// race. An uncleared one holds the event loop open for the whole attach budget
/// after a fast attach has already answered, which is invisible in a long-lived
/// server and would hang a one-shot script for fifteen seconds.
let connect = async () => {
  let ms = Config.attachTimeoutS.contents * 1000
  let timer = ref(None)
  let deadline = Promise.make(
    (_resolve, reject) => timer := Some(Timers.setTimeout(() => reject(Timeout), ms)),
  )
  let clear = () => timer.contents->Option.forEach(Timers.clearTimeout)
  let attaching = Pw.connectOverCDPWith(Pw.chromium, Config.cdpUrl(), {timeout: ms})
  try {
    let browser = await Promise.race([attaching, deadline])
    clear()
    browser
  } catch {
  | e =>
    clear()
    throw(e)
  }
}

/// Attach -- and if a stuck tab is holding the attach open, free it.
///
/// Attaching initialises every tab that is already open and waits for all of
/// them. So one tab left mid-navigation used to hang every later call, forever,
/// and every entry point into this tool starts with an attach: the whole thing
/// bricked until a human found the tab. Measured at 75s and still counting.
///
/// The rescue cannot use Playwright, since Playwright is what is stuck. It goes
/// to the browser process directly instead (see `Targets`), and stops the
/// pending navigation rather than closing the tab -- whatever document that tab
/// already had is usually the one a human was reading.
///
/// Two shapes of tab do this, and they need different remedies; `Targets` holds
/// the difference. Both are freed here, and neither is closed.
let attach = async () =>
  switch await connect() {
  | browser => browser
  | exception Timeout =>
    let stuck = await Targets.unstick()
    if stuck->Array.length > 0 {
      // Ownership is partitioned, not availability: one attach initialises
      // every open tab, so a tab wedged in any session hangs every session, and
      // freeing it can stop a navigation another session is in the middle of.
      // Ticket 012 closed on exactly that trade, a year before lanes existed. It
      // cannot be prevented while one profile means one Chrome -- so it is said
      // out loud instead, and a session whose call died learns why.
      //
      // stderr, not stdout: this process speaks JSON-RPC on stdout and a stray
      // line there is a protocol error, not a log.
      Console.error(`   freed a wedged tab in ${Tabs.ownersOf(stuck)}`)
    }

    switch await connect() {
    | browser => browser
    | exception Timeout =>
      throw(
        Errors.Passenger({
          code: AttachTimeout,
          message: `could not attach to chrome within ${Config.attachTimeoutS.contents->Int.toString}s, twice`,
          // Says what was *checked*, not what is therefore true. The old line
          // asserted the negative -- "so this is something else" -- on the
          // strength of a probe that knew about one of the two wedges, and sent
          // callers to `passenger stop`, which throws away the warm logged-in
          // session this whole tool exists to keep (ticket 042).
          detail: Some(
            stuck->Array.length > 0
              ? `stuck in ${Tabs.ownersOf(stuck)}: ` ++
                stuck->Array.map(p => p.Models.url)->Array.join(", ")
              : "every tab answered its renderer probe and every one of them " ++
                "holds a document, so neither wedge this knows how to free is " ++
                "present; `browserStatus` says what is open, and asking the " ++
                "human to run `Passenger.Mcp stop` restarts chrome at the cost " ++
                "of the warm session",
          ),
        }),
      )
    }
  }

let open_ = async () => {
  if !(await Targets.isUp()) {
    // No remedy, because there is no command that is one. The daemon starts on
    // demand at every tool, so reaching this means the start failed or Chrome
    // died mid-call -- ticket 057, which deleted the `serve` this line used to
    // name.
    Errors.fail(DaemonNotRunning, `chrome is not answering on ${Config.cdpUrl()}`)
  }

  let browser = await attach()
  switch browser->Pw.contexts->Array.get(0) {
  | Some(context) => {browser, context}
  | None =>
    // `Contexts[0]` on the C# side, unchecked, and the port carried the index
    // across. An attach with no context should not be possible -- a CDP connect
    // adopts the browser's default one -- but "should not be possible" read as
    // `undefined` here, and every later call died on a property of nothing
    // rather than on the thing that was actually wrong.
    // Detached by hand rather than through `dispose`, which wants the record
    // this branch is the failure to build.
    switch await browser->Pw.closeBrowser {
    | () => ()
    | exception _ => ()
    }
    Errors.fail(
      DaemonNotRunning,
      "chrome answered but exposed no browser context",
      ~detail="the daemon is up and refusing to hand over its default context; " ++
      "`browserStatus` says what is open, and restarting chrome is the remedy",
    )
  }
}

/// The tab's CDP id -- the handle a caller holds between calls.
///
/// Not the Playwright page object, which lives only as long as this attach, and
/// not the URL, which changes under a script's feet.
let targetId = async (session, page) => {
  let cdp = await session.context->Pw.newCDPSession(page)
  (await cdp->Pw.send("Target.getTargetInfo"))
  ->JSON.Decode.object
  ->Option.flatMap(o => o->Dict.get("targetInfo"))
  ->Option.flatMap(t => t->JSON.Decode.object)
  ->Option.flatMap(o => o->Dict.get("targetId"))
  ->Option.flatMap(v => v->JSON.Decode.string)
  ->Option.getOr("")
}

/// A fresh tab, owned by this session.
///
/// Every `script` with no `tab` gets its own page. It used to reuse an
/// `about:blank` it already owned, which saved a page creation and handed two
/// concurrent callers of one session the same blank tab if their calls
/// overlapped -- the collision session-scoped reuse was written to prevent. With a
/// one-shot page closed on return (ticket 094) the cost of a fresh one is one
/// page load, and no caller can ever be given a tab another is driving.
let newPage = async session => {
  let opened = await session.context->Pw.newPage
  Tabs.adopt(await targetId(session, opened))
  opened
}

/// The tab a call named, if this session may drive it, else a fresh one.
///
/// Ownership is checked before the browser is: a tab belonging to another
/// session and a tab that never existed have to be the same answer, or the
/// refusal itself tells the caller that somebody else is holding something. An
/// unowned tab -- one a human opened during a handoff -- is driveable by whoever
/// knows its id, the junk drawer `orphan` used to be.
let pageFor = async (session, tab) =>
  switch tab {
  | None => await newPage(session)
  | Some(tab) =>
    let ownedHere = switch Tabs.owner(tab) {
    | Some(owner) => owner == Tabs.session() || owner == Tabs.unowned
    | None => false
    }
    if !ownedHere {
      throw(Errors.tabNotFound(~tab, ~openTabs=Tabs.tabsOf()))
    }

    let found =
      await session.context
      ->Pw.pages
      ->Poll.find(async candidate => (await targetId(session, candidate)) == tab)

    switch found {
    // Closed, or from a browser that has restarted since. Either way the caller
    // is holding a handle to something gone, and needs to know which of its own
    // tabs there are rather than a bare failure.
    | None => throw(Errors.tabNotFound(~tab, ~openTabs=Tabs.tabsOf()))
    | Some(page) => page
    }
  }

/// Detach only. Closing the browser would kill the daemon and throw away the
/// session we went to the trouble of warming up.
let dispose = async session =>
  switch await session.browser->Pw.closeBrowser {
  | () => ()
  | exception _ => ()
  }

/// Attach, do something, and detach whatever happens.
///
/// **The C# side got this from the language and the port silently lost it.**
/// There it was `await using Session session = await Session.OpenAsync()`, and
/// `IAsyncDisposable` guaranteed the detach on every exit including a throw.
/// ReScript has no `using`, so each caller was left to remember -- and the throw
/// path is exactly the one nobody remembers.
///
/// Measured before this existed: five `script` calls naming a tab the session does
/// not own took the connection count to Chrome from 3 to 10. `pageFor` refuses
/// with TAB_NOT_FOUND, the refusal travels past the `dispose` at the bottom of
/// the caller, and the attach stays open forever. Every wrong tab id leaked one.
///
/// So the detach is not a line a caller writes any more; it is this function.
let use = async body => {
  let session = await open_()
  switch await body(session) {
  | result =>
    await dispose(session)
    result
  | exception failure =>
    await dispose(session)
    throw(failure)
  }
}
