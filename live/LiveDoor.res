// The six tools, driven over stdio the way a client drives them.
//
// Not a test: it opens real tabs against the shared browser, navigates the
// public web, and provokes each of the three script failures. What it proves
// that a unit test cannot is that the transport, the schemas and the reply shape
// all agree with each other.

let short = text => text->String.length > 300 ? text->String.slice(~start=0, ~end=300) ++ "..." : text

let main = async () => {
  let client = Mcp.client({"name": "live-door", "version": "0"})
  await client->Mcp.connectClient(
    Mcp.stdioClient({
      "command": "node",
      "args": ["src/cli/Entry.res.mjs", "serve"],
      "cwd": Node.cwd(),
      "stderr": "inherit",
    }),
  )

  let call = async (name, args) =>
    switch await client->Mcp.callTool({"name": name, "arguments": args}) {
    | reply =>
      let text = (reply["content"]->Array.getUnsafe(0))["text"]
      Console.log(`${name} -> ${short(text)}`)
      Some(text)
    | exception JsExn(e) =>
      Console.log(`${name} !! ${JsExn.message(e)->Option.getOr("?")}`)
      None
    }

  Console.log(
    "tools: " ++ (await client->Mcp.listTools)["tools"]->Array.map(t => t["name"])->Array.join(", "),
  )

  // No lane to open: keep the first page so the sequence has a tab to continue.
  let ran = await call(
    "script",
    {
      "keep": true,
      "source": `await Page.goto('https://www.chinanews.com.cn/');
return { title: await Page.title(), emoji: '😀 腾冲',
         n: await Page.evaluate(() => document.querySelectorAll('a').length) };`,
    },
  )
  let tab =
    ran
    ->Option.flatMap(t => t->JSON.parseOrThrow->JSON.Decode.object)
    ->Option.flatMap(o => o->Dict.get("tab"))
    ->Option.flatMap(v => v->JSON.Decode.string)
    ->Option.getOr("")

  // A one-shot call opens its page and closes it on return, so no tab comes back.
  let _ = await call(
    "script",
    {"source": "await Page.goto('https://example.com/'); return Page.title();"},
  )

  // The same tab again, which is what continuing a sequence looks like.
  let _ = await call("script", {"tab": tab, "source": "return Page.url();", "checkWall": false})

  // The three failures, each naming which one it was.
  let _ = await call("script", {"tab": tab, "source": "const a = 1;\nthrow new Error('deliberate, line 2');"})
  let _ = await call("script", {"tab": tab, "source": "var x = 1;\nvar y = (;"})
  let _ = await call("script", {"tab": tab, "source": "return Page.locator('body');"})

  // What ticket 074 opened up, over the wire rather than in a unit test: node's
  // own globals are in scope, `require` reaches a module, and the renamed
  // per-operation budget is accepted by the schema at the door.
  let _ = await call(
    "script",
    {
      "tab": tab,
      "source": "return [typeof fetch, typeof process, require('node:os').platform()].join();",
      "checkWall": false,
      "operationTimeoutSeconds": 5,
    },
  )

  let _ = await call("listTabs", Dict.make())
  let _ = await call("script", {"source": "return 'a second kept tab';", "keep": true, "checkWall": false})
  let _ = await call("listTabs", Dict.make())

  // A tab id nobody handed this session is refused, and cannot tell that from absent.
  let _ = await call("script", {"tab": "deadbeef", "source": "return 1;"})

  let _ = await call("closeTabs", {"tabs": [tab]})
  let _ = await call("browserStatus", Dict.make())

  await client->Mcp.closeClient
}

main()->Promise.ignore
