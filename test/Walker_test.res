// The markdown recipe, run against fixture documents in a real browser.
//
// The oracle was `tests/test_walker.py`, all seventeen browser cases, which
// ticket 053 deleted with the Python door; this is the suite ticket 043 put
// back, in the language the tests are now written in. `markdown.js` is a
// recipe a caller reads off disk and evaluates in the page, so there is
// nothing between this file and the page to fake: the suite starts its own
// headless Chrome on a spare port, loads a fixture with `setContent`, reads
// `markdown.js` off disk and evaluates it exactly as the skill's recipe does.
// A seam into the JavaScript was refused by tickets 001 and 034 for the same
// reason -- it lets a test pass against a mock and fail against Chrome.
//
// Nothing here fetches anything. The fixtures are synthetic rather than
// captured because `setContent` loads no external CSS, and a saved real page
// arrives without its stylesheet, which is fatal for anything testing what is
// visible. The one rule that needs an origin (relative hrefs) fulfils the
// request locally instead.

@module("node:fs") external mkdtempSync: string => string = "mkdtempSync"
@module("node:fs") external rmSync: (string, {..}) => unit = "rmSync"
@module("node:os") external tmpdir: unit => string = "tmpdir"
@module("node:test") external before: (unit => promise<unit>) => unit = "before"
@module("node:test") external after: (unit => promise<unit>) => unit = "after"

@val @scope("process") external killPid: (int, string) => unit = "kill"
@val external evalExpr: string => 'a = "eval"

type server
@module("node:net") external createServer: unit => server = "createServer"
@send external listen: (server, int, string, unit => unit) => unit = "listen"
@send external closeServer: (server, unit => unit) => unit = "close"
@send external address: server => {"port": int} = "address"

@send external setContent: (Pw.page, string) => promise<unit> = "setContent"
type route
@send external fulfill: (route, {..}) => promise<unit> = "fulfill"
@send external route: (Pw.page, string, route => promise<unit>) => promise<unit> = "route"

let spinner = "passenger-walker-"

let sparePort = async () => {
  let probe = createServer()
  await Promise.make((resolve, _reject) => probe->listen(0, "127.0.0.1", () => resolve()))
  let port = (probe->address)["port"]
  await Promise.make((resolve, _reject) => probe->closeServer(() => resolve()))
  port
}

// --- the browser ------------------------------------------------------------
//
// One headless Chrome for the whole file, on a spare port and a temp profile,
// started by `Proc.detach` and torn down in `after`. `--no-sandbox` is for the
// nix build's build user, which has no user namespace; this browser is only
// ever handed fixture strings, so there is no site to look real to.

let browser: ref<option<Pw.browser>> = ref(None)
let context: ref<option<Pw.context>> = ref(None)
let chromePid: ref<option<int>> = ref(None)
let stateDir = ref("")

let envPort = () => {
  let dir = mkdtempSync(tmpdir() ++ "/passenger-walker-")
  stateDir := dir
}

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

before(async () => {
  Config.stateDir := mkdtempSync(tmpdir() ++ "/passenger-walker-")
  Config.cdpPort := await sparePort()
  Fs.mkdirp(Config.profileDir())
  chromePid := Proc.detach(
    Config.chromeBin.contents,
    [
      `--remote-debugging-port=${Config.cdpPort.contents->Int.toString}`,
      `--user-data-dir=${Config.profileDir()}`,
      "--no-first-run",
      "--no-default-browser-check",
      "--headless=new",
      "--no-sandbox",
      "--disable-gpu",
      "about:blank",
    ],
  )
  let up = await Poll.until(~times=80, ~everyMs=250, Targets.isUp)
  if !up {
    throw(Failure(`no browser to walk with: chrome did not answer on ${Config.cdpUrl()}`))
  }
  let attached = await Pw.connectOverCDP(Pw.chromium, Config.cdpUrl())
  browser := Some(attached)
  switch Pw.contexts(attached)->Array.get(0) {
  | Some(c) => context := Some(c)
  | None => throw(Failure("attached, but the browser reports no context"))
  }
})

