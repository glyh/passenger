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

T.test("a killed tool has no exit status", () => {
  // `None`, same as a tool that could not run -- which is the answer 087 relies
  // on: the session goes ahead with a `wayvnc` it could not ask about.
  T.equal(Proc.status(~timeoutMs=200, "sh", ["-c", "exec sleep 30"]), None)
})
