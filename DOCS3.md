# OphirScript Internals: Design and Mechanics (v0.2.0)

This document explains how the interpreter works and why it was built this way. For how to *write* OphirScript, see `DOCS.md`.

## 1. What it is built from

| Layer | Used | For |
|---|---|---|
| Implementation language | Nim 2 (built and tested with 2.2.16) | The whole interpreter |
| Back end | Nim compiles to **C**, then GCC (13.3 here) builds the binary | Native executable |
| C++ | **None** | |

### C libraries

| Library | Loaded | Used by | Functions bound |
|---|---|---|---|
| PCRE2 (`libpcre2-8`) | On first use | `regex` | `pcre2_compile_8`, `pcre2_match_8`, match data and ovector functions |
| OpenSSL 3 (`libcrypto`) | On first use | `crypto` hashing, HMAC, random | `EVP_Digest`, `EVP_get_digestbyname`, `HMAC`, `RAND_bytes` |
| libcurl | On first use | `http.get`, `http.request` | `curl_easy_*`, `curl_multi_*`, `curl_slist_*` |

### System APIs (from the C library)

| API | Used for |
|---|---|
| `ucontext` (`getcontext`, `makecontext`, `swapcontext`) | Switching stacks for `async`/`await` |
| `mmap`, `mprotect`, `munmap` | Allocating those stacks, with guard pages |
| `fcntl`, `read` | Non-blocking child process output |
| `dlopen` (through Nim's `std/dynlib`) | Loading the three libraries above |

The HTTP **server** does not use libcurl. It is written on non-blocking POSIX sockets and `poll` (`httpserver.nim`). JSON parsing uses Nim's `std/json`, and base64 and URL handling use `std/base64` and `std/uri`.

### Why bindings are loaded at run time

`ffi.nim` declares each function as a `cdecl` procedure variable and fills it with `dlopen`/`dlsym`. Building needs no development headers for these three libraries, and a script that never uses `regex` runs without PCRE2 installed.

The cost: the C compiler cannot check the declarations. Function signatures and constants (such as libcurl option numbers and PCRE2 flags) are written by hand, so check them against the headers when you change them. `ucontext` and `mmap` are different: they are imported from real headers.

## 2. Design goals

1. **JavaScript syntax, fewer surprises.** Operations that JavaScript would coerce or silently ignore are errors.
2. **Fail early.** Name mistakes are found before the program runs.
3. **Small and readable.** About 3,900 lines of Nim, plus two modules written in OphirScript.
4. **No JIT or bytecode.** Closure compilation gives reasonable speed for little code.

## 3. The pipeline

```
source text
   |  lexer.nim     characters -> tokens (each records "new line before me")
   v
tokens
   |  parser.nim    tokens -> syntax tree
   v
syntax tree
   |  interp.nim    resolve names, check rules, build Nim closures
   v
tree of closures
   |  run
   v
event loop (async.nim)  until nothing is pending
```

### 3.1 Lexer

A hand-written scanner. Two details matter:

- Each token has an `nl` flag. The parser uses it to end statements without semicolons, so there is no separate "semicolon insertion" pass.
- A template literal becomes one token holding text parts and `${}` source parts. The parser parses each source part with a sub-parser.

### 3.2 Parser

Recursive descent for statements and precedence climbing for binary operators. All nodes share one type (`Node` with a `kind`, a string, a number and children).

The parser enforces rules that need only syntax: removed keywords (with a message saying what to use instead), no comma operator or labels, `return` with its value on the next line, and where `await`, `break` and `return` are allowed.

Arrow functions are recognised by scanning ahead for the matching `)` followed by `=>`.

### 3.3 Compiling to closures

Instead of walking the tree while running, `interp.nim` walks it **once** and turns each node into a Nim closure:

```nim
of kCond:
  let t = c.expr(cs, n.kids[0])
  let a = c.expr(cs, n.kids[1])
  let b = c.expr(cs, n.kids[2])
  result = proc(s: Scope): Value =
    if wantBool(t(s)): a(s) else: b(s)
```

Decisions about node kind and operator are made at compile time, so running code is mostly direct calls.

Statements return a signal (`sNone`, `sBreak`, `sContinue`, `sReturn`) instead of using exceptions for control flow.

### 3.4 Scopes and name resolution

There are two parallel structures:

| Compile time (`CScope`) | Run time (`Scope`) |
|---|---|
| Maps each name to a slot number, `const` flag and "declared yet" flag | A `seq` of values and a parent pointer |

A variable reference compiles to *(hops up, slot index)*, so there is no name lookup while running. This is also where undeclared names, `const` reassignment, duplicate declarations and use before declaration are rejected.

A nested function may refer to a name declared later in an outer scope. That is checked at run time: an empty slot raises `ReferenceError`.

A block gets a new `Scope` only if it declares something. Loops create a fresh one per iteration, so closures capture that iteration's value.

## 4. Runtime model

### 4.1 Values

`Value` is a reference to a variant object:

| Kind | Stored as |
|---|---|
| number | `float64` |
| string | UTF-8 `string` |
| array | `seq[Value]` |
| object / instance | `OrderedTable[string, Value]`, plus class info for instances |
| function | a Nim closure `(self, args) -> Value` |
| class | `ClassInfo`: parent, constructor, methods, statics, field initialiser |
| Map / Set | ordered table keyed by a string built from the key |
| promise | state, result, reactions |

`null`, `true` and `false` are shared single instances. Script functions and native functions have the same type, so callbacks work across both.

### 4.2 Classes and `this`

There are no prototype chains to modify. Method lookup walks `ClassInfo.parent`. Reading a method as a value returns a new function bound to the object, which is why `this` is never lost. `obj.method(...)` calls directly without creating that bound function.

### 4.3 Errors

A script `throw` raises a Nim `OphirError` carrying the thrown value. Internal checks (`typeErr`, `rangeErr`, `fail`) raise the same thing, so scripts can catch them.

Each statement records its line in `curLine`. An error object copies the file and line when it is created, which is why traces show one location.

### 4.4 Memory

The build uses `--mm:orc`: reference counting with a cycle collector. `invoke` holds an extra reference to the running function, because a script can overwrite the only reference to a function while it runs.

## 5. async/await

### 5.1 One stack per call

Each call to an `async` function gets a **coroutine** with its own C stack (`coro.nim`). `await` switches away from that stack and later switches back. The compiled closures need no changes: locals simply stay on the suspended stack.

```
call f()      -> new promise, new stack, run f
  await x     -> register "resume me" on x, switch back to the caller
caller        -> receives the promise and carries on
x settles     -> reaction goes on the microtask queue
event loop    -> switches back into f, which continues after await
f returns     -> promise resolves, stack goes back to the pool
```

A top-level `await` has no coroutine. It runs the event loop until the promise settles.

| Alternative | Why not chosen |
|---|---|
| Rewrite async functions into state machines | Needs a second compiler for every expression and statement |
| One OS thread per call | Needs locking and a shared heap |

The price of the chosen design is memory mappings, and dependence on `ucontext`, which is why the build targets Linux.

### 5.2 Stacks

| Item | Value |
|---|---|
| Main program stack | 512 MB reserved |
| Each async call | 256 MB reserved |
| Guard page | 64 KB, no access |
| Reused stacks kept | up to 32 |

"Reserved" means address space. With `MAP_NORESERVE`, physical memory is used only for pages that are touched. Each stack needs two mappings, so Linux's `vm.max_map_count` (65530 by default) limits suspended calls to about 30,000. A strict virtual memory limit (`ulimit -v`) may stop the interpreter from starting.

### 5.3 State that must be swapped

Call depth, current file and current line belong to a stack, so `resume` saves and restores them.

Nim's exception state is shared by all stacks. Therefore script code **never runs inside a Nim `except` or `finally` block**. The compiled `try` statement stores the error, leaves the block, then runs `catch` and `finally`.

### 5.4 Event loop

Each turn of `runLoop`:

1. Run all microtasks (promise reactions). Then report the first unhandled rejection, if any.
2. Run due timers, draining microtasks after each.
3. Ask each active **source** to make progress.
4. Stop when there are no timers, sources or microtasks.

A source is a pair of procedures, `active()` and `step(waitMs)`. There are three kinds:

| Source | How it waits |
|---|---|
| HTTP client | `curl_multi_poll` |
| HTTP server | `poll` on the listening socket and every open connection |
| Child process (`execFileAsync`) | non-blocking `read`, then checks whether the process ended |

With more than one source active, each waits at most 5 ms, so the loop polls. This is simple but not efficient under load. A single `epoll` loop would be the next step.

### 5.5 Cluster

`cluster.nim` starts each worker with `posix_spawn`, running the same binary with the same arguments. A bare `fork` would copy coroutine stacks, libcurl state and open connections into the child. A worker is told what it is through environment variables, which are removed before the script runs. Its sockets set `SO_REUSEPORT`. In the primary, the cluster is one more event loop source: it reaps its own children with `waitpid(WNOHANG)` and acts on stop signals. Workers use `prctl(PR_SET_PDEATHSIG)` so that none outlives the primary.

## 6. Modules

Native modules are built by procedures in `stdlib.nim` the first time they are imported. `events` and `assert` are OphirScript files in `lib/`, embedded in the binary with `staticRead`. Local files are resolved relative to the importing file.

A module runs once and its exports are **copied** into a frozen object. Circular imports are rejected.

## 7. Limits and known weaknesses

| Area | Behaviour |
|---|---|
| Call depth | 3000, then `RangeError` |
| Nesting | JSON output and `deepClone` stop at 1000 levels, deep equality at 500 |
| String indexing | `s[i]` and `.length` scan the string, so index loops over long strings are slow (quadratic). Use `for...of` |
| `Map.remove`, `Set.remove`, `shift` | Take time proportional to size |
| Regex | The pattern is recompiled on every call |
| Never-settled `await` | The suspended stack is not reclaimed until exit |
| Cores | One thread per process; `cluster` starts more processes, which share no memory and cannot message each other |
| HTTP server | Handlers run one at a time in each process. No TLS, keep-alive or chunked request bodies |
| File I/O | Blocking |

## 8. Testing

`./test.sh` builds and runs the suites in `tests/`: `language`, `stdlib`, `async`, `net`, `server` and `cluster`. During development of 0.2.0 the first three also ran under AddressSanitizer with no errors reported. ASan warns that it only partly supports stack switching, so this is not proof of memory safety. There has been no fuzzing or security review.

## 9. Source map

| File | Lines (approx.) | Contents |
|---|---|---|
| `src/ophirscript.nim` | 110 | Command line and REPL |
| `src/ophir/lexer.nim` | 165 | Tokens |
| `src/ophir/parser.nim` | 650 | Syntax tree |
| `src/ophir/interp.nim` | 1085 | Name resolution, closure compiler, modules |
| `src/ophir/value.nim` | 265 | Values, errors, printing |
| `src/ophir/builtins.nim` | 575 | Globals and methods |
| `src/ophir/async.nim` | 255 | Promises, timers, event loop |
| `src/ophir/coro.nim` | 85 | Stacks and switching |
| `src/ophir/cluster.nim` | 200 | Worker processes |
| `src/ophir/stdlib.nim` | 685 | Native modules |
| `src/ophir/ffi.nim` | 95 | C library bindings |

## 10. Build flags

```sh
nim c -d:release --mm:orc --threads:off -d:nimNoLentIterators \
      -o:bin/ophir src/ophirscript.nim
```

| Flag | Reason |
|---|---|
| `--mm:orc` | Required for coroutines: suspended stacks need no scanning by a collector |
| `--threads:off` | The interpreter is single-threaded |
| `-d:nimNoLentIterators` | Lets closures capture loop variables where the code relies on it |