after(async () => {
  switch browser.contents {
  | Some(b) =>
    switch await b->Pw.closeBrowser {
    | () => ()
    | exception _ => ()
    }
  | None => ()
  }
  switch chromePid.contents {
  | Some(pid) =>
    signal(pid, "SIGTERM")
    if !(await Poll.until(~times=20, ~everyMs=250, async () => !alive(pid))) {
      signal(pid, "SIGKILL")
      ignore(await Poll.until(~times=8, ~everyMs=250, async () => !alive(pid)))
    }
  | None => ()
  }
  rmSync(Config.stateDir.contents, {"recursive": true, "force": true})
})

let freshPage = async () =>
  switch context.contents {
  | Some(c) => await Pw.newPage(c)
  | None => throw(Failure("no browser context"))
  }

/// The reader, run exactly as `references/reading-a-page.md` tells a caller
/// to: read the file off disk, turn it into a function with `eval`, hand that
/// to `Page.evaluate`. The `eval` is load-bearing -- a string is evaluated as
/// an expression, not called, and answers `undefined`.
let domText = async page => {
  let source = Fs.readText("skills/using-passenger/scripts/markdown.js")->Option.getOr("")
  let fn: 'a = evalExpr(source)
  let text: string = await Pw.evaluate(page, fn, Nullable.null)
  text
}

let runJsFile = async (page, path) => {
  let source = Fs.readText(path)->Option.getOr("")
  let fn: 'a = evalExpr(source)
  await Pw.evaluate(page, fn, Nullable.null)
}

let count = (haystack, needle) =>
  haystack->String.split(needle)->Array.length - 1

// Every fixture below needs its root to clear the 40-character emptiness guard
// before anything else can be asserted about the walk.
let filler = "<p>Enough prose here to clear the emptiness guard comfortably.</p>"

let set = async html => {
  let page = await freshPage()
  await page->setContent(html)
  page
}

let walk = async html => {
  let page = await set(html)
  let text = await domText(page)
  let _ = await Pw.closePage(page)
  text
}

// --- which element the walk starts from -------------------------------------

T.testAsync("many articles are a listing, not a document", async () => {
  // Ticket 028: `querySelector('article')` returned the first of thirty promo
  // cards and never reached the real piece. A selector matching more than once
  // has found a collection, not the document.
  let card = i =>
    "<article><h3><a href='https://ex.test/a" ++
    i->Int.toString ++
    "'>Teaser headline number " ++
    i->Int.toString ++
    "</a></h3><p>A promo card advertising some other piece entirely, long enough to look like content.</p></article>"
  let cards = Array.fromInitializer(~length=30, i => card(i))->Array.join("")
  let real = "<div class='main_information'><p>" ++ Array.fromInitializer(~length=60, _ => "The real piece.")->Array.join(" ") ++ "</p></div>"
  let text = await walk("<body><div class='grid'>" ++ cards ++ real ++ "</div></body>")
  T.ok(text->String.includes("The real piece."))
  T.equal(count(text, "The real piece."), 60)
})

T.testAsync("a single article is still the root", async () => {
  let text = await walk(
    "<body><nav>Home About Contact</nav><article><p>" ++
    Array.fromInitializer(~length=20, _ => "Body sentence.")->Array.join(" ") ++
    "</p></article><div>Sidebar furniture that is not part of the piece.</div></body>",
  )
  T.ok(text->String.includes("Body sentence."))
  T.ok(!(text->String.includes("Sidebar furniture")))
})

T.testAsync("an empty container is not the root", async () => {
  let text = await walk(
    "<body><main></main><p>" ++
    Array.fromInitializer(~length=10, _ => "Content elsewhere.")->Array.join(" ") ++
    "</p></body>",
  )
  T.ok(text->String.includes("Content elsewhere."))
})

// --- block boundaries and links ---------------------------------------------

