// Imperative shell: serving the page a human takes the browser over in.
//
// Two roots and nothing else: the viewer page that ships beside this code, and
// noVNC's own modules, which are read from wherever the packaging put them. A
// general-purpose static server over one merged directory would have been less
// code, but it would also have to be pointed at a directory containing both --
// and building that means copying noVNC out of the store at runtime.
//
// The process is detached and outlives the command that started it, the same way
// sway and wayvnc do, because `showBrowser` returns while the window stays open.

/// The viewer page.
let page = () => Assets.read("web/viewer.html")

/// Lived on `PicturesJs` until ticket 048 deleted it, which left the viewer page
/// as the one asset this module reads.
let novncCandidates = ["/usr/share/webapps/novnc", "/usr/share/novnc", "/usr/local/share/novnc"]

/// Where noVNC's modules live, or `None` if this machine has none.
///
/// PASSENGER_NOVNC first, which is what the flake sets to a store path holding
/// just the static files; the well-known distribution paths after it, so a
/// system-installed noVNC works without configuration.
///
/// **Deliberately left external when ticket 083 embedded the four assets.**
/// noVNC is a *tree* of files this server hands out over HTTP -- `core/rfb.js`
/// and its neighbours, addressed by relative URL -- not one file read into a
/// string, and embedding it would mean embedding it file by file and rebuilding
/// this server's routing around mangled embedded names. This resolves from a
/// real path on disk and stays that way; do not "fix" it into the embed. What
/// the packaging owes instead is a noVNC on the machine (see ticket 083's
/// Answer for the prerequisite list).
let novncRoot = () => {
  let holdsNovnc = dir => Fs.existsSync(Fs.join(Fs.join(dir, "core"), "rfb.js"))
  switch Config.novncDir.contents {
  | Some(configured) => holdsNovnc(configured) ? Some(configured) : None
  | None => novncCandidates->Array.find(holdsNovnc)
  }
}

/// Map a request to a file, or to nothing at all.
///
/// Deliberately not a general static server, which would serve the whole working
/// directory: this process exists to hand out two things, and a static server
/// that will read any file it can reach is not something to leave listening on a
/// socket, however local.
///
/// Pure, and separated from the serving so the containment check is testable
/// without binding a port. That check is the security-relevant half: `..` in a
/// request must not walk out of the noVNC tree.
let prefix = "/novnc/"

let translatePath = (path, root) => {
  let clean =
    path
    ->String.split("?")
    ->Array.getUnsafe(0)
    ->String.split("#")
    ->Array.getUnsafe(0)
  if clean == "/" || clean == "/index.html" {
    // The empty string means "the viewer page", which is how it is served
    // without a path to get wrong.
    Some("")
  } else if clean->String.startsWith(prefix) {
    let rest = clean->String.slice(~start=prefix->String.length, ~end=clean->String.length)
    let full = Fs.resolve(Fs.join(root, rest))
    let within = Fs.resolve(root)
    full->String.startsWith(within ++ "/") || full == within ? Some(full) : None
  } else {
    None
  }
}

let contentTypes = Dict.fromArray([
  (".html", "text/html; charset=utf-8"),
  (".js", "text/javascript; charset=utf-8"),
  (".mjs", "text/javascript; charset=utf-8"),
  (".css", "text/css; charset=utf-8"),
  (".json", "application/json"),
  (".svg", "image/svg+xml"),
  (".png", "image/png"),
  (".ico", "image/x-icon"),
  (".woff", "font/woff"),
  (".woff2", "font/woff2"),
])

/// What the viewer page says about itself.
///
/// Identity has to survive a rebuild -- an older build of this tool left serving
/// the port is still ours -- so it is this one stable line rather than the whole
/// page compared byte for byte.
let pageMark = "<title>passenger</title>"

/// Did this body come from us? Pure, so it is testable.
let isViewerPage = body => body->Option.getOr("")->String.includes(pageMark)

/// What is answering on the viewer port now.
///
/// The middle two are the pair `isViewerPage` could not tell apart until ticket
/// 065: a `--serve-viewer` from a build no longer in the working tree passed
/// the mark check, kept the port, and served its own compiled-in copy of the
/// page -- three committed viewer fixes invisible to the human testing them,
/// with every tool call reporting success.
type occupant =
  | Current
  | Stale
  | Foreign
  | Down

