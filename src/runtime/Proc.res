// Starting other programs, bound thinly.
//
// Three shapes are needed and they are genuinely different acts, so they are
// three bindings rather than one with flags:
//
//   run       a tool that answers on stdout and exits (wlr-randr, wayland-info)
//   spawn     a long-lived child this process keeps a handle on
//   detach    a child that must outlive this process -- sway, and the viewer's
//             server. `detached` plus `unref` is what `start_new_session=True`
//             was on the Python side; .NET needed neither because a child of a
//             UseShellExecute=false start already survives its parent.
//
// Every environment here is layered over the current one rather than replacing
// it: passing a bare dictionary drops PATH, and the command then cannot be found
// even though it is installed. That was a real bug on the C# side and the
// comment there says so.

type child
type result

@module("node:child_process") external spawnRaw: (string, array<string>, {..}) => child = "spawn"
@module("node:child_process")
external spawnSyncRaw: (string, array<string>, {..}) => result = "spawnSync"

@get external stdoutOf: result => Nullable.t<string> = "stdout"
@get external statusOf: result => Nullable.t<int> = "status"
@get external signalOf: result => Nullable.t<string> = "signal"
@get external errorOf: result => Nullable.t<{..}> = "error"
@get external pidOf: child => Nullable.t<int> = "pid"
@send external unref: child => unit = "unref"
@send external killChild: (child, string) => unit = "kill"

@val @scope("process") external env: Dict.t<string> = "env"

/// The current environment with these entries laid over it.
let withEnv = extra => {
  let merged = Dict.make()
  env->Dict.forEachWithKey((value, key) => merged->Dict.set(key, value))
  extra->Dict.forEachWithKey((value, key) => merged->Dict.set(key, value))
  merged
}

/// How long a probe gets before it is killed.
///
/// Until ticket 092 nothing was passed at all, on the reading below -- that a
/// tool which will not start is the failure to design against. A tool that
/// *starts and does not stop* is the other one, and `spawnSync` waits on it
/// forever. `Launch` asks `wayvnc --version` on every nested start, so a wedged
/// probe is a session that never starts and a caller that never hears back, the
/// failure this project names as the worst kind (085 exists because of it).
///
/// Every caller returns in well under a second when it returns at all, so the
/// budget is for the pathological case and not a limit on real work. It is a
/// wall the caller cannot see past, though: `spawnSync` blocks this process's
/// whole event loop, so `Geometry.fit`'s two or three chained probes are 20-30s
/// of a deaf server if the Wayland sockets hang rather than answering.
///
/// `killSignal` is SIGKILL, which is not the default and has to be: with
/// SIGTERM, `spawnSync` waits for the child to act on it, so a wrapper that
/// traps TERM and exits cleanly held the caller for the full duration and
/// reported `status: 0` -- measured 1025 ms against a 200 ms budget, and the
/// partial stdout came back as if it were an answer. SIGKILL cannot be caught,
/// so the deadline is real. A grandchild survives it: the throttle is on this
/// side of the fork, and `Launch`'s probe has no children.
let probeMs = 10_000

/// Run a tool and return its stdout, or "" if it could not run at all.
///
/// Failures are swallowed because every caller is improving the picture, never
/// keeping the session alive -- a missing tool should cost sharpness, not the
/// browser. A killed child answers nothing rather than its partial output,
/// because half a version string is worse than none: `neatvncVersion` would
/// parse it. Failing open is deliberate there -- 087's check then allows a
/// `wayvnc` it could not identify, which is the same thing it did while the
/// probe could not run at all.
let run = (~env as extra=?, ~timeoutMs=probeMs, command, args) =>
  switch spawnSyncRaw(
    command,
    args,
    {
      "encoding": "utf8",
      "timeout": timeoutMs,
      "killSignal": "SIGKILL",
      "env": switch extra {
      | Some(e) => withEnv(e)
      | None => env
      },
    },
  ) {
  | result =>
    switch (result->signalOf->Nullable.toOption, result->errorOf->Nullable.toOption) {
    | (Some(_), _) | (_, Some(_)) => ""
    | _ => result->stdoutOf->Nullable.toOption->Option.getOr("")
    }
  | exception _ => ""
  }

/// Run a tool for its exit status alone. `None` if it could not run, which
/// includes the killed-on-timeout case -- but not because `status` is null
/// there, which it is not: `spawnSync` reports `status: 0` for a child that
/// caught the signal and exited cleanly. The timeout is `error` (ETIMEDOUT), so
/// that is what is read.
let status = (~env as extra=?, ~timeoutMs=probeMs, command, args) =>
  switch spawnSyncRaw(
    command,
    args,
    {
      "encoding": "utf8",
      "timeout": timeoutMs,
      "killSignal": "SIGKILL",
      "env": switch extra {
      | Some(e) => withEnv(e)
      | None => env
      },
    },
  ) {
  | result =>
    switch result->errorOf->Nullable.toOption {
    | Some(_) => None
    | None => result->statusOf->Nullable.toOption
    }
  | exception _ => None
  }

/// Start a child that must outlive this process, and return its pid.
///
/// stdio to /dev/null throughout, which is what keeps it from holding this
/// process's own streams open -- and that matters here more than it did on the
/// C# side, because stdout is the JSON-RPC transport.
let detach = (~env as extra=?, command, args) =>
  switch spawnRaw(
    command,
    args,
    {
      "detached": true,
      "stdio": "ignore",
      "env": switch extra {
      | Some(e) => withEnv(e)
      | None => env
      },
    },
  ) {
  | child =>
    child->unref
    child->pidOf->Nullable.toOption
  | exception _ => None
  }
