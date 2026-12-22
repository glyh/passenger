// MCP frontend: the tools, and the whole surface there is.
//
// Two things shape the tool design, and both survive from the C# door:
//
// 1. Handoff does not block by default. A tool call that hangs for five minutes
//    while someone finds a captcha is a bad citizen, so a blocked page returns
//    immediately and the agent decides what to do -- typically ask the user,
//    then call again once they have solved it.
// 2. The daemon starts on demand. A human runs it first; an agent should not
//    have to know that.
//
// The descriptions here carry the *call contract* and nothing else. Operating
// knowledge -- what `blocked` misses, how to recognise a wall, that a read is
// one screen, how to read a page at all -- lives in the `using-passenger`
// skill, shipped from this repo under `skills/`. It used to live here too, and
// six skills in the owner's notes had hand-copied it by the time anyone
// noticed; ticket 032 found that a docstring and those instructions arrive on
// the same event, so a second copy here buys nothing and drifts.
//
// **What the port costs at this door.** The C# side generated the schema from
// the method signature -- bounds and prose included -- so there was no
// hand-written JSON and no second description to drift. That is gone: the SDK's
// low-level `Server` takes a JSON schema, and the only thing that would
// generate one is zod, which is a dependency bought to restate what is written
// here anyway. So the schemas below are written by hand, and the bounds in them
// are the ones the prose says.

// --- reading a call's arguments ---------------------------------------------

// Hand-written schemas mean the SDK validates nothing, so these do. A client
// that omits a required argument gets the same shaped failure as one that sends
// the wrong type, rather than `undefined` reaching Playwright.
let args = (req): Dict.t<JSON.t> =>
  switch req["params"]["arguments"]->Nullable.toOption {
  | Some(dict) => dict
  | None => Dict.make()
  }

let missing = (name, what) =>
  Errors.fail(ScriptInvalid, `${name} is required, and must be ${what}`)

let string = (args, name) =>
  switch args->Dict.get(name)->Option.flatMap(v => v->JSON.Decode.string) {
  | Some(value) => value
  | None => missing(name, "a string")
  }

let optionalString = (args, name) =>
  args->Dict.get(name)->Option.flatMap(v => v->JSON.Decode.string)

let int = (args, name, ~fallback) =>
  args
  ->Dict.get(name)
  ->Option.flatMap(v => v->JSON.Decode.float)
  ->Option.map(f => f->Float.toInt)
  ->Option.getOr(fallback)

/// An integer the caller either sent or did not, with no stand-in for absence.
///
/// `int` takes a fallback, which is right when the tool has a default worth
/// having. `operationTimeoutSeconds` since ticket 074 does not: absent means
/// "leave Playwright's own default alone", and 0 means "no limit", so a
/// fallback would have to invent one of the two.
let intOpt = (args, name) =>
  args->Dict.get(name)->Option.flatMap(v => v->JSON.Decode.float)->Option.map(f => f->Float.toInt)

let bool = (args, name, ~fallback) =>
  args->Dict.get(name)->Option.flatMap(v => v->JSON.Decode.bool)->Option.getOr(fallback)

let strings = (args, name) =>
  switch args->Dict.get(name)->Option.flatMap(v => v->JSON.Decode.array) {
  | Some(items) => items->Array.filterMap(v => v->JSON.Decode.string)
  | None => missing(name, "an array of strings")
  }

// --- the two things every tool does first -----------------------------------

/// The daemon starts on demand. A human runs it first; an agent should not have
/// to know that.
let ensureDaemon = async () =>
  if !(await Browser.isUp()) {
    (await Browser.start())->ignore
  }

/// Collect expired tabs and dead claims, then record this session's activity.
///
/// The sweep and its presentation half live in `Reaper` (tickets 077, 094) so
/// the watchdog's tick can run the same one: with no call arriving, nothing
/// would otherwise collect a kept tab, or put the viewer away when the screen
/// claim a dead session left behind is the last one.
let housekeep = async () => {
  await Reaper.sweepPresentation()
  Tabs.touch()
}

// --- the tools --------------------------------------------------------------

let text = value => {"content": [{"type": "text", "text": value}]}

