## Stackful coroutines on POSIX ucontext. Stacks are reserved lazily with mmap.
## Requires --mm:orc (reference counted, so suspended stacks need no GC scanning).
import std/posix
import value

type
  Ucontext {.importc: "ucontext_t", header: "<ucontext.h>".} = object
    uc_link: ptr Ucontext
    uc_stack: Stack
  Coro* = ref object
    ctx, back: Ucontext
    stack: pointer
    size: int
    body*: proc() {.closure.}
    started, done: bool
    depth, line: int        ## interpreter state that belongs to this stack
    file: string

proc getcontext(u: ptr Ucontext): cint {.importc, header: "<ucontext.h>".}
proc makecontext(u: ptr Ucontext, f: proc() {.cdecl.}, argc: cint) {.importc, header: "<ucontext.h>", varargs.}
proc swapcontext(save, to: ptr Ucontext): cint {.importc, header: "<ucontext.h>".}
var MAP_NORESERVE {.importc, header: "<sys/mman.h>".}: cint

const
  taskStack = 256 * 1024 * 1024
  guardSize = 64 * 1024

var
  current*: Coro            ## nil while on the main program
  starting: Coro
  pool: seq[pointer]

proc allocStack(size: int): pointer =
  result = mmap(nil, size, PROT_READ or PROT_WRITE, MAP_PRIVATE or MAP_ANONYMOUS or MAP_NORESERVE, -1, 0)
  if result == MAP_FAILED: rangeErr("too many pending async calls (cannot allocate a stack)")
  if mprotect(result, guardSize, PROT_NONE) != 0:
    discard munmap(result, size)
    rangeErr("too many pending async calls (cannot protect a stack)")

proc entry() {.cdecl.} =
  let co = starting
  co.body()                 # must not let exceptions escape
  co.done = true

proc prepare(co: Coro) =
  discard getcontext(addr co.ctx)
  co.ctx.uc_stack.ss_sp = cast[pointer](cast[uint](co.stack) + uint(guardSize))
  co.ctx.uc_stack.ss_size = co.size - guardSize
  co.ctx.uc_link = addr co.back
  makecontext(addr co.ctx, entry, 0)

proc resume*(co: Coro) =
  let prev = current
  let (d, l, f) = (depth, curLine, curFile)
  if not co.started:
    co.size = taskStack
    co.stack = if pool.len > 0: pool.pop else: allocStack(taskStack)
    co.depth = d; co.line = l; co.file = f
    prepare(co)
    co.started = true
    starting = co
  current = co
  depth = co.depth; curLine = co.line; curFile = co.file
  discard swapcontext(addr co.back, addr co.ctx)
  co.depth = depth; co.line = curLine; co.file = curFile
  depth = d; curLine = l; curFile = f
  current = prev
  if co.done:
    if pool.len < 32: pool.add co.stack
    else: discard munmap(co.stack, co.size)
    co.body = nil

proc suspend*() =
  ## return to whoever resumed the current coroutine
  let co = current
  discard swapcontext(addr co.ctx, addr co.back)

proc onBigStack*(body: proc() {.closure.}) =
  ## run the whole program on a large stack, so freeing deeply nested data cannot overflow
  const size = 512 * 1024 * 1024
  let co = Coro(body: body, size: size, stack: allocStack(size))
  prepare(co)
  starting = co
  discard swapcontext(addr co.back, addr co.ctx)
  discard munmap(co.stack, size)