T.testAsync("adjacent blocks do not run together", async () => {
  let text = await walk(
    "<body><main><p>First paragraph of the piece.</p><p>Second paragraph of the piece.</p></main></body>",
  )
  T.ok(!(text->String.includes("piece.Second")))
  let lines = text->String.split("\n")
  T.ok(lines->Array.includes("First paragraph of the piece."))
  T.ok(lines->Array.includes("Second paragraph of the piece."))
})

T.testAsync("a relative href is resolved against the document", async () => {
  let page = await freshPage()
  await page->route("**/*", route =>
    route->fulfill({"body": "<body><main>" ++ filler ++ "<p><a href='../other/thing'>Somewhere else</a></p></main></body>", "contentType": "text/html"})
  )
  let _ = await Pw.goto(page, "https://ex.test/dir/page")
  let text = await domText(page)
  let _ = await Pw.closePage(page)
  T.ok(text->String.includes("[Somewhere else](https://ex.test/other/thing)"))
})

T.testAsync("a signed query string survives byte for byte", async () => {
  let text = await walk(
    "<body><main>" ++ filler ++
    "<p><a href='https://ex.test/o?sig=aB%2FcD%3D%3D&amp;e=1'>Signed target</a></p></main></body>",
  )
  T.ok(text->String.includes("[Signed target](https://ex.test/o?sig=aB%2FcD%3D%3D&e=1)"))
})

T.testAsync("a fragment link is not emitted as a link", async () => {
  let text = await walk(
    "<body><main>" ++ filler ++ "<p><a href='#section'>Jump to section</a></p></main></body>",
  )
  T.ok(text->String.includes("Jump to section"))
  T.ok(!(text->String.includes("#section")))
  T.ok(!(text->String.includes("](")))
})

T.testAsync("an unlabelled anchor goes only when something else points there", async () => {
  let text = await walk(
    "<body><main>" ++ filler ++
    "<p><a href='https://ex.test/note'><img src='cover.png'></a><a href='https://ex.test/note'>The note title</a></p>" ++
    "<p><a href='https://ex.test/lonely'><img src='only.png'></a></p></main></body>",
  )
  T.equal(count(text, "https://ex.test/note"), 1)
  T.ok(text->String.includes("[The note title](https://ex.test/note)"))
  T.ok(text->String.includes("[](https://ex.test/lonely)"))
})

T.testAsync("an anchor with no text takes its label from an attribute", async () => {
  let text = await walk(
    "<body><main>" ++ filler ++
    "<p><a href='https://ex.test/a' aria-label='Open the menu'></a><a href='https://ex.test/b' title='Share this'></a><a href='https://ex.test/c'><img src='p.png' alt='A photograph'></a></p></main></body>",
  )
  T.ok(text->String.includes("[Open the menu](https://ex.test/a)"))
  T.ok(text->String.includes("[Share this](https://ex.test/b)"))
  T.ok(text->String.includes("[A photograph](https://ex.test/c)"))
})

// --- markers, fences, and visibility ----------------------------------------

T.testAsync("a list marker waits for the text it marks", async () => {
  let text = await walk(
    "<body><main>" ++ filler ++
    "<ul><li><div>First item body</div></li><li><div>Second item body</div></li></ul></main></body>",
  )
  let lines = text->String.split("\n")->Array.map(l => l->String.trim)
  T.ok(lines->Array.includes("- First item body"))
  T.ok(lines->Array.includes("- Second item body"))
  T.ok(!(lines->Array.includes("-")))
})

T.testAsync("a marker for an empty block does not label the next one", async () => {
  let text = await walk(
    "<body><main>" ++ filler ++ "<ul><li></li></ul><p>Prose that follows the list</p></main></body>",
  )
  let lines = text->String.split("\n")->Array.map(l => l->String.trim)
  T.ok(lines->Array.includes("Prose that follows the list"))
  T.ok(!(lines->Array.includes("- Prose that follows the list")))
})

