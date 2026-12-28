---
id: 091
title: Warnings are errors, says CLAUDE.md, and a warning 102 has been standing in the build
labels: [wayfinder:task]
status: closed
assignee: lyh (via Claude)
blocked_by: []
---

## Question

`CLAUDE.md` says it twice, plainly:

> Warnings are errors here, set by `rescript.json`'s `compiler-flags` -- the same
> deliberate choice `Directory.Build.props` carried before ticket 071.

`rescript.json` sets `"compiler-flags": ["-w +a-4-9-20-40-41-42-44-45-48-67-70"]`,
which **enables** warnings and disables a list of them. It does not set
`-warn-error`, and warning **102** (polymorphic comparison introduced) is not in
the disabled list — so it is emitted, and the build succeeds anyway.

Measured 2026-10-16, `npm run build` on `trunk` (three warnings, all the same
number, all in one function):

    Warning number 102
    src/shell/NestedSessions.res:144
      fields->Array.get(4)->Option.flatMap(v => Int.fromString(v)) == Some(pid)

**Pre-existing and not introduced by ticket 089**, which is what prompted the
look: the same expression is at `5a86779` too (`git show 5a86779:src/shell/NestedSessions.res`,
line 112 — it moved to 144 when that ticket relocated `pidsRunning`). It is
`coredumpOf`'s pid match, comparing `option<int>` with `==`, which is structural
and correct here, so this is not a bug report about the comparison.

## What to decide

- **Which is wrong, the flag or the sentence?** Either `compiler-flags` gains
  `-warn-error +102` (and the expression is rewritten as `switch` or `Int.equal`,
  which is likely what the warning wants), or `CLAUDE.md` stops making the claim
  — the honest options are "make it true" and "say less", not a third one.
- **Whether a standing warning is worth spending a build on at all.** The
  argument for making it true is the one `npm test` already rests on: a stale
  `.res.mjs` that still passes while its `.res` no longer compiles is the failure
  mode an in-source build invites, and `CLAUDE.md` names that as its reason for
  building first. A warning nobody has to act on is the same invitation one
  notch quieter.
- **Whether any others are hiding.** `-w` output was only read by eye here; the
  count (3) came from grepping one build log. If the flag is going to become
  `-warn-error`, what turns red is worth knowing before the flag lands.

## How it was found

While merging ticket 089, whose fork reported it as a pre-existing warning it had
deliberately left alone. Verified against the base commit rather than taken from
the report.


## Answer

Made true rather than said less. `rescript.json`'s `compiler-flags` gained
`"-warn-error +a"`, so every warning the `-w` list enables now fails the build.

Two sites were standing in the way, not one. The three 102s were all in
`coredumpOf` (`src/shell/NestedSessions.res`), where the pid match compared
`option<int>` and two `option<string>`s with `==`; it is a `switch` on the
three fields with `===` for the string and int now. The ticket had counted only
the 102s from one grep; a clean build also emitted a **warning 3** at
`src/shell/Launch.res:47` — `String.sliceToEnd` deprecated — now `String.slice(
~start=1, ~end=tag->String.length)`. The flag and both fixes are one change:
turning warnings into errors cannot land without fixing what is already med
yellow.

Verified: `npx rescript clean && npx rescript build` compiles 60 modules with
no diagnostics; `npm test` 188/188. CLAUDE.md's sentence is now true as written.
