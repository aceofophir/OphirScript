## Promises, the microtask queue, timers and the event loop.
import std/[deques, monotimes, times, os, tables]
import value, coro

type
  Source* = ref object
    ## something that can wake the loop (server, HTTP transfers, child process)
    active*: proc(): bool {.closure.}
    step*: proc(waitMs: int) {.closure.}
  Timer = object
    id: int
    due: MonoTime
    every: int
    fn: Value

var
  micro: Deque[proc() {.closure.}]
  rejected: seq[Promise]
  timers: seq[Timer]
  sources*: seq[Source]
  nextId = 0
  exitRequested = false
  exitCode = 0

let PromiseClass* = ClassInfo(name: "Promise")

proc newPromise*(): Value = Value(kind: vkPromise, prom: Promise())

proc settle*(p: Promise, state: PState, v: Value) =
  if p.state != pPending: return
  p.state = state
  p.result = v
  if state == pRejected and not p.handled: rejected.add p
  for r in p.reactions: micro.addLast r
  p.reactions.setLen(0)

proc whenSettled*(p: Promise, cb: proc() {.closure.}) =
  p.handled = true
  if p.state == pPending: p.reactions.add cb
  else: micro.addLast cb

proc resolve*(p: Promise, v: Value) =
  if p.state != pPending or p.locked: return
  if v.kind != vkPromise:
    settle(p, pFulfilled, v)
    return
  let inner = v.prom
  if inner == p:
    settle(p, pRejected, makeError("TypeError", "a promise cannot resolve to itself"))
    return
  p.locked = true
  whenSettled(inner, proc() = settle(p, inner.state, inner.result))

proc reject*(p: Promise, reason: Value) =
  if not p.locked: settle(p, pRejected, reason)

proc resolved*(v: Value): Value =
  if v.kind == vkPromise: return v
  result = newPromise()
  settle(result.prom, pFulfilled, v)

proc checkExit() =
  if exitRequested:
    var e = newException(ExitSignal, "exit")
    e.code = exitCode
    raise e

proc startAsync*(body: proc(): Value {.closure.}): Value =
  ## run body on its own stack until it first suspends; returns its promise
  result = newPromise()
  let p = result.prom
  let co = Coro()
  co.body = proc() =
    var reason: Value = nil
    try: resolve(p, body())
    except OphirError as e: reason = e.value
    except ExitSignal as e:
      exitRequested = true
      exitCode = e.code
    except CatchableError as e: reason = makeError("Error", e.msg)
    if reason != nil: reject(p, reason)
  resume(co)
  checkExit()

# ---- timers -------------------------------------------------------------------
proc addTimer*(f: Value, ms: int, repeat: bool): int =
  inc nextId
  let wait = max(ms, if repeat: 1 else: 0)
  timers.add Timer(id: nextId, due: getMonoTime() + initDuration(milliseconds = wait),
                   every: (if repeat: wait else: 0), fn: wantFn(f, "timer callback"))
  nextId

proc clearTimer*(id: int) =
  for i in 0 ..< timers.len:
    if timers[i].id == id:
      timers.delete(i)
      return

# ---- the loop -------------------------------------------------------------------
proc drain() =
  while micro.len > 0:
    let job = micro.popFirst()
    job()
    checkExit()
  if rejected.len > 0:
    var unhandled: Value = nil
    for p in rejected:
      if not p.handled:
        unhandled = p.result
        break
    rejected.setLen(0)
    if unhandled != nil: raise thrown(unhandled)

proc nextDue(): int =
  result = -1
  for i in 0 ..< timers.len:
    if result < 0 or timers[i].due < timers[result].due: result = i

proc runLoop*(until: Promise = nil) =
  while true:
    drain()
    if until != nil and until.state != pPending: return
    # run the timers that are due now, but never so many that I/O is starved
    let now = getMonoTime()
    var ran = false
    for _ in 0 ..< timers.len:
      let i = nextDue()
      if i < 0 or timers[i].due > now: break
      let t = timers[i]
      if t.every > 0: timers[i].due = now + initDuration(milliseconds = t.every)
      else: timers.delete(i)
      discard callFn(t.fn)
      drain()
      ran = true
      if until != nil and until.state != pPending: return
    var live: seq[Source]
    for s in sources:
      if s.active(): live.add s
    sources = live
    if timers.len == 0 and live.len == 0:
      if micro.len == 0: return
      continue
    var wait = 100
    let i = nextDue()
    if i >= 0:
      let left = (timers[i].due - getMonoTime()).inMilliseconds
      wait = int(clamp(left, 0, 100))
    if ran or micro.len > 0: wait = 0
    if live.len == 0: sleep(wait)
    else:
      for s in live:
        s.step(if live.len == 1: wait else: min(wait, 5))
        drain()

