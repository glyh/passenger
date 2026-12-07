---
id: 093
title: A script's line numbers shift by the blank lines the caller indented with
labels: [wayfinder:task]
status: closed
assignee: lyh (via Claude)
blocked_by: []
---

## Question

`lineOf` (`src/core/Script.res:30`) and `where` (`:121`) number the caller's
lines **against a trimmed source**, while the stack they are given numbers them
against the source as it was actually compiled. `Node.wrap`
(`src/runtime/Node.res:21`) is `"(async()=>{" ++ source ++ "\n})()"` — it adds
nothing before the body, so a source that begins with a newline begins the
compiled unit with an empty line 1, and every frame is numbered one higher than
`lineOf` counts.

A caller writing a template literal indents it:

```js
await script({lane, source: `
    const rows = await Page.$$('.athing');
    return rows.length;
`})
```

Line 1 is empty, `const rows` is line 2. `String.trim` deletes that empty line,
so `lineOf(source, 2)` returns the line *after* the one that threw. And `where`
computes `last` the same way, so the caller's **last** line has no reporting
frame at all (`number > last` filters it out) — a throw on the final line of an
indented script says nothing about where it happened.

Measured 2026-12-06 against lane `9bc5d7325899e05f`, script door as shipped:

    source starts with "\n", throw on its line 2 ("throw new Error('boom-A')")
      error: "Error: boom-A"
      where: "line 3: const y = 2;"            <- the line after it

    same shape, no leading "\n"
      where: "line 2: throw new Error('boom-B');"   <- correct

    source starts with "\n", throw on its last line
      where: ""                               <- nothing at all

    syntax error, source starts with "\n", on its line 2 ("const y = (;")
      error: "Unexpected token ';' (line 3)"  <- one too high
      where: ""

    same, no leading "\n"
      error: "Unexpected token ';' (line 2)"
      where: "const y = (;"

So both branches are wrong: `compile`'s `detail` (`:107`) and `raised`'s
(`:151` via `where`). The count of lost lines is however many the trim ate, so
one blank line shifts by one, a blank line plus a comment line shifts by two.

**Why no test caught it.** Every fixture in `test/Script_test.res` is written
flush — `"var a = 1;\nvar b = 2;\nthrow new Error('nope');"` (`:198`),
`"var x = 1;\nvar y = (;"` (`:185`), and the two `lineOf` cases at `:228`. The
suite is right about the behaviour it asserts and blind to the shape every
caller actually sends, because the recipe in `script`'s own tool description —
`await Page.goto(url); return await Page.innerText("body");` — is presented as
bare lines and so is copied into a template literal indented by four.

## What to decide

- **Number against the untrimmed source, or strip the leading blank lines from
  what is compiled?** The first is one function: split `source` without the
  trim, and let the wrapper line be the only thing filtered from `last`. The
  second changes what the caller's script *is* so that the numbers line up,
  which is a bigger claim than a reporting fix, and it would still need the
  trailing-newline case settled.
- **What `last` means once nothing is trimmed.** A source ending in `"\n"`
  splits to one more element than it has lines, so the naive count re-admits the
  wrapper's own `})()` as a frame the caller wrote — the thing the comment at
  `:118` says the filter exists to prevent. The filter needs to know which line
  the wrapper ends on, which is `Node.wrap`'s fact rather than `where`'s.
- **Whether `lineOf`'s trimming was load-bearing.** It is what makes an
  out-of-range number return `""` instead of throwing, and both callers depend
  on that (`:107` with a stack line, `lineOf(source, 9)` at `test:229`). Whatever
  replaces it has to keep that property, or say why it no longer needs to.
- **Whether the syntax-error message should be renumbered too.** V8 reports the
  line itself (`(line 3)` above), so fixing only the `detail` leaves a message
  that still disagrees with the text under it.

## How it was found

By a session asking the browser whether `Page.innerText("body")` worked, on the
strength of a `Timeout 30000ms exceeded` that turned out to be Playwright
correctly waiting for an `h1` example.com does not have. Nothing was wrong with
the door; the `where` line under the error was pointing at the wrong line, which
is what made the first reading of the failure wrong. Recorded rather than fixed
in passing because the fix is `where`'s contract, not one caller's mistake.

## Answer

`lineOf` and `where` now count against the source as sent: `String.trim` became
`String.trimEnd` in both. Trailing blank lines are still dropped, because the
wrapper's own closing line sits one past the source and a source ending in a
newline would otherwise put an empty line inside the range -- the one-line
offset the comment over `where` says must stay out of the frames. Leading blank
lines are kept, which is the whole fix: `Node.wrap` adds nothing before the
source, so V8's line `n` is the caller's line `n` and only the trimmed count
disagreed.

The same repair covers the `SyntaxError` path: `compile` reads its number off the
first line of V8's stack (`<script>:N`, not the message) and then looked the text
up with `lineOf`, so an indented script's syntax error was reported on the right
line with the wrong text under it.

Measured: two cases added to `test/Script_test.res` -- one over `lineOf` and one
over a template-literal source through `execute`. The second is the one that
would have caught this: it reports `line 3: throw new Error('nope');`, where
before the fix `where` matched nothing at all (the trimmed source was two lines
long, so line 3 was filtered as "past the end") and the caller got an empty
detail.

Not this: the blank-line frame a caller can still see when V8 points at an empty
line of their own source. That is the line V8 reported, and suppressing it would
be the same kind of guess that produced this ticket.