let json = value =>
  text(JSON.stringify(value, ~space=0))

let scriptTool = {
  "name": "script",
  "description": `Open a page, drive it, and read it -- the only door onto the browser.

Navigation, interaction and reading are all this call: \`await Page.goto(url)\`
then whatever you need. The reply carries what you returned, and a \`blocked\`
record if a known vendor's wall is on the tab you ended on. Nothing else: no
character count, no measurement of the page. What you did not return, you did
not ask for.

This tool does not interpret pages, and does not measure them either.
Extraction is yours to write and so is measurement; the \`using-passenger\`
skill carries both recipes.

With no \`tab\` this is a one-shot page: closed when the call returns, and the
reply carries no \`tab\`. Pass \`keep: true\` to keep it, or pass a \`tab\` back
from a previous reply to continue on that page. A call that ends \`blocked\`
always keeps its page and returns the \`tab\` -- that page is the one a human
needs. \`listTabs\` lists the pages this session has kept.`,
  "inputSchema": {
    "type": "object",
    "properties": {
      "source": {
        "type": "string",
        "description": `JavaScript, run with \`Page\` (a Playwright Page) in scope. Use \`return\` to
hand a value back; it must be JSON, so return text or a list, never a locator.
Every Playwright call is awaited, and top-level \`await\` works. To just read a
page: await Page.goto(url); return await Page.innerText("body");
For markdown with links and headings, run scripts/markdown.js from the
\`using-passenger\` skill.`,
      },
      "tab": {
        "type": "string",
        "description": "Which kept tab to run against, from a previous reply or from listTabs. Omit for a fresh one-shot page.",
      },
      "keep": {
        "type": "boolean",
        "description": "Keep this call's page open after it returns and hand its \`tab\` back. Without it, a script with no \`tab\` opens a fresh page and closes it on return; a \`blocked\` result is kept either way. Ignored when \`tab\` was passed, which is already a kept page.",
      },
      "operationTimeoutSeconds": {
        "type": "integer",
        "minimum": 0,
        "description": `How long *one* Playwright operation may wait -- a \`goto\` for the load, a
\`click\` for the button to appear. Not a budget for your script: ten clicks at
60 is ten minutes, and a loop that never calls Playwright is not interruptible
at all. Omit for Playwright's own default of 30s; 0 for no limit.`,
      },
      "checkWall": {
        "type": "boolean",
        "description": `Test the ending page against the fixed table of vendors' walls (Cloudflare,
reCAPTCHA, hCaptcha, DataDome, Arkose, PerimeterX, a login wall). On by
default, because a wall makes what you returned *wrong* rather than short -- a
challenge page's content in the shape of an answer. Turn it off when you are
driving one page across many calls and know there is no wall: it costs two
round trips. The reply then says \`wallChecked: false\`, so it never implies a
check that did not happen.`,
      },
    },
    "required": ["source"],
  },
}

// Annotated because an empty dict and an empty array are polymorphic, and a
// module-level value that cannot be generalised will not compile.
let noProperties: Dict.t<JSON.t> = Dict.make()
let nothingRequired: array<string> = []

let listTabsTool = {
  "name": "listTabs",
  "description": "List the tabs this session still has open, so a script can be pointed at one of them.",
  "inputSchema": {"type": "object", "properties": noProperties, "required": nothingRequired},
}

let closeTabsTool = {
  "name": "closeTabs",
  "description": "Close the tabs you name, keeping the session and every other tab alive.",
  "inputSchema": {
    "type": "object",
    "properties": {
      "tabs": {
        "type": "array",
        "items": {"type": "string"},
        "description": "Which tabs to close, from listTabs or a previous reply. Naming them is required: closing is not something to ask for by omission.",
      },
    },
    "required": ["tabs"],
  },
}