/// Pure: what a fetched body says the port is serving (ticket 065).
///
/// `Current` compares the whole body against the page this build serves, which
/// is the thing in question and costs no second identity to keep in sync: a
/// build that changed only server-side code leaves the page byte-identical and
/// is right to read as current; the build that changed the viewer does not.
let classify = (~body, ~self) =>
  switch body {
  | None => Down
  | Some(body) =>
    if !isViewerPage(Some(body)) {
      Foreign
    } else if body == self {
      Current
    } else {
      Stale
    }
  }

// --- the server -------------------------------------------------------------

type httpServer
type request
type response

@module("node:http") external createServer: (('req, 'res) => unit) => httpServer = "createServer"
@send external listen: (httpServer, int, string) => unit = "listen"
@get external requestUrl: request => Nullable.t<string> = "url"
@set external statusCode: (response, int) => unit = "statusCode"
@send external setHeader: (response, string, string) => unit = "setHeader"
@send external endWith: (response, 'body) => unit = "end"
@send external endBare: response => unit = "end"

let serve = (port, root) => {
  let server = createServer((req: request, res: response) => {
    let path = req->requestUrl->Nullable.toOption->Option.getOr("/")
    switch translatePath(path, root) {
    | None =>
      res->statusCode(404)
      res->endBare
    | Some("") =>
      res->setHeader("content-type", contentTypes->Dict.get(".html")->Option.getOr("text/html"))
      res->endWith(page())
    | Some(target) =>
      switch Fs.readFileBytes(target) {
      | body =>
        res->setHeader(
          "content-type",
          contentTypes
          ->Dict.get(Fs.extname(target))
          ->Option.getOr("application/octet-stream"),
        )
        res->endWith(body)
      | exception _ =>
        res->statusCode(404)
        res->endBare
      }
    }
  })
  server->listen(port, Config.vncHost.contents)
}

// --- is it up, and is it ours -----------------------------------------------

/// Is something already serving on that port?
let listening = port => NestedSessions.isListening(Config.vncHost.contents, port)

/// The body served at a path, or `None` if nothing usable came back.
///
/// One short timeout: everything it talks to is on loopback and already up, so a
/// request that takes seconds has already told us what we needed to know.
let fetchPath = async (port, ~path="/") =>
  switch await Http.get(
    `http://${Config.vncHost.contents}:${port->Int.toString}${path}`,
    ~timeoutMs=2000,
  ) {
  | res => res->Http.ok ? Some(await res->Http.text) : None
  | exception _ => None
  }

/// What is answering on the port right now. `Down` after nothing came back is
/// only "nothing is listening": a socket that answers with something other than
/// our page is a stranger (`Foreign`), the distinction `listening` carried.
let occupant = async port =>
  switch classify(~body=await fetchPath(port), ~self=page()) {
  | Down =>
    if await listening(port) {
      Foreign
    } else {
      Down
    }
  | other => other
  }

/// Is *this build's* viewer answering on that port?
///
/// Before ticket 065 this asked only whether the body carried our mark, which
/// an older build's page also did; `Current` is the question `ensure` needs.
let serving = async port =>
  switch await occupant(port) {
  | Current => true
  | _ => false
  }

/// Whoever is on the port, as `pid (command line)`.
let whoOn = port =>
  switch NestedSessions.listenerOn(port) {
  | Some((pid, command)) => `pid ${pid->Int.toString} (${command})`
  | None => "an unidentifiable process"
  }

/// Whoever is on the port, and why this tool is not taking it from them.
///
/// Naming the pid and the command line is the whole value here: the human reading
/// this is the one who can decide whether that process is disposable. Killing it
/// would be this tool's decision to make on their behalf, out of an agent-facing
/// call, which is the kind of destructive act ticket 057 deliberately kept out of
/// agent hands.
let squatter = port =>
  `${whoOn(port)} answers on ${port->Int.toString} but serves no viewer page; stop it and ` ++
  "call again. This tool will not kill a process it did not start"

// --- starting it ------------------------------------------------------------

/// The private re-exec argument. Not a public verb: nothing but `ensure` should
/// ask for it, and it takes no other arguments.
let serveFlag = "--serve-viewer"

@val @scope("process") external argv: array<string> = "argv"
@val @scope("process") external execPath: string = "execPath"

/// Re-runs this same script under the same node, which is the shape
/// `python -m passenger.webserve` had and `dotnet Passenger.Cli.dll` needed a
/// special case for. Here there is only one: argv[0] is the runtime and argv[1]
/// is the entry module, always.
let reExecArgs = port => [
  argv->Array.get(1)->Option.getOr(""),
  serveFlag,
  port->Int.toString,
]

/// What `ensure` did, so a presenter can say when it replaced an older build's
/// server rather than finding its own already up.
type ensured =
  | Ready
  | Started
  | Replaced

/// Stop a stale-but-ours viewer server, and say whether the port came free.
///
/// The deliberate exception to "this tool will not kill a process it did not
/// start": this process serves *our* viewer page at a different build's bytes,
/// so it is ours by construction, and refusing it is what left three committed
/// viewer fixes invisible to the human testing them (ticket 065). Still checked
/// for the private `--serve-viewer` flag and this port before it is signalled
/// -- `listenerOn` names whatever holds the port, and our mark in a page is not
/// proof enough on its own to kill a stranger.
let isOurServerCommand = (~command, ~port) =>
  command->String.includes(serveFlag) && command->String.includes(port->Int.toString)

let stopStale = async port =>
  switch NestedSessions.listenerOn(port) {
  | Some((pid, command)) if isOurServerCommand(~command, ~port) =>
    NestedSessions.terminate(pid)
    let gone = await Poll.until(~times=20, ~everyMs=100, async () => !(await listening(port)))
    if gone {
      true
    } else {
      Posix.kill(pid, Posix.sigkill)
      await Poll.until(~times=10, ~everyMs=100, async () => !(await listening(port)))
    }
  | _ => false
  }

/// Spawn the page server and wait until this build's page is what answers.
let start = async port =>
  switch Proc.detach(execPath, reExecArgs(port)) {
  | None => false
  | Some(pid) =>
    // Recorded, because nothing used to kill this: a detached re-exec serving
    // two static files outlived `passenger stop` until logout (ticket 076).
    // The shared teardown names it by pid, the way `recordViewer` lets it name
    // the window.
    NestedSessions.recordViewerServer(pid)
    // Serving, not listening: the bind happens before the first route exists,
    // and a caller told "yes" in that window is told a URL it could not have
    // fetched.
    let up = await Poll.until(~times=20, ~everyMs=100, () => serving(port))
    if !up {
      switch await occupant(port) {
      | Foreign =>
        Errors.fail(PortInUse, "the viewer port is taken", ~detail=squatter(port))
      | _ => ()
      }
    }
    up
  }

/// Make sure this build's viewer page is the one answering. `None` if it cannot
/// be served here at all (no noVNC), and a PORT_IN_USE failure if the port
/// belongs to somebody else.
///
/// `Stale` is replaced, not refused: it is ours by construction, and killing it
/// is what a human did by hand after ticket 065 cost them an hour.
///
/// Started as a detached child rather than in this process because the server
/// must keep serving the page for as long as the window it opened is open, and
/// this process may be answering an entirely different call by then.
let ensure = async port =>
  switch await occupant(port) {
  | Current => Some(Ready)
  | Foreign =>
    // Something is there and it is not us. Ticket 058: this used to be a socket
    // probe alone, so a predecessor of this tool left holding the port made
    // `ensure` return true without starting anything, and the URL `showBrowser`
    // handed a human was a 404 from a stranger.
    Errors.fail(PortInUse, "the viewer port is taken", ~detail=squatter(port))
  | Stale =>
    if novncRoot()->Option.isNone {
      None
    } else if !(await stopStale(port)) {
      Errors.fail(
        PortInUse,
        "the viewer port is held by an older build's viewer page",
        ~detail=
          `${whoOn(port)} answers on ${port->Int.toString} with an older build's ` ++
          "viewer page and did not stop; stop it and call again",
      )
    } else {
      (await start(port)) ? Some(Replaced) : None
    }
  | Down =>
    if novncRoot()->Option.isNone {
      None
    } else {
      (await start(port)) ? Some(Started) : None
    }
  }

@val @scope("process") external exit: int => unit = "exit"

/// The re-exec entry point, called before anything else is parsed. Returns true
/// when it handled the arguments and served.
let serveIfAsked = args =>
  switch args->Array.get(0) {
  | Some(flag) if flag == serveFlag =>
    switch novncRoot() {
    | None =>
      Console.error("no noVNC installation found; set PASSENGER_NOVNC")
      exit(1)
      true
    | Some(root) =>
      let port =
        args->Array.get(1)->Option.flatMap(p => Int.fromString(p))->Option.getOr(
          Config.novncPort.contents,
        )
      serve(port, root)
      true
    }
  | _ => false
  }
