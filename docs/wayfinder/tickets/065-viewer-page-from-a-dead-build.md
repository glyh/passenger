---
id: 065
title: The viewer answers from whichever build got the port first
labels: [wayfinder:task]
status: closed
assignee: lyh (via Claude)
blocked_by: []
---

## Question

`viewer.html` is an embedded resource, so the page a human sees comes from
whichever `--serve-viewer` process holds 6080. That process is not restarted
when the binary changes, and [058](058-the-port-answers-not-with-our-page.md)'s
identity check says it does not have to be:

    /// Identity has to survive a rebuild -- an older build of this tool left
    /// serving the port is still ours -- so it is this one stable line rather
    /// than the whole page compared byte for byte.
    public const string PageMark = "<title>passenger</title>";

Which is right for the problem 058 solved -- a *foreign* process squatting the
port, where the remedy is to name it and refuse -- and wrong for the case that
actually happened. A `--serve-viewer` from a build no longer in the working
tree passed the check, kept the port, and served its own compiled-in copy of
the page. Three committed fixes to the viewer were invisible to the human
testing them, every tool call reported success, and the only symptom was that
nothing worked:

    pid 1437441  xs7j8nk...-passenger-0.1.0  --serve-viewer 6080   <- serving
    pid 1611820  m0fi5da...-passenger-0.1.0                        <- running

    curl 127.0.0.1:6080 | grep -c clipboardPasteFrom  ->  0

**This is not only about rebuilds.** Two live sessions on one machine share the
port the same way, so the assets a human is handed are whichever passenger
started first -- which nothing in the reply says, and which is exactly the class
of correlation bug this map was opened for.

## What to decide

- **What "ours" should mean.** The narrow fix is a mark that carries a build
  identity -- the assembly's informational version, or a hash of the page
  itself -- so `Serving(port)` can distinguish ours-and-current from
  ours-and-stale.
- **What to do with a stale-but-ours server.** Refusing is wrong here: the rule
  that this tool "will not kill a process it did not start" exists to protect
  *other people's* processes, and this one is ours by construction. Killing and
  re-execing it is the obvious remedy, and it is what a human does by hand
  today. Worth stating in the ticket that closes this, so the exception is
  deliberate rather than a hole in the rule.
- **Whether the page should be a file rather than a resource.** Serving it from
  the store path the running binary knows would make the whole question moot for
  rebuilds, at the cost of a runtime path that can be missing. Probably not
  worth it -- but it is the alternative, and it should be dismissed on purpose.
- **What the reply should say.** `showBrowser` returns a URL today. If a viewer
  can be served by a different build than the one answering the call, saying so
  once is cheaper than the hour this cost.

## How it was found

Ticket 063's viewer work -- clipboard both directions, focus on connect, drops
refused -- tested by a human immediately after the commit, with all three
landing in a binary nothing was running.

## Answer

Built. The viewer port is now asked not merely "is this our page?" but "is
this the page *this build* serves?".

- **`Webserve.classify` learned the difference** — `Current`, `Stale`,
  `Foreign`, `Down`. `Current` compares the fetched body byte for byte with
  `page()`, which is what `serve` actually hands out under both node and the
  bun-compiled single file; there is no second version string to drift out of
  sync with the asset. A build that changed only server-side code serves an
  identical page and is rightly `Current`; the build that changed the viewer
  is `Stale`, and the `pageMark` still separates both from someone else's
  server.
- **A stale server is replaced, not refused.** `ensure` returns
  `option<ensured>` — `Ready` (this build's server was already up), `Started`,
  `Replaced` — and on `Stale` stops the old process via the pid `listenerOn`
  names, **only** when its command line carries `--serve-viewer` and this port
  (`isOurServerCommand`). SIGTERM, wait, SIGKILL fallback, then start this
  build's server. A stranger on the port is still `PortInUse` with the pid
  named; an unidentifiable or unkillable stale server refuses the same way.
- **The reply says when it replaced one.** `showBrowser`'s `opened ...` and
  `open ...` replies append `(replaced a stale viewer page server shared by
  all sessions)` when `ensure` returned `Replaced`; a no-op otherwise. The
  local window path now calls `ensure` even when the window is already open:
  `Ready` keeps `viewer already open`, while `Replaced`/`Started` closes and
  reopens the window, since an open page does not reload itself or recover
  from a server that was down when it loaded.
- **Tests**: five new cases in `test/Webserve_test.res` pin `classify`'s four
  outcomes against the real `page()` and `isOurServerCommand`'s gate; suite
  188/188. End-to-end smoke (scratch run outside the repo, not committed): a
  fake older-build server on the port reading as `Stale`, `ensure` returned
  `Replaced`, `GET /` then returned this build's page, the old pid was gone,
  and a second `ensure` returned `Ready`.

### Accepted consequences, not open questions

- One port is machine-wide: two live builds of passenger will replace the
  shared server each time the other calls `ensure`, and the last caller's
  build wins. That is what the reply's note is for, and it is better than the
  old silent stale page.
- Replacement identity is the page bytes, so a build that changes only the
  noVNC tree or server code reads as `Current` — which is correct for the page
  a human is served, and deliberately not a whole-binary version check.
- Not exercised as a test: two processes racing to replace the stale server at
  once. The second's `stopStale` finds no listener and `start` polls `serving`,
  so the losing server is harmless; the race is left as accepted rather than
  claimed as handled.