let showBrowserTool = {
  "name": "showBrowser",
  "description": `Put the browser on screen so the user can log in or solve a challenge.

Also how you ask for a human deliberately, not only in answer to a \`blocked\`
reply.

By default nothing here inspects the page -- the wait ends when the human closes
the viewer, and the reply says so. \`until="unblocked"\` is the other reading: it
polls the named tab until the wall stops matching. That was
\`fetch(wait_seconds=...)\` before ticket 046 retired it, and it is a measurement
rather than a guess only because the signature table is fixed. Whichever you wait
on, read the tab afterwards and judge for yourself.`,
  "inputSchema": {
    "type": "object",
    "properties": {
      "tab": {
        "type": "string",
        "description": "Bring this tab to the front first, from a previous reply or from listTabs, so the human lands on the page you mean. It is pinned against the idle sweep while the viewer is up, as is any tab the human opens during the handoff.",
      },
      "waitSeconds": {
        "type": "integer",
        "minimum": 0,
        "maximum": 900,
        "description": "Block for up to this long. 0 (default) returns as soon as it is on screen.",
      },
      "until": {
        "type": "string",
        "enum": ["closed", "unblocked"],
        "description": "What ends the wait. `closed` (default) waits for the human to close the viewer, which is a fact about the human. `unblocked` waits for the vendor's wall to stop matching on `tab`, which is a fact about the page -- stronger, but it needs a tab and only sees walls this tool can name.",
      },
      "notifyHuman": {
        "type": "boolean",
        "description": "Send a desktop notification or webhook. Set this when the human is not watching this conversation -- running unattended, or on a machine they are not sitting at.",
      },
    },
    "required": nothingRequired,
  },
}

let hideBrowserTool = {
  "name": "hideBrowser",
  "description": `Release your claim on the screen, tucking the browser away if you were the last
one holding it.

This closes nothing: your kept tabs stay open and idle tabs are collected on
their own. \`closeTabs\` closes pages by name.`,
  "inputSchema": {"type": "object", "properties": noProperties, "required": nothingRequired},
}

let browserStatusTool = {
  "name": "browserStatus",
  "description": "Report whether the browser is running, and what is on screen.",
  "inputSchema": {"type": "object", "properties": noProperties, "required": nothingRequired},
}

/// A tool declaration, as the SDK wants it.
///
/// One coercion, named once, rather than ten `Obj.magic` in a row. The schemas
/// above are heterogeneous object literals -- that is what a JSON Schema is --
/// so there is no record type they all share, and this is the boundary where
/// that stops mattering.
external tool: {..} => JSON.t = "%identity"

let tools = [
  tool(scriptTool),
  tool(listTabsTool),
  tool(closeTabsTool),
  tool(showBrowserTool),
  tool(hideBrowserTool),
  tool(browserStatusTool),
]

