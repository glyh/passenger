// Node's own surface, bound thinly. Nothing here is Passenger's; it is the
// runtime the C# side got from the BCL, in the shape ReScript can call.

type vmContext
type script

@module("node:vm") external createContext: 'a => vmContext = "createContext"

// `new vm.Script`, not `SourceTextModule`. The module form carries top-level
// `await` natively but has no top-level `return`, and a caller writes
// `return`. Wrapping the source in an async IIFE gives both -- and because the
// prefix carries no newline, line 1 of the caller's source is still line 1 in
// a stack trace, which is the property ticket 023 bought for the C# door with
// a file path and emitted debug information. Measured: a throw on line 3 is
// reported as `<script>:3`.
@module("node:vm") @new
external script: (string, {"filename": string}) => script = "Script"

@send external runInContext: (script, vmContext) => promise<'a> = "runInContext"

let wrap = source => "(async()=>{" ++ source ++ "\n})()"

@val @scope("process") external cwd: unit => string = "cwd"

// `Buffer.byteLength` at its default encoding, UTF-8: a string's length in
// bytes, which is what a syscall counts -- `String.length` is code units.
@val @scope("Buffer") external byteLength: string => int = "byteLength"

type buffer
@val @scope("Buffer") external fromString: (string, string) => buffer = "from"
@send external bufferToString: (buffer, string) => string = "toString"

/// A string's UTF-8 bytes, re-read as `latin1`.
///
/// `/proc/<pid>/cmdline` is decoded as `latin1` because that is a byte-for-byte
/// mapping: NUL separators survive and a command line that is not valid UTF-8
/// does not fail. The cost is that a fragment written as ordinary ReScript has
/// to be moved into the same alphabet before it can be searched for -- left as
/// UTF-16 it matched only pure-ASCII paths (`文档` decodes to three code units
/// there, never the one `String.includes` looked for). Measured: a state
/// directory under `/tmp/文档` was found in no process at all, which read as a
/// dead session in `sessionAlive` and as nothing to kill in teardown.
let latin1Bytes = text => fromString(text, "utf8")->bufferToString("latin1")
