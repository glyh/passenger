---
id: 067
title: An attached input method segfaults the nested Chrome
labels: [wayfinder:task]
status: closed
assignee: lyh (via Claude)
blocked_by: []
---

## Question

[066](066-an-ime-in-the-session.md) gave the session an IME and it works -- typed
into, by hand, in Chinese, before any of it was wired in. Wired in, it crashes
the browser.

Two trials through the shipped code path, fresh profile each, one variable apart:

    PASSENGER_IME=none      chrome survived 60s      segfaults in log: 0
    PASSENGER_IME=fcitx5    chrome DIED after ~0s    segfaults in log: 1

    session.sh: line 43: 1642099 Segmentation fault (core dumped)
      'google-chrome-stable' '--remote-debugging-port=9501' ... 'about:blank'

Chrome reaches `DevTools listening` first and dies a moment later, so it is not
a failure to start; something kills it once it is up.

**It is not about reusing the human's instance.** Attaching a *separate* fcitx5
on a private bus, to a session that had come up cleanly without one, crashed it
the same way. So the trigger is an input method being present on the display at
all, not which process provides it.

**And it did not always do this.** The hand-run spike that proved the idea had
fcitx5 attached to a live session for minutes while a human typed Chinese into
the nested browser. What differs between that and the trials is not yet known --
candidates are the moment of attach relative to Chrome's surfaces existing,
whether a page had focus, and whether the crash was simply not noticed then,
since the session had no log before 066 added one.

So: why does Chrome die, and can the IME be had without it?

## What is already known

- ~~`--ozone-platform=wayland` and `--ozone-platform-hint=auto` reach the nested
  Chrome from the human's `~/.config/chrome-flags.conf`~~ -- settled by
  [061](061-chrome-platform-from-a-dotfile.md), which now passes the platform
  itself and keeps that file out of the session entirely. **It was not the
  cause.** Retried on controlled flags, Chrome still segfaulted 0.2s after
  announcing CDP. That retry was contaminated -- a second Passenger server on
  the machine restarted the daemon on port 9222 underneath it, from an older
  build -- so it is one datapoint, not a clean pair like the two above; worth
  redoing when nothing else is holding the port.
- Chrome logs `'--ozone-platform=wayland' is not compatible with Vulkan` on every
  start, with or without an IME. Probably unrelated; recorded so the next person
  does not chase it twice.
- The crash is of the process the session script waits on, so the teardown fires
  correctly and takes the compositor with it -- which is why it presents as "the
  session vanished" rather than as a broken browser.

## Where to look

1. **The core dump.** It is a real segfault with `(core dumped)`; a backtrace
   naming the frame would answer the whole question, and nobody has looked yet.
2. **`--wayland-text-input-version`.** Chromium has taken text-input v1 and v3
   through several incompatible spellings; if it is negotiating a version fcitx5
   answers differently, that is both the bug and the fix.
3. **Timing.** Attach after a page has focus, rather than at session start --
   one trial did attach six seconds in and still crashed, but that page was
   `about:blank` with nothing focused.
4. **Another IME.** ibus speaks the same protocol; if it does not crash, the
   fault is fcitx5's side of it.

## Meanwhile

`PASSENGER_IME` defaults to `none`, and the whole mechanism is one D-Bus call
behind it. A browser that cannot compose is worse than one that can; a browser
that does not start is worse than both.


## Answer

**What killed it was `libxkbcommon`.** Nobody had read the crash dumps; six of
them survive in `~/.config/google-chrome/Crash Reports/completed/` from
2026-08-25 13:54-14:15, matching the trials. Parsed, all six are the same
signal: `SIGSEGV`, exception address in `libxkbcommon.so.0` at offset
`0x2c911` -- the `xkb_state_update_key` / `xkb_state_update_latched_locked`
region -- with the return stack entirely in Chrome's keyboard-layout path.
That is the same engine whose `No current XKB state` line the session log has
carried all along (it is still printed, and is harmless on its own): an input
method being present changes how Chrome drives the xkb state, and the old
libxkbcommon died there.

**It does not reproduce on this machine any more.** The three moving parts
were each updated after the report: fcitx5 5.1.25 (Dec 3), libxkbcommon
1.13.3 (Dec 7, replacing the build the dumps were taken against) and Chrome
159.0.8154.112 (Dec 20). Three clean trials on 2026-12-28, fresh temp state
and spare ports, one at a time:

- `PASSENGER_IME=fcitx5` x2 -- Chrome alive at 25s (and 70s in an earlier
  run), `browserStatus` up the whole way, `script` with `Page.click` +
  `Page.keyboard.type('ni')` returned; `fcitx5`'s own `DebugInfo` reported
  `Group [wayland:wayland-3] has 2 InputContext(s)`, so the session's display
  was genuinely being served.
- `PASSENGER_IME=none` x1 -- identical, with no nested wayland group (control).

No `Segmentation fault` line, no new core, no crashpad dump from the session
stops beyond the usual minidump a `stop --force` produces. The earlier
contamination 061 recorded (a second Passenger server restarting Chrome on
9222) was ruled out this time: every trial had its own state dir and ports.

**So the IME is had by default again.** `Config.imeCommand` now defaults to
`fcitx5` (`PASSENGER_IME=none` to opt out); README's IME section and env table
record the finding. The mechanism itself was already right -- one D-Bus
`OpenWaylandConnection` call, no second daemon -- and it fails soft when no
fcitx5 is running (`session.log` records `no IME: fcitx5 did not answer`).
What is not claimed: that this is a permanent fix, which is why the escape
hatch and the record of what to look for (libxkbcommon in the dump) stay
written down.
