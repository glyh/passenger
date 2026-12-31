---
id: 096
title: A Wayland seat event can spin the browser main thread at 100%
labels: [wayfinder:research]
status: closed
assignee: lyh (via Claude)
blocked_by: []
---

## Question

Why does the passenger Chrome sit at ~96% of one core (plus its nested sway at
~19%) with no page doing anything — and specifically what inside Chrome is
burning that CPU?

## Answer

Observed on 2026-12-31 ~15:39–16:11 UTC: the shared Chrome (pid 2971711, the
`--user-data-dir=/home/lyh/.local/share/passenger/chrome-profile` instance on
port 9222) held ~96% of one core from session start (~13 min CPU time in 13 min
wall) while every renderer was 0.0–0.2%, GPU 2.8%, all debugger targets
`about:blank`. sway (2971182) sat at 19% beside it.

**What it was.** `sudo perf record -g -p 2971711` (8 s, 4069 samples, 3899 on
the browser main thread TID 2971711) — symbolized with the official Chrome 159
debug info zip (`google-chrome-debug-info-linux64-159.0.8154.112.zip`, build ID
`a0023096d4db1b947bb7cd4ce8198897c9bfdb4b`, installed at
`/usr/lib/debug/.build-id/a0/023096d4db1b947bb7cd4ce8198897c9bfdb4b.debug`).
Every sample sat in one call chain rooted at a Wayland seat-capabilities event:

    base::MessagePumpGlib::Run
      ffi_call_unix64
        ui::WaylandSeat::HandleCapabilities(void*, wl_seat*, unsigned)
        ui::WaylandWindowManager::UpdateActivationState()
        ui::WaylandToplevelWindow / DesktopWindowTreeHostPlatform::OnActivationChanged
        DesktopNativeWidgetAura::HandleActivationChanged
        wm::FocusController::FocusAndActivateWindow
        wm::FocusController::SetActiveWindow
        DesktopNativeWidgetAura::OnWindowActivated
        views::FocusManager::StoreFocusedView / RestoreFocusedView
        views::FocusManager::SetFocusedViewWithReason
        views::View::Blur / Focus
        OmniboxViewViews::OnBlur / OnFocus
        LocationBarView::OnOmniboxBlurred / OnOmniboxFocused
        views::FocusRing::RefreshLayer
        views::View::SetPaintToLayer / CreateLayer / DestroyLayerImpl
        views::View::ReorderLayers -> CollectChildLayers (recursive)

Leaves: `PrefValueStore::GetValueFromNonDefaultStores` 7.6%,
`PrefService::GetInteger` 1.0%, PartitionAlloc alloc/free +
`RawPtrBackupRefImpl` atomics ~29%, `memcmp` ~1.3% (a binary search over a
string table). The 18 outer frames were identical in all 3899 stacks — the
thread never left that chain for the whole capture.

Earlier, without symbols: the flat profile was 85% Chrome's own code / 13%
libc `__memcmp_avx2_movbe` (disassembled the hot libc region to identify it),
36% PartitionAlloc + `base::RefCounted` release atomics. CDP tracing showed no
renderer work, `UpdateLayer` ~106/s and `Commit` ~11–14/s. (The first
file-name guesses from neighbouring string literals — `wayland_seat.cc`,
`desktop_native_widget_aura.cc`, `animating_layout_manager.cc` — were mostly
right and are now superseded by the symbols above.)

**The trigger is fcitx5's `OpenWaylandConnection`.** `SIGSTOP` on the user's
fcitx5 (pid 3228) for 4 s took Chrome from 99% -> 2% and sway 19% -> 0%;
`SIGCONT` restored 99% within a second. Nothing was killed; fcitx stayed
attached (`Group [wayland:wayland-4] has 2 InputContext(s)`). This is the same
attachment `session.sh` / `assets/session/ime.sh` makes for every session, and
the default `PASSENGER_IME=fcitx5` that 067 put back.

`session.log` from the same tid logs
`ui/events/ozone/layout/xkb/xkb_keyboard_layout_engine.cc:986] No current XKB
state` in bursts — the guard 159.0.8154.112 carries for "fcitx5 firing on first
input activation", harmless per 067, and not the loop (the log is not growing
while it spins).

