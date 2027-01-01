# OphirScript Technical User Guide (v0.2.0)

OphirScript is a small scripting language that reads like JavaScript and drops its traps. The interpreter is written in Nim 2. Source files use the `.oph` extension.

## Contents

1. [Install and run](#1-install-and-run)
2. [Syntax](#2-syntax)
3. [Types and operators](#3-types-and-operators)
4. [Variables and functions](#4-variables-and-functions)
5. [Control flow](#5-control-flow)
6. [Classes](#6-classes)
7. [Errors](#7-errors)
8. [Modules](#8-modules) and [async/await](#asyncawait)
9. [Built-ins](#9-built-ins)
10. [Standard library](#10-standard-library)
11. [Coming from JavaScript](#11-coming-from-javascript)
12. [Limitations](#12-limitations)
13. [Internals and extending](#13-internals-and-extending)

## 1. Install and run

You need Linux, Nim 2.x and a C compiler. The regex, crypto and HTTP client features load PCRE2, OpenSSL 3 (`libcrypto`) and libcurl (7.85 or newer) at run time, only when used.

```sh
# Debian / Ubuntu runtime libraries
sudo apt install libpcre2-8-0 libssl3 libcurl4

./build.sh      # produces bin/ophir
./test.sh       # builds, then runs the tests
```

| Command | Effect |
|---|---|
| `ophir app.oph a b` | Run a script (`ophir run app.oph` also works) |
| `ophir check app.oph` | Syntax and name checks for one file, without running it |
| `ophir -e 'console.log(1)'` | Run a snippet |
| `ophir repl` | Interactive prompt |

Exit status is 0 on success, 1 on a syntax or uncaught error, 2 on bad usage, or the value given to `process.exit`.

## 2. Syntax

```javascript
#!/usr/bin/env ophir
// line comment
/* block comment */
const name = "Ophir"
console.log(`hello ${name}`)
```

Semicolons are optional. A new line ends a statement, with these rules:

- A line starting with `(`, `[`, `++` or `--` always begins a **new** statement.
- A line starting with `.`, `?.` or a binary operator (`+`, `&&`, `??` and so on) continues the previous one.
- `return` followed by a value on the next line is a syntax error. Write `return;` if you mean no value.

Number literals: `42`, `1_000_000`, `3.14`, `1e9`, `0xff`, `0o17`, `0b101`. A leading zero such as `010` is an error. Strings use `'`, `"` or backticks.

## 3. Types and operators

`typeof` returns one of `"null"`, `"boolean"`, `"number"`, `"string"`, `"array"`, `"object"`, `"function"` or `"class"`. There is no `undefined`.

### No implicit coercion

| Expression | Result |
|---|---|
| `"5" + 3`, `[] + {}`, `true + true` | `TypeError` |
| `"5" - 3` | `TypeError` |
| `0 == "0"`, `null == 0` | `false` |
| `if (1) {}`, `!""`, `a \|\| "x"` on non-booleans | `TypeError` |
| `value ?? "x"` | `"x"` only when `value` is `null` |

- `==` and `!=` are strict. `===` and `!==` are accepted as aliases.
- Arrays, objects, functions, Maps and Sets compare by identity. Use `util.isDeepEqual` to compare contents.
- `+` adds two numbers or joins two strings. Use templates for anything else.
- `<`, `>`, `<=`, `>=` need two numbers or two strings.
- Template literals and `String(x)` are the explicit ways to turn a value into text.

### Numbers

Numbers are 64-bit floats.

- There is no `NaN` or `Infinity`. An operation that would produce one throws `RangeError`, including division by zero.
- An integer calculation that leaves the safe range (±9007199254740991) throws `RangeError`.
- `0.1 + 0.2` is still `0.30000000000000004`, because this is binary floating point. Compare with `Math.approx(a, b)`.
- `toFixed` rounds half away from zero on the printed decimal, so `(1.005).toFixed(2)` is `"1.01"`.
- Bitwise operators (`& | ^ ~ << >>`) need safe integers and do not truncate to 32 bits.

### Objects, arrays and strings

- Object keys must be strings. Use `Map` for other key types.
- A missing key on a **plain object** reads as `null`. A misspelled property on a **class instance** throws `TypeError`.
- Array and string indexes outside `0 .. length-1` throw `RangeError`. `.at(-1)` counts from the end and returns `null` when out of range. Assigning to `a[a.length]` appends.
- String length and indexing count Unicode code points.
- `?.` stops the whole chain when the value on its left is `null`.
- `"key" in obj` tests for a key.

## 4. Variables and functions

Only `let` and `const` exist, with block scope. These are reported **before the program runs**:

- using an undeclared name (there are no implicit globals)
- reassigning a `const`, an import or a built-in
- declaring a name twice in one scope
- using a variable above its declaration

`function` declarations are hoisted within their block. If a hoisted function reads a variable that is not yet initialised, you get a `ReferenceError`.

```javascript
function add(a, b = 1) { return a + b }
const square = (x) => x * x
const total = (first, ...others) => others.reduce((s, n) => s + n, first)

const [a, b, ...rest] = [1, 2, 3, 4]
const { x, y = 9, ...others } = { x: 1, z: 3 }
let p = 1
let q = 2
;[p, q] = [q, p]
```

- Calling with too few arguments is a `TypeError`. Extra arguments are ignored, so callbacks can declare only what they need.
- `this` exists only in class methods, object method shorthand, and arrows inside them. A method stays bound when you pass it around:

```javascript
const user = { name: "Ada", hello() { return this.name } }
const hello = user.hello
hello()   // "Ada"
```

In an object literal, `this` is that literal, even if the method is later copied into another object with spread.

## 5. Control flow

`if`/`else`, `while`, `do`/`while`, `for (;;)`, `for...of`, `break`, `continue` and `? :` work as in JavaScript. Conditions must be booleans. `for` loops give each iteration its own binding.

`for...of` accepts arrays, strings, Maps and Sets. For objects:

```javascript
for (const [key, value] of Object.entries(config)) { console.log(key, value) }
```

`switch` compares with `==` and **never falls through**. Empty labels stack:

```javascript
switch (code) {
  case 1:
  case 2: return "low"
  case 3, 4: return "mid"
  default: return "other"
}
```

## 6. Classes

```javascript
class Animal {
  legs = 4
  static count = 0
  constructor(name) { this.name = name; Animal.count++ }
  speak() { return `${this.name} makes a sound` }
  static make(name) { return new this(name) }
}

class Dog extends Animal {
  constructor(name) { super(name) }
  speak() { return `${super.speak()}: woof` }
}

new Dog("Rex").speak()
```

A subclass constructor must call `super(...)`. There are no prototypes to modify, and no getters, setters or `#private` fields.

## 7. Errors

Built-in classes: `Error`, `TypeError`, `RangeError`, `ReferenceError`, `SyntaxError`, `IOError`, `AssertionError`. Each has `name`, `message` and `stack` (the file and line where it was created).

```javascript
class NotFound extends Error {
  constructor(msg) { super(msg); this.name = "NotFound" }
}

try {
  throw new NotFound("no such user")
} catch (e) {
  if (!(e instanceof NotFound)) { throw e }
  console.error(e.message)
} finally {
  console.log("done")
}
```

`return`, `break` and `continue` cannot leave a `finally` block. Recursion deeper than 3000 calls throws `RangeError`.

## 8. Modules

```javascript
// math.oph
export const TAU = 2 * Math.PI
export function double(n) { return n * 2 }

// main.oph
import { double, TAU as tau } from "./math"
import * as math from "./math"
import path from "path"          // same as: import * as path from "path"
import os from "node:os"
```

- Local paths start with `./`, `../` or `/`. The `.oph` extension is optional.
- There is no `export default`. A bare `import name from` binds the whole module.
- Imports must be at the top level. A module runs once. Circular imports are an error.
- Exports are copied when the module finishes loading, so later reassignment of an exported `let` is not visible to importers.

## async/await

```javascript
async function load(id) {
  await sleep(10)
  return { id }
}
const one = await load(1)                          // top-level await
const both = await Promise.all([load(1), load(2)])  // runs concurrently
```

`async` works on functions, arrows (`async (x) => ...`), object methods, class methods and static methods. It does not work on constructors. `await` is allowed only inside async functions and at the top level of a file, not in parameter defaults or class fields.

An async function runs until its first `await`, then returns a promise. `await` on a non-promise returns the value after one turn of the microtask queue. A rejected promise throws at the `await`, so ordinary `try`/`catch`/`finally` handles it.

**Promise:** `new Promise((resolve, reject) => ...)`, `then`, `catch`, `finally`, `Promise.resolve`, `reject`, `all`, `allSettled`, `race`, `any`.

**Event loop order:** promise callbacks run first, then due timers, then network and process events. The program exits when nothing is left to wait for.

**Failures**

- A rejected promise that nothing handles ends the program with exit status 1.
- A top-level `await` that can never finish is an error.
- A forgotten `await` gives you a promise object. Using it in arithmetic or as a condition is a `TypeError`.
- About 30,000 calls can be suspended at once (set by Linux `vm.max_map_count`). Past that you get a `RangeError`. Pending `sleep` and HTTP promises don't count, only suspended async functions.

**What actually overlaps:** timers, `sleep`, the HTTP client, async server handlers and `child_process.execFileAsync`. `fs`, `exec`, `execFile` and `process.readLine` still block everything.

## 9. Built-ins

**console:** `log`, `info`, `debug` (stdout), `warn`, `error` (stderr).

**Math:** `PI`, `E`, `abs`, `floor`, `ceil`, `round` (half away from zero), `trunc`, `sqrt`, `pow`, `exp`, `log`, `log10`, `sin`, `cos`, `tan`, `min`, `max`, `random`, `approx(a, b, tolerance?)`. `Math.random` is not suitable for secrets; use `crypto`.

**Number:** `parse(s)` returns `null` unless the whole string is a number. `parseRadix(s, radix)`, `isInteger(x)`, `MAX_SAFE_INTEGER`. Methods: `toFixed(digits)`, `toString()`.

**JSON:** `parse(text)`, `stringify(value, indent?)`. Functions, Maps, Sets and cycles throw instead of being silently dropped.

**Object:** `keys`, `values`, `entries`, `fromEntries`, `has(o, key)`, `assign`, `without(o, ...keys)`, `freeze`. Writing to a frozen value throws.

**Array:** `isArray`, `of`, `from`, `range(end)` or `range(start, end, step?)`.

**Array methods**

| Changes the array | Returns something new |
|---|---|
| `push`, `pop`, `shift`, `unshift`, `splice`, `fill` | `sort`, `reverse`, `slice`, `concat`, `map`, `filter`, `flat`, `flatMap` |

Also `join`, `indexOf`, `lastIndexOf`, `includes`, `find`, `findIndex`, `some`, `every`, `forEach`, `reduce`, `at`. `sort()` orders numbers numerically and strings lexically; mixed types need a comparator. Predicates must return booleans. Callbacks receive `(item, index)`.

**String methods:** `split`, `trim`, `trimStart`, `trimEnd`, `toUpperCase`, `toLowerCase`, `includes`, `indexOf`, `lastIndexOf`, `startsWith`, `endsWith`, `slice`, `replace`, `replaceAll`, `repeat`, `padStart`, `padEnd`, `charAt`, `at`, `codePointAt`, `concat`, `localeCompare` (code point order, not locale aware).

**Map:** `new Map(pairs?)`, `get`, `set`, `has`, `remove`, `clear`, `keys`, `values`, `entries`, `forEach`, `size`. `keys`, `values` and `entries` return arrays.

**Set:** `new Set(array?)`, `add`, `has`, `remove`, `clear`, `values`, `forEach`, `size`.

**Date:** `now()` (milliseconds), `iso(ms?)`, `parse(isoString)` returns milliseconds or `null`. There is no date object.

**Timers:** `setTimeout(fn, ms?)`, `setInterval(fn, ms)`, `clearTimeout`, `clearInterval`, `sleep(ms, value?)` returns a promise, so write `await sleep(100)`. Timer callbacks run when the main script is waiting at an `await` or has finished. A long loop delays them.

**process:** `argv` (script path, then arguments), `env`, `cwd()`, `exit(code?)`, `write(text)`, `readLine(prompt?)` (returns `null` at end of input), `uptime()` (CPU seconds).

## 10. Standard library

Calls are synchronous unless marked as returning a promise. Failures throw or reject.

### fs

| Function | Notes |
|---|---|
| `readFile(path)`, `writeFile(path, data)`, `appendFile(path, data)` | Strings (bytes are not converted) |
| `exists(path)`, `stat(path)` | `stat` gives `size`, `isFile`, `isDirectory`, `mtime` |
| `mkdir(path)` | Creates parents |
| `readdir(path)` | Sorted names |
| `unlink(path)`, `copyFile(from, to)`, `rename(from, to)` | |
| `rmdir(path, { recursive: true }?)` | Non-empty directories need `recursive` |

### path

`join`, `resolve`, `normalize`, `dirname`, `basename(path, ext?)`, `extname`, `relative(from, to)`, `isAbsolute`, `sep`.

### os

`platform()`, `arch()`, `cpuCount()`, `homedir()`, `tmpdir()`, `hostname()`, `EOL`. Values follow Nim's names, such as `"linux"` and `"amd64"`.

### util

`inspect(v)`, `isDeepEqual(a, b)`, `deepClone(v)`.

### events

```javascript
import { EventEmitter } from "events"
const bus = new EventEmitter()
bus.on("greet", (who) => console.log(`hi ${who}`))
bus.emit("greet", "Ada")
```

Methods: `on`, `once`, `off`, `emit`, `listenerCount`. An `"error"` event with no listener is thrown.

### assert

`ok(v)`, `equal(a, b)`, `notEqual(a, b)`, `deepEqual(a, b)`, `throws(fn, ErrorClass?)` (returns the error). Each takes an optional message last.

### crypto (OpenSSL)

`hash(alg, data)` and `hmac(alg, key, data)` return hex. Also `randomHex(bytes)`, `randomUUID()`, `timingSafeEqual(a, b)`, `base64Encode`, `base64Decode`. These are not password hashing functions.

### regex (PCRE2)

There are no regex literals. Patterns are strings, so double the backslashes. Flags: `i`, `m`, `s`.

```javascript
import regex from "regex"
regex.test("^h.llo$", "héllo")                 // true
regex.match("(\\d+)-(\\d+)", "12-34").groups   // ['12', '34']
regex.matchAll("a", "banana").length           // 3
regex.replace("(\\w+)@(\\w+)", "me@host", "$2 at $1")   // "host at me"
```

### url and querystring

`url.parse(s)` returns `protocol`, `hostname`, `port`, `pathname`, `search`, `query`, `hash`. Also `url.encode` and `url.decode`. `querystring.parse` and `querystring.stringify` handle form encoding.

### child_process

`execFile(command, args)` and `exec(commandLine)` return `{ status, output }`, where `output` combines stdout and stderr. `execFileAsync(command, args)` returns a promise of the same object without blocking.

**Security:** `exec` goes through the shell. Never build its argument from untrusted input; use `execFile`.

### cluster

Runs one script in several processes, so a server can use every CPU core. The first process is the **primary**; it forks **workers**, which run the same script from the top.

```javascript
import cluster from "cluster"
import http from "http"

if (cluster.isPrimary) {
  let restarts = 0
  cluster.on("exit", (worker, code, signal) => {
    console.log(`worker ${worker.id} stopped: ${signal ?? code}`)
    if (restarts < 10) {          // without a limit, a worker that cannot start loops forever
      restarts++
      setTimeout(() => cluster.fork(), 1000)
    }
  })
  for (let i = 0; i < cluster.availableParallelism(); i++) { cluster.fork() }
} else {
  http.createServer((req) => `worker ${cluster.worker.id}`).listen(3000)
}
```

| Member | Meaning |
|---|---|
| `isPrimary`, `isWorker` | Which kind of process this is |
| `worker` | `{ id, pid }` in a worker, `null` in the primary |
| `availableParallelism()` | Number of CPU cores |
| `fork(env?)` | Start a worker, optionally with extra environment variables. Returns `{ id, pid, kill(signal?) }` |
| `workers()` | The workers that are still running |
| `on("exit", (worker, code, signal))` | A worker ended. Either `code` or `signal` is `null` |

- **Shared port.** Workers listen with `SO_REUSEPORT`, and Linux shares new connections among them. Only workers of a cluster should listen; a server in the primary on the same port fails. Give a fixed port: `listen(0)` picks a different one in each worker. Because the port is shareable, starting the same cluster twice does not fail with "address in use".
- **Nothing is shared.** Each worker has its own memory. Keep sessions, caches, counters, rate limits and locks in a database or another shared store.
- **No messaging.** There is no `worker.send` or `process.on("message")`.
- **Shutdown.** `SIGINT`, `SIGTERM` or `SIGHUP` to the primary stops the workers first. `process.exit()` and uncaught errors in the primary do the same. On Linux, workers also stop if the primary is killed outright. Requests in progress are cut off.
- **Startup work** such as migrations or seeding belongs under `if (cluster.isPrimary)`, and should finish before the first `fork()`.

With Phoenix, call `app.listen` in the worker branch; nothing else changes.

### net

TCP and Unix-socket client with TLS (OpenSSL 3). Calls that wait return promises; failures
reject with an `IOError` that has a `code`.

```javascript
import net from "net"
const sock = await net.connect({ host: "127.0.0.1", port: 6379, timeout: 5000 })  // or { path }
await sock.write("PING\r\n")
console.log(await sock.read(7, 5000))     // exactly 7 bytes; second argument is a timeout in ms
sock.close()
```

Also `tryRead(n)` (buffered bytes or `null`), `startTls({ verify, ca, cert, key, servername,
timeout })` where `verify` is `"full"` (default), `"ca"` or `"none"`, `isEncrypted()`,
`isClosed()` and `isAlive()` (for idle connections). Name lookup blocks.

### bytes

Strings hold raw bytes, but `.length` and `slice` count characters. For binary data use
`length`, `at`, `slice`, `indexOf`, `fromArray`, `toHex`, `fromHex`, `xor`,
`readInt(data, offset, width, signed, littleEndian)`, `packInt(value, width, littleEndian)`,
`readFloat(data, offset, width)` and `packDouble(n)`.

`crypto` also has `pbkdf2(password, salt, iterations, length, algorithm)` and
`publicEncrypt(pemKey, data)` (RSA-OAEP); both return raw bytes.

### http

**Client** (libcurl; `http` and `https` only, follows up to 10 redirects):

```javascript
import http from "http"
const res = await http.get("https://example.com")
console.log(res.status, res.headers["content-type"], res.body.length)

await http.request({ url: "http://127.0.0.1:3000/items", method: "POST",
               body: { name: "pen" }, headers: { "X-Token": "abc" }, timeout: 5000 })
```

`get` and `request` return promises. A non-string body is sent as JSON. HTTP error statuses do not throw; network failures reject with `IOError`. Responses are capped at 50 MB.

**Server:**

```javascript
const server = http.createServer((req) => {
  if (req.path == "/hello") {
    return { status: 200, body: { hello: req.query.name ?? "world" } }
  }
  return { status: 404, body: "not found" }
})
server.listen(3000)   // optional second argument: host (default 127.0.0.1)
```

- `req` has `method`, `url`, `path`, `query`, `headers` (lower-case names) and `body`.
- Return a string (200), `null` (204), or `{ status, headers, body }`.
- An error in the handler is logged and answered with 500.

A handler may be `async`. While it waits, other requests are served:

```javascript
const server = http.createServer(async (req) => {
  await sleep(100)
  return "done"
})
```

The server is meant for development and internal tools. It has no TLS or keep-alive and limits bodies to 10 MB. Requests are read and responses written without blocking, so a slow or silent client only holds up itself. Your handler code still runs **one at a time**: a long synchronous call delays everyone. To use more cores, run it with [cluster](#cluster). Put a reverse proxy with TLS in front before exposing it to the internet.

Limits: a connection that sends nothing for 5 s while a request is arriving is dropped, as is one whose headers take more than 10 s or whose whole request takes more than 120 s. A client that stops reading its response for 30 s is dropped. Headers are limited to 100 lines of 8 KB (64 KB together), and at most 512 connections are kept; beyond that the oldest unfinished request is dropped.

## 11. Coming from JavaScript

| JavaScript | OphirScript |
|---|---|
| `var` | `let` / `const` |
| `undefined`, `void` | `null` |
| `delete o.k` | `Object.without(o, "k")`; `map.remove(k)`; `arr.splice(i, 1)` |
| `arguments` | `...args` |
| `for...in` | `for (const k of Object.keys(o))` |
| `parseInt`, `Number("..")`, `+str` | `Number.parse`, `Number.parseRadix` |
| `isNaN` | not needed |
| `if (list.length)` | `if (list.length > 0)` |
| `name \|\| "anon"` | `name ?? "anon"` |
| `eval`, `Function`, `with`, labels, comma operator | removed |
| `new String`, `new Number` | removed |
| Prototype editing | removed; use classes |

## 12. Limitations

- No async file I/O, `for await` or async generators.
- One thread per process. Use `cluster` to run on several cores.
- No generators, getters/setters, private fields or regex literals.
- No package manager or third-party modules.
- Tree-walking style interpreter with no JIT.
- Stack traces show one location, not the whole call chain.
- Linux only. Tested on x86-64. `async` relies on POSIX `ucontext`.

## 13. Internals and extending

| File | Role |
|---|---|
| `src/ophir/lexer.nim`, `parser.nim` | Source to syntax tree |
| `src/ophir/interp.nim` | Static name resolution and compilation to Nim closures; modules |
| `src/ophir/coro.nim` | One stack per async call (`ucontext` and `mmap`) |
| `src/ophir/async.nim` | Promises, microtasks, timers, event loop |
| `src/ophir/value.nim` | Value types, errors, printing |
| `src/ophir/builtins.nim` | Global objects and primitive methods |
| `src/ophir/stdlib.nim` | Native modules and event loop |
| `src/ophir/ffi.nim` | C library bindings |
| `lib/*.oph` | Modules written in OphirScript, embedded at build time |

The build **must** use `--mm:orc`: suspended stacks are safe under reference counting but not under `--mm:refc`. The program and each async call run on large, lazily committed stacks, so deeply nested data can be freed without overflowing.

One rule matters when changing the interpreter: never run script code inside a Nim `except` or `finally` block, because an `await` there would mix up exception state between stacks.

To return a promise from a native function, create one with `newPromise()`, then call `resolve` or `reject` later from a `Source` added to `sources` (see `spawn` in `stdlib.nim`).

### Add a native module

In `stdlib.nim`:

```nim
proc mathxModule(): Value =
  let m = namespace()
  m.fn "cube", proc(a: seq[Value]): Value =
    let x = wantNum(a.arg(0))
    checkNum(x * x * x)
  m
```

Register it with `reg("mathx", mathxModule)` in `nativeModules`, then rebuild.

### Call a C or C++ library

Declare the functions in `ffi.nim` (see the PCRE2 binding) and wrap them in a module as above. Check argument types with `wantStr`, `wantNum` and `wantInt`, and report failures with `fail("IOError", msg)`. C++ libraries need an `extern "C"` shim or Nim's `importcpp` with `nim cpp`.
