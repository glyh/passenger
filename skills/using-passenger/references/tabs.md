# Tabs and the shared browser

`SKILL.md` has the part you cannot work without: `script` is the door, and a
call with no `tab` is one-shot. This is everything else about the machinery you
are sharing.

## What is kept

```
script(source, tab?, keep?)    no tab and no keep: the page closes on return
listTabs()                     the kept tabs of this session
closeTabs([tab, ...])          the ones you name
```

A kept tab is one from `keep: true`, one named by a later call, or the page a
call ended `blocked` on. Kept tabs are collected after 15 minutes with no call
naming them, so forgetting one costs a quarter of an hour of memory and no
more. `closeTabs` closes one by name sooner.

**Open a tab to keep only when you will come back to that page** -- a
multi-step form, a login you are about to hand to a person, a list you
paginate. A page read once is cheaper as a one-shot: read it and return the
text.

## The screen is shared and refcounted

`showBrowser` claims it. The viewer stays up until every session that claimed it
has called `hideBrowser`. **Your `hideBrowser` cannot take the window away from
someone else's human, and theirs cannot take it from yours.** The tab you show
is pinned while the claim stands, and so is any tab the human opens during the
handoff -- the idle sweep leaves both alone.

It is a claim on the screen and nothing else. It closes no tab and ends no
session: after `hideBrowser` your kept tabs are still open. `closeTabs` closes
pages by name.

## What crosses the glass

The human is looking at a VNC screen in a browser window, so what reaches the
session is what RFB carries: keystrokes, pointer movement, and clipboard text.

**The clipboard works both ways, but only after a focus change.** The viewer
reads the host clipboard when its window *gains* focus, so the sequence is: copy
on the host, click into the viewer, paste. Text copied while already inside the
viewer does not cross until the window has been left and returned to. Say "copy
it, then click the browser window" rather than just "paste".

**CJK cannot be typed; it must be pasted.** Nothing in the session composes, so
no IME is available — a human cannot type Chinese into the browser they were
just handed. The machinery to lend them the host's fcitx5 exists and is turned
off, because attaching it segfaults the nested Chrome (ticket 067). When someone
says they cannot type, the answer is: copy it on your own machine, click the
browser window, paste.

**Files do not cross by dragging, and never will.** RFB has no file transfer, so
dropping a file on the viewer does nothing — deliberately, since the alternative
was the *host* browser opening it in a window of its own. The way in is the
page's own file input: clicking it opens a file chooser on the human's desktop,
from which any path on the machine can be picked, and the file arrives in the
nested page. **When a site wants an upload, say "click the upload button and
choose the file", never "drag it in".**

Dragging *within the page* — a slider, a reorder, an HTML5 drop target — works
normally, because that is only pointer movement.

## A tab nobody owns

A tab a *human* opens during a handoff has no opener Chrome can trace, so it
belongs to no session. Any session that knows its id may drive or close it, and
the idle sweep collects it once the handoff's screen claim is gone. A tab a page
opens for itself — `window.open`, `target="_blank"` — belongs to the session
that caused it, and is collected with the rest once idle.

## What sessions do not isolate

**Availability.** One profile means one Chrome and one attach, and attaching
initialises every open tab. So a tab wedged mid-navigation in *any* session
slows or fails calls in every session, and freeing it can stop a navigation
another session was making. **Sessions partition ownership, not availability.**
When it happens the tool says which sessions it touched; it cannot prevent it.

`browserStatus` reports `wedged:` for exactly this — `none`, or a count per
kind. Read it when calls have gone slow for no visible reason: the tab causing
it is usually not yours, and the count is the only thing that says so.

**A site.** Agents working the same domain at once share everything that domain
counts — the account, the profile, the address — so they throttle each other,
and a throttled reply is an ordinary-looking page. Running two variants of the
same scrape side by side is the worst case: neither run can distinguish the
site's behaviour from its own interference. **Keep concurrent work on one domain
low, and prefer one agent per site.**

## When the browser is gone

The browser stops after `PASSENGER_IDLE_STOP` — 45 minutes by default — in
which nobody, in any session, called anything, and every kept tab goes with it.
`browserStatus` reports the last stop under `lastIdleStop`, and a call naming a
tab from before it returns `TAB_NOT_FOUND` with the note attached. **The remedy
is to open the page again**: the next call starts a fresh browser, the logins are
still there (the profile outlives the process), and only the tabs are gone.

A `showBrowser` handoff is not interrupted by this: the screen claim holds the
idle stop off while someone is looking at the browser.