**It self-cleared** around 16:11–16:12 UTC: same pid dropped to 0% and sway to
0%, coinciding with another client using the shared browser (SSL handshake
lines in `session.log` at 16:12:55); fcitx still attached. So it is a stuck
state, not a per-call cost.

**Not established:** whether `WaylandSeat::HandleCapabilities` fires repeatedly
(a seat-capabilities storm over the Wayland connection) or once and loops
inside the activation/focus path. The bpftrace uprobe counter was set up after
the spin had ended and read 0 hits. Also note `ffi_call_unix64` as the caller:
the stack crosses a libffi/GObject closure boundary.

## What a fix would have to be

See [Stop the Wayland seat event from spinning the browser main
thread](097-stop-the-seat-event-spinning-the-main-thread.md). The next
occurrence should count uprobe hits on
`_ZN2ui11WaylandSeat18HandleCapabilitiesEPvP7wl_seatj` and
`UpdateActivationState` before deciding whether the fault is fcitx5's seat
churn or Chrome's focus loop.

Evidence on disk: `/tmp/pg3.data` (root-owned), `/tmp/pg3u.data`,
`/tmp/chrome-symbols.zip`, `/tmp/chrome-symbols/debug-info/chrome.debug`.

## Follow-up: it is an event storm, and the source is the virtual keyboard

Measured in a throwaway session the same day (state `/tmp/rig096`, CDP port
19333, IME off at first so the session was idle): attaching fcitx5 by hand with
`dbus-send ... OpenWaylandConnection string:"wayland-2"` took the rig Chrome's
main thread from ~0% to 97% within seconds. bpftrace uprobes over 3 s:

    ui::WaylandSeat::HandleCapabilities        24040   (~8000/s)
    WaylandWindowManager::UpdateActivationState 24797
    views::FocusManager::SetFocusedViewWithReason 40959
    views::FocusRing::RefreshLayer              41837
    views::FocusManager::RestoreFocusedView     30755

So `HandleCapabilities` is not one stuck call; it is invoked ~8000 times a
second. In the same window, sway (3212514, loaded with its Arch debuginfo) had:

    handle_virtual_keyboard   13364 / 2 s
    seat_add_device           13365 / 2 s
    seat_remove_device        13366 / 2 s
    seat_update_capabilities  26732 / 2 s

`swaymsg -t get_inputs` showed a `wlr_virtual_keyboard_v1`;
`swaymsg -t get_seats` sampled repeatedly alternated `"capabilities": 0` and
`2` (WL_SEAT_CAPABILITY_KEYBOARD) — a virtual keyboard device is added and
removed thousands of times a second, and each add/remove sends
`wl_seat.capabilities` to every client (Chrome included).

Who owns the virtual keyboard? fcitx5's `libwaylandim.so` carries the option
text verbatim: *"If enabled, when using zwp_input_method_v2, do not create and
destroy zwp_virtual_keyboard_v1 on activate and deactivate. This may workaround
some bug in certain Compositor, including Sway<=1.9, RiverWM<=0.3.0."* — i.e.
by default it creates one on activate and destroys it on deactivate. The loop
is: seat capabilities change -> Chrome `HandleCapabilities` ->
`UpdateActivationState` -> focus save/restore on the omnibox -> text-input
activation flips -> fcitx5 activates/deactivates and creates/destroys its
virtual keyboard -> sway add/remove device -> seat capabilities change again.

Controls: minimal sway + fcitx attached, no Chrome (`/tmp/minsway`) -> no
virtual keyboard, sway 0%; minimal sway + wayvnc + fcitx, still no Chrome ->
still no virtual keyboard, sway 0%. So Chrome is needed for the loop, fcitx5
for the virtual-keyboard churn. Rig cleaned up; the shared session was never
touched.

Fix confirmed on the same rig: fcitx5's `PersistentVirtualKeyboard=True` in
`~/.config/fcitx5/conf/waylandim.conf` — written **sectionless** (`[WaylandIM]`
makes fcitx ignore it; `busctl ... GetConfig fcitx://config/addon/waylandim`
shows the live value), then an fcitx5 restart. After re-attaching fcitx5 to the
rig display: Chrome 2%, sway 0%, `get_seats` capabilities steady at 2, and the
`wlr_virtual_keyboard_v1` device persists (created once, never destroyed). The
setting is the human's own fcitx config and applies to every Wayland display
fcitx serves. See 097 for the passenger-side hardening.
