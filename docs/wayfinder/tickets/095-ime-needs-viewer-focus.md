---
id: 095
title: IME input does not work until the viewer window takes focus
labels: [wayfinder:task]
status: closed
assignee: lyh (via Claude)
blocked_by: []
---

## Question


## Question

Reported by the owner while trying the freshly re-enabled IME
([067](067-ime-crashes-the-nested-chrome.md)) by hand through the viewer, on
2026-12-28:

1. First attempt: the fcitx5 candidate popup appeared **in the wrong place**,
   and the text being composed through the IME **did not appear in the focused
   textarea** -- while ordinary English typing through the same viewer worked.
2. A moment later, without any code change, it worked: the candidate popup
   was where it belonged and the composed text landed in the box. The owner
   suspects the *outer* VNC viewer window was holding the focus during the
   first attempt.

The session was a fresh default session started by `passenger show` with
`PASSENGER_IME` at its new default `fcitx5`; `fcitx5`'s `DebugInfo` showed
`Group [wayland:wayland-2] has 2 InputContext(s)` from session start, so the
IME was attached throughout. Only the first-attempt behaviour is unexplained.

**What is known about the focus path today:**

- `assets/web/viewer.html` calls `rfb.focus()` once, in the RFB `connect`
  handler. The only other `focus` listener is on `window` and it does the
  host-clipboard `pushHostClipboard()`, not `rfb.focus()`. So if the viewer
  window does not have keyboard focus at the moment `connect` fires, or loses
  it and gets it back, the canvas is never re-focused by this page.
- Ticket 063 already found and fixed one version of this: the noVNC canvas did
  not have focus on open, so the first shortcut landed on the host desktop;
  `rfb.focus()` on connect replaced a larger scheme. That was tested for
  shortcuts, not for whether the *host* window itself is focused when connect
  runs, or for IME composition crossing the boundary.
- The viewer window is spawned detached by `Present.openWindow`
  (`Proc.detach` + `--app=`, no activation request). The host compositor decides
  whether a new window takes focus.
- The IME is one fcitx5 process serving two Wayland displays: the host's
  `wayland:` and the nested session's `wayland:wayland-2`. A mispositioned
  candidate popup is consistent with fcitx5's candidate window being drawn on
  the host display (at host pointer coordinates) while the input context that
  should own it lives on the nested display; or with the nested pointer being
  somewhere stale when composition starts. Not measured either way.

**Hypotheses to separate before changing anything:**

1. **Viewer window focus.** Host compositor opened the viewer without focus;
   `rfb.focus()` ran on a document that was not focused, so the first keys /
   fcitx5 interaction went to whatever was (the outer desktop / previous
   window). Candidate fix shape: re-focus in the `window` `focus` listener
   (`rfb.focus()` alongside `pushHostClipboard()`), assert the window really
   took focus, or ask the host to raise it at open.
2. **Nested compositor focus.** sway did not give Chrome keyboard focus until
   the first click inside the framebuffer, so the first keypresses had no
   nested input context; English went through because RFB key events still
   reached something, IME composition did not. Check `swaymsg -t get_tree` /
   focused view on a fresh session before any click.
3. **fcitx5 candidate window placement across two displays.** Its popup is a
   Wayland surface on one of the two connections; whether it appears in the
   nested framebuffer or on the host desktop (and where) has not been observed
   from inside this side. Compare with host display vs nested display, and with
   `wayvnc --render-cursor`.

**What would close it:** a reproducible first-attempt failure (a scripted
`show` + immediate keys, or steps a human can repeat) and whichever of the
three is the cause fixed, or the finding that it is fcitx5's own cross-display
candidate-window behaviour and cannot be fixed from this repo. Keep the
existing behaviour when it works: nothing here may make focus stealing worse
for a human who is already typing in another window.

## Answer

**Closed: the viewer page now re-focuses the canvas whenever its window takes
keyboard focus — and the original first-attempt failure did not reproduce
under the current code.**

What was measured: an isolated setup (own outer sway standing in for the host
display, viewer Chrome on it at 1280x720, a fresh passenger session with the
nested sway/Chrome, fcitx5 attached by `showBrowser` via the new 097 path, a
`data:` page with a focused textarea). Before any click: outer sway had the
viewer focused, nested sway had Chrome focused (`swaymsg -t get_tree`), and
typing through the noVNC viewer page (`page.keyboard`) produced `abc`, then
after Ctrl+Space `nihao` + Space committed `你好` into the nested textarea —
first attempt, no retry. So hypotheses 2 and 3 did not reproduce here; the
2026-12-28 report overlapped 096's fcitx virtual-keyboard seat storm (fixed by
097 attach-on-present plus `PersistentVirtualKeyboard=True`), which is the
likely cause of the transient failure.

The real hole was hypothesis 1: `viewer.html` called `rfb.focus()` only once,
inside the RFB `connect` handler, while the only `window` `focus` listener
called `pushHostClipboard()`. A viewer launched unfocused therefore connected
while unfocused and never re-focused its canvas when the window later gained
focus. Fixed in `assets/web/viewer.html`: `onWindowFocus` calls `rfb.focus()`
and `pushHostClipboard()`, registered on `window` focus and removed on RFB
disconnect (also stops leaking a listener per reconnect). Verified live via
CDP: blur the canvas -> `BODY`, dispatch window `focus` -> `CANVAS`. Test added
in `test/Webserve_test.res`; `npm test` 209 pass.

Not measured: on the real host compositor (the check used a headless sway), or
the exact screen coordinates of fcitx5's candidate popup (the committed text
and preedit were correct; popup placement was not observed).