let call = async (name, a) =>
  switch name {
  | "script" =>
    await ensureDaemon()
    let outcome = await Service.run(
      ~source=a->string("source"),
      ~tab=?a->optionalString("tab"),
      ~keep=a->bool("keep", ~fallback=false),
      ~operationTimeoutS=?a->intOpt("operationTimeoutSeconds"),
      ~checkWall=a->bool("checkWall", ~fallback=true),
    )
    json(Service.encode(outcome))

  | "listTabs" =>
    await ensureDaemon()
    await housekeep()
    let mine = Tabs.tabsOf()
    json(
      JSON.Encode.array(
        (await Targets.pages())
        ->Array.filter(p => mine->Array.includes(p.Models.id))
        ->Array.map(p => JSON.Encode.object(
          Dict.fromArray([
            ("tab", JSON.Encode.string(p.Models.id)),
            ("url", JSON.Encode.string(p.Models.url)),
            ("title", JSON.Encode.string(p.Models.title)),
          ]),
        )),
      ),
    )

  | "closeTabs" =>
    await ensureDaemon()
    let tabs = a->strings("tabs")
    await housekeep()
    text(`closed ${(await Tabs.closeTabs(tabs))->Int.toString} tab(s)`)

  | "showBrowser" =>
    await ensureDaemon()
    let tab = a->optionalString("tab")
    let waitSeconds = a->int("waitSeconds", ~fallback=0)
    let until =
      a
      ->optionalString("until")
      ->Option.flatMap(Models.parseWaitFor)
      ->Option.getOr(Models.Closed)
    await housekeep()
    Tabs.claimScreen(~pinned=?tab, ())
    switch tab {
    | Some(tab) =>
      await Session.use(async session =>
        await Handoff.bringToFront(await Session.pageFor(session, Some(tab)))
      )
      Tabs.used(tab)
    | None => ()
    }

    let presenter = Present.select()
    let how = await presenter.present()
    if a->bool("notifyHuman", ~fallback=false) {
      Notify.select().notify("Agent browser needs you", how)
    }

    if waitSeconds == 0 {
      text(how)
    } else {
      let waited = switch (until, tab) {
      | (Models.Unblocked, None) => Some("cannot wait on a wall with no tab named")
      | (Models.Unblocked, Some(tab)) =>
        Some(
          await Session.use(async session => {
            let page = await Session.pageFor(session, Some(tab))
            await Handoff.waitUntilUnblocked(page, ~timeoutS=waitSeconds)
          }),
        )
      | (Models.Closed, _) => Some(await Handoff.waitForDismissal(presenter, waitSeconds))
      }
      Tabs.touch()
      text(`${how} -- ${waited->Option.getOr("")}`)
    }

  | "hideBrowser" =>
    // Sweeps before counting, so the tab count below is what Chrome really has
    // and not what the db last heard: a tab the human closed during the handoff
    // would otherwise be reported back as still open.
    await housekeep()
    let gone = Tabs.releaseScreen(Tabs.session())
    if gone {
      Present.select().dismiss()
    }

    let screen = gone
      ? "dismissed"
      : `still shown: ${Tabs.screenClaims()->Array.length->Int.toString} other claim(s)`

    // Callers have reached for this one meaning "I am finished with the pages"
    // and then walked away leaving the tabs open, because "hideBrowser" reads
    // like the browser going away. It only ever took the *window* away. So when
    // there is anything left open, the return says so and names the tools that
    // do close it, rather than answering "dismissed" to a question the caller
    // did not ask.
    let open_ = Tabs.tabsOf()->Array.length
    text(
      open_ == 0
        ? screen
        : `${screen} -- ${open_->Int.toString} tab(s) still open in this session; this only ` ++
          "released the screen. If you meant to close the pages, use closeTabs; " ++
          "tabs you leave alone are collected once they sit idle.",
    )

  | "browserStatus" =>
    let presenter = Present.select()
    let up = await Browser.isUp()
    let (openTabs, unowned_) = await Tabs.counts()
    json(
      JSON.Encode.object(
        Dict.fromArray([
          ("daemon", JSON.Encode.string(up ? "up" : "down")),
          // How the window is being hidden, which decides whether it can be. The
          // CLI's `status` reported this and nothing else did; ticket 057 moved
          // it here rather than losing it, because a machine that resolved no
          // nested backend starts Chrome *visible* and this is the only line that
          // says so before somebody notices a browser on their desktop.
          ("launch", JSON.Encode.string(Models.backendToString(Launch.select().name))),
          ("presenter", JSON.Encode.string(Models.presenterToString(presenter.name))),
          // `viewer`, not `onScreen`: the old name read as "somebody is
          // looking at the screen" and so contradicted `screenClaims` beside
          // it -- the window can be gone while a claim lingers (ticket 086),
          // and two true fields that read as one false teach a reader to trust
          // neither. What is measured is whether the viewer window is up.
          ("viewer", JSON.Encode.string(presenter.presented() ? "up" : "down")),
          ("profile", JSON.Encode.string(Config.profileDir())),
          // Named so a black screen is diagnosable: a viewer attached while
          // session reads "stale" is looking at a compositor with nothing in it.
          (
            "session",
            JSON.Encode.string(NestedSessions.live()->Option.isSome ? "live" : "stale"),
          ),
          // An observation, not a plan: the address the session intends to
          // serve on is right until wayvnc dies, and then it is the one field
          // that lies in the only case where anybody reads it (ticket 086).
          // `Present.vncState` probes the endpoint the way a viewer would.
          ("vnc", JSON.Encode.string(await Present.vncState())),
          // The only number that reveals a tab nobody is using. Without it
          // nothing in this tool can show tabs piling up, since every listing is
          // scoped to the caller. A count, deliberately: ids and owners would be
          // a listing, and a session's tabs are nobody else's business.
          (
            "tabs",
            JSON.Encode.string(
              `${openTabs->Int.toString} open, ${unowned_->Int.toString} unowned`,
            ),
          ),
          // The one thing a tab count cannot show: a tab that is holding every
          // attach open counts the same as a working one (ticket 042). Asked of
          // every tab, so it costs a websocket round trip each -- this is a
          // diagnostic, and a healthy tab answers in under 10ms.
          (
            "wedged",
            JSON.Encode.string(up ? await Targets.stuckSummary() : "unknown"),
          ),
          // Why the browser a caller was using is gone, when a reaper took it.
          // Read without consuming: `browserStatus` is a diagnostic and may be
          // asked twice, while the one *delivery* is the error that surprised
          // somebody (ticket 076).
          (
            "lastIdleStop",
            JSON.Encode.string(Reaper.peekNote()->Option.getOr("none")),
          ),
          (
            "screenClaims",
            JSON.Encode.string(Tabs.screenClaims()->Array.length->Int.toString),
          ),
        ]),
      ),
    )

  | other => Errors.fail(ScriptInvalid, `no tool named ${other}`)
  }

