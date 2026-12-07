// Starting other programs, bounded. The one property that matters: a tool that
// starts and does not stop must not take the caller with it.
//
// Ticket 092: without a `timeout`, `spawnSync` waits forever, and `Launch` asks
// `wayvnc --version` on every nested start -- so a wedged probe is `openLane`
// never returning. `exec` so the killed child is the only process, rather than a
// `sh` killed out from under a `sleep` that outlives the test.

T.test("a tool that exits answers with its stdout", () => {
  T.equal(Proc.run("sh", ["-c", "echo hi"]), "hi\n")
})

T.test("a tool that never exits does not hang the caller", () => {
  // Answers nothing rather than the "hi" it managed first: a half-read probe is
  // parsed as if it were whole.
  T.equal(Proc.run(~timeoutMs=200, "sh", ["-c", "echo hi; exec sleep 30"]), "")
})

T.test("a tool that catches the signal is still killed on time", () => {
  // The first draft signalled SIGTERM and read `signal` -- which is the default
  // and is wrong twice over: `spawnSync` waits for the child to act on it, so a
  // wrapper that traps TERM and exits cleanly ran past the budget (measured
  // 1025 ms on a 200 ms timeout), came back `status: 0, signal: null`, and handed
  // its partial stdout over as if it were an answer. SIGKILL cannot be caught,
  // and the timeout is `error`, not `signal`.
  let began = Date.now()
  let out = Proc.run(~timeoutMs=200, "sh", ["-c", "trap 'exit 0' TERM; echo hi; sleep 5; echo late"])
  T.equal(out, "")
  T.ok(Date.now() -. began < 1000.0)
})

T.test("a killed tool has no exit status", () => {
  // `None`, same as a tool that could not run -- which is the answer 087 relies
  // on: the session goes ahead with a `wayvnc` it could not ask about.
  T.equal(Proc.status(~timeoutMs=200, "sh", ["-c", "exec sleep 30"]), None)
  // And for the child that catches the signal and exits 0, where `status` alone
  // would report success.
  T.equal(Proc.status(~timeoutMs=200, "sh", ["-c", "trap 'exit 0' TERM; sleep 5; exit 0"]), None)
})