T.testAsync("a code block is fenced with its indentation intact", async () => {
  let text = await walk(
    "<body><main>" ++ filler ++ "<pre>def f(x):\n    return x + 1</pre></main></body>",
  )
  T.equal(count(text, "```"), 2)
  T.ok(text->String.split("\n")->Array.includes("    return x + 1"))
})

T.testAsync("display:none and visibility:hidden go, opacity:0 stays", async () => {
  let text = await walk(
    "<body><main>" ++ filler ++
    "<p style='display:none'>Hidden by display</p>" ++
    "<p style='visibility:hidden'>Hidden by visibility</p>" ++
    "<p style='opacity:0'>Faded out but present</p></main></body>",
  )
  T.ok(!(text->String.includes("Hidden by display")))
  T.ok(!(text->String.includes("Hidden by visibility")))
  T.ok(text->String.includes("Faded out but present"))
})

// --- the tidying ------------------------------------------------------------

T.testAsync("runs of spaces between inline nodes are collapsed", async () => {
  let text = await walk(
    "<body><main>" ++ filler ++ "<p><span>foo </span><span> bar</span></p></main></body>",
  )
  T.ok(text->String.includes("foo bar"))
})

T.testAsync("a run of empty blocks collapses to one blank line", async () => {
  let text = await walk(
    "<body><main>" ++ filler ++
    "<p>First para.</p><div> </div><div> </div><div> </div><p>Second para.</p></main></body>",
  )
  T.ok(text->String.includes("First para.\n\nSecond para."))
  T.ok(!(text->String.includes("\n\n\n")))
})

T.testAsync("prose mentioning a fence does not open one", async () => {
  let text = await walk(
    "<body><main>" ++ filler ++
    "<p><span>she wrote ``` </span><span> in a sentence</span></p></main></body>",
  )
  T.ok(text->String.includes("she wrote ``` in a sentence"))
})

T.testAsync("an unterminated fence does not swallow the rest", async () => {
  let text = await walk(
    "<body><main>" ++ filler ++
    "<p><span>before  </span><span> the fence</span></p>" ++
    "<p>```</p>" ++
    "<p><span>after  </span><span> it</span></p></main></body>",
  )
  T.ok(text->String.includes("before the fence"))
  T.ok(text->String.includes("after   it") || text->String.includes("after  it"))
})

// --- the two properties later tickets asked this suite to hold --------------

T.testAsync("a docutils footnote survives only after unstrip-asides runs", async () => {
  // Ticket 051: markdown.js strips `aside`, and docutils emits footnotes as
  // `<aside class="footnote">`. The opt-in recipe retags content-bearing
  // asides as sections; this is the first test to pin it, and it runs the
  // recipe the way a caller does -- off disk, in the page, before markdown.js.
  let html =
    "<body><main>" ++ filler ++
    "<p>Prose with a note<sup class='footnote-reference'>[1]</sup></p>" ++
    "<aside class='footnote-list'><aside class='footnote' id='f1'><p>Footnote body survives.</p></aside></aside></main></body>"
  let page = await set(html)
  let before = await domText(page)
  T.ok(!(before->String.includes("Footnote body survives.")))
  let rescued: int = await runJsFile(page, "skills/using-passenger/scripts/unstrip-asides.js")
  T.ok(rescued >= 1)
  let after = await domText(page)
  T.ok(after->String.includes("Footnote body survives."))
  let again: int = await runJsFile(page, "skills/using-passenger/scripts/unstrip-asides.js")
  T.equal(again, 0)
  let _ = await Pw.closePage(page)
})

T.test("no single-backslash unicode escape hides in markdown.js", () => {
  // Ticket 052: a JSON boundary decodes `\u2028` into the character itself,
  // which ends a regex literal early. The file's rule is that every unicode
  // escape is doubled, and this is an assertion over its bytes -- no browser.
  let source = Fs.readText("skills/using-passenger/scripts/markdown.js")->Option.getOr("")
  let re = RegExp.fromString("(^|[^\\\\])\\\\u[0-9a-fA-F]{4}")
  T.ok(!(source->String.match(re)->Option.isSome))
})