// --- the server -------------------------------------------------------------

let server = Mcp.server(
  {"name": "passenger", "version": "0.1.0"},
  {"capabilities": {"tools": Dict.make()}},
)

server->Mcp.setRequestHandler(Mcp.listToolsRequest, async _ => {"tools": tools})

/// A domain failure has to reach the caller as a message, because nothing
/// downstream catches: the SDK reports an error by its `message` and nothing
/// else. `Errors.rendered` is what carries the code and the remedy into that
/// one string -- which is ticket 057's finding, that every detail written for a
/// CLI that no longer exists had never once reached an agent.
@new external error: string => exn = "Error"

server->Mcp.setRequestHandler(Mcp.callToolRequest, async req =>
  switch await call(req["params"]["name"], args(req)) {
  | result => result
  | exception Errors.Passenger({code, message, detail}) =>
    // The one place the reaper's note is *delivered*. A tab that vanished
    // because the browser was stopped for idleness is the surprise the note
    // exists to explain, and the refusal of that handle is the error that
    // surprise arrives as. Taken, not read: one delivery is one delivery, so a
    // second caller whose tab died the same death gets the bare error (ticket
    // 076, as amended).
    let detail = switch code {
    | TabNotFound =>
      switch Reaper.takeNote() {
      | Some(note) => Some(detail->Option.getOr("") ++ " -- " ++ note)
      | None => detail
      }
    | _ => detail
    }
    throw(error(Errors.rendered(code, message, detail)))
  }
)

// Nothing here may write to stdout except the protocol, so every branch that
// says something to a person says it on stderr and exits -- and the one that
// serves says nothing at all.
@val @scope("process") external argv: array<string> = "argv"
@val @scope("process") external exit: int => unit = "exit"

let serve = async () => await server->Mcp.connect(Mcp.stdio())

let main = async () => {
  let args = argv->Array.slice(~start=2, ~end=argv->Array.length)

  // Ahead of the parser, not inside it: this is the viewer server's re-exec
  // argument -- `src/cli/Entry.res` normally dispatches it to `Webserve` without
  // ever importing this module, and this branch is what keeps a directly run
  // `Main.res.mjs` behaving the same. Never something a person types: it takes a
  // port rather than the flags a command takes. Keeping it out of `Cli.commands`
  // keeps it out of the usage text, which is where it belongs.
  if !Webserve.serveIfAsked(args) {
    switch Cli.parse(args) {
    | Some(invocation) =>
      switch invocation.command.name {
      | "serve" => await serve()
      | "show" => exit(await Screen.show())
      | "hide" => exit(await Screen.hide(~force=invocation->Cli.flag("force")))
      | "stop" => exit(await Stop.run(~force=invocation->Cli.flag("force")))
      | _ => exit(2)
      }
    | None =>
      // No command, an unknown one, or a flag it does not take. Reporting it by
      // *starting a server* would be the worst of the options: a person who
      // typed `--help` would watch a process sit on a pipe nobody is reading and
      // conclude it had hung.
      Console.error(Cli.usage())
      exit(2)
    }
  }
}

main()->Promise.ignore