proc awaitValue*(v: Value): Value =
  let p = resolved(v).prom
  if current == nil:
    p.handled = true          # top level: drive the loop until it settles
    runLoop(p)
    if p.state == pPending:
      fail("Error", "top-level await can never finish: nothing is left to run")
  else:
    let co = current
    whenSettled(p, proc() = resume(co))
    suspend()
  if p.state == pRejected: raise thrown(p.result)
  p.result

# ---- Promise API ------------------------------------------------------------------
proc chain*(p: Promise, onOk, onErr, onFinally: Value): Value =
  result = newPromise()
  let next = result.prom
  whenSettled(p, proc() =
    var failure: Value = nil
    try:
      if onFinally != nil:
        let r = callFn(onFinally)
        let after = resolved(r).prom
        whenSettled(after, proc() =
          if after.state == pRejected: reject(next, after.result)
          else: settle(next, p.state, p.result))
      else:
        let handler = if p.state == pFulfilled: onOk else: onErr
        if handler == nil or handler.kind == vkNull: settle(next, p.state, p.result)
        else: resolve(next, callFn(handler, p.result))
    except OphirError as e: failure = e.value
    if failure != nil: reject(next, failure))

proc resolverFns(p: Promise): (Value, Value) =
  (newFn("resolve", proc(self: Value, a: seq[Value]): Value = (resolve(p, a.arg(0)); Null)),
   newFn("reject", proc(self: Value, a: seq[Value]): Value = (reject(p, a.arg(0)); Null)))

proc constructPromise*(executor: Value): Value =
  result = newPromise()
  let p = result.prom
  let (ok, no) = resolverFns(p)
  var failure: Value = nil
  try: discard callFn(wantFn(executor, "Promise executor"), ok, no)
  except OphirError as e: failure = e.value
  if failure != nil: reject(p, failure)

type Mode = enum mAll, mSettled, mRace, mAny

proc combine(list: Value, mode: Mode): Value =
  let items = wantArr(list, "list of promises").arr
  result = newPromise()
  let target = result.prom
  let values = newArr(newSeq[Value](items.len))
  var left = new(int)
  left[] = items.len
  if items.len == 0:
    case mode
    of mAll, mSettled: settle(target, pFulfilled, values)
    of mAny: reject(target, makeError("Error", "Promise.any: no promises were given"))
    of mRace: discard
    return
  for i, item in items:
    closureScope:
      let idx = i
      let p = resolved(item).prom
      whenSettled(p, proc() =
        let ok = p.state == pFulfilled
        case mode
        of mRace: settle(target, p.state, p.result)
        of mAll:
          if not ok: reject(target, p.result)
          else:
            values.arr[idx] = p.result
            dec left[]
            if left[] == 0: settle(target, pFulfilled, values)
        of mSettled:
          values.arr[idx] = newObj({"status": newStr(if ok: "fulfilled" else: "rejected"),
                                    (if ok: "value" else: "reason"): p.result})
          dec left[]
          if left[] == 0: settle(target, pFulfilled, values)
        of mAny:
          if ok: settle(target, pFulfilled, p.result)
          else:
            values.arr[idx] = p.result
            dec left[]
            if left[] == 0:
              let e = makeError("Error", "Promise.any: every promise rejected")
              e.props["errors"] = values
              reject(target, e))

proc setupPromiseClass*() =
  template static0(name: string, body: untyped) =
    PromiseClass.statics[name] = newFn(name, proc(self: Value, a {.inject.}: seq[Value]): Value = body)
  static0("resolve", resolved(a.arg(0)))
  static0("reject"):
    let r = newPromise()
    reject(r.prom, a.arg(0))
    r
  static0("all", combine(a.arg(0), mAll))
  static0("allSettled", combine(a.arg(0), mSettled))
  static0("race", combine(a.arg(0), mRace))
  static0("any", combine(a.arg(0), mAny))
