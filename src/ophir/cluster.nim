## `import cluster from "cluster"`: one primary process and several workers.
##
## A worker is a new `ophir` process running the same command, started with posix_spawn (never a
## bare fork, which would copy coroutine stacks and open connections). Workers listen on the same
## port with SO_REUSEPORT and the kernel shares new connections between them.
import std/[posix, os, monotimes, times, strutils, cpuinfo, tables]
import value, builtins, async

const
  idVar = "OPHIR_WORKER_ID"
  parentVar = "OPHIR_PRIMARY_PID"
  maxWorkers = 256
  graceMs = 5_000        ## how long workers get to stop before they are killed

type Worker = object
  id: int
  pid: Pid
  handle: Value

var
  workerId*: int         ## 0 in the primary
  workers: seq[Worker]
  nextId = 0
  exitListeners: seq[Value]
  source: Source
  stopSignal: cint       ## set by the signal handler
  trapped = false

when defined(linux):
  proc prctl(option: cint, arg: culong): cint {.importc, header: "<sys/prctl.h>", varargs.}
  var PR_SET_PDEATHSIG {.importc, header: "<sys/prctl.h>".}: cint

proc handle(sig: cint, handler: proc (x: cint) {.noconv.}) =
  ## install a handler, but leave a signal that was being ignored (nohup, say) ignored
  if signal(sig, handler) == SIG_IGN: signal(sig, SIG_IGN)

proc initCluster*() =
  ## called once at startup: find out whether this process is a worker
  if not existsEnv(idVar): return
  try:
    workerId = parseInt(getEnv(idVar))
    let primary = parseInt(getEnv(parentVar))
    when defined(linux):
      # stop with the primary, even if it is killed outright
      discard prctl(PR_SET_PDEATHSIG, culong(SIGTERM))
      if int(getppid()) != primary: quit 0      # it has already gone
    # Ctrl+C reaches the whole process group: end quietly, not with a message per worker
    handle(SIGINT, SIG_DFL)
  except ValueError: workerId = 0
  # programs this worker starts are not workers
  delEnv(idVar)
  delEnv(parentVar)

proc onStop(sig: cint) {.noconv.} =
  signal(sig, SIG_DFL)      # a second Ctrl+C ends the primary at once
  if workers.len == 0: discard posix.`raise`(sig)   # nothing to wind down
  else: stopSignal = sig

proc signalName(sig: cint): string =
  if sig == SIGTERM: "SIGTERM"
  elif sig == SIGKILL: "SIGKILL"
  elif sig == SIGINT: "SIGINT"
  elif sig == SIGHUP: "SIGHUP"
  elif sig == SIGQUIT: "SIGQUIT"
  elif sig == SIGSEGV: "SIGSEGV"
  elif sig == SIGABRT: "SIGABRT"
  else: "signal " & $sig

proc signalNumber(name: string): cint =
  case name
  of "SIGTERM": SIGTERM
  of "SIGKILL": SIGKILL
  of "SIGINT": SIGINT
  of "SIGHUP": SIGHUP
  of "SIGQUIT": SIGQUIT
  else:
    rangeErr("unknown signal '" & name & "'")

proc stopWorkers*() =
  ## ask every worker to stop, and make sure they have; safe to call more than once
  if workerId != 0 or workers.len == 0: return
  for w in workers: discard kill(w.pid, SIGTERM)
  let deadline = getMonoTime() + initDuration(milliseconds = graceMs)
  while workers.len > 0:
    var status: cint
    for i in countdown(workers.high, 0):
      if waitpid(workers[i].pid, status, WNOHANG) != 0: workers.delete(i)
    if workers.len > 0:
      if getMonoTime() > deadline:
        for w in workers: discard kill(w.pid, SIGKILL)
      sleep(10)

proc reap() =
  var i = 0
  while i < workers.len:
    var status: cint
    let w = workers[i]
    let r = waitpid(w.pid, status, WNOHANG)
    if r == 0:
      inc i
      continue
    workers.delete(i)
    var code = Null
    var sig = Null
    if r == w.pid:
      if WIFSIGNALED(status): sig = newStr(signalName(WTERMSIG(status)))
      else: code = newNum(WEXITSTATUS(status))
    for f in exitListeners: discard callFn(f, w.handle, code, sig)

proc watch() =
  if source != nil and source in sources: return
  source = Source(
    active: proc(): bool = workers.len > 0,
    step: proc(waitMs: int) =
      if stopSignal == 0:
        reap()
        if waitMs > 0 and stopSignal == 0: discard posix.poll(nil, Tnfds(0), cint(waitMs))
      if stopSignal != 0:
        stopWorkers()
        flushFile(stdout)
        # end the way the signal would have ended us, so the parent can tell
        signal(stopSignal, SIG_DFL)
        discard posix.`raise`(stopSignal))
  sources.add source

proc spawnWorker(extra: Value): Value =
  if workerId != 0: fail("Error", "only the primary process can fork workers")
  if workers.len >= maxWorkers: rangeErr("too many workers")
  let args = commandLineParams()
  if args.len == 0 or args[0] == "repl": fail("Error", "cluster.fork() needs a script; it cannot be used in the repl")
  let id = nextId + 1

  var env: seq[string]
  var replaced = @[idVar, parentVar]
  if extra != Null:
    if extra.kind != vkObject: typeErr("fork() takes an object of environment variables")
    for k, v in extra.props:
      if k.len == 0 or k.contains({'=', '\0'}) or k in replaced: typeErr("invalid environment variable name '" & k & "'")
      env.add k & "=" & display(v)
      replaced.add k
  for k, v in envPairs():
    if k notin replaced: env.add k & "=" & v
  env.add idVar & "=" & $id
  env.add parentVar & "=" & $getpid()

  let exe = getAppFilename()
  let argv = allocCStringArray(@[exe] & args)
  let envp = allocCStringArray(env)
  var actions: Tposix_spawn_file_actions
  var attr: Tposix_spawnattr
  discard posix_spawn_file_actions_init(actions)
  discard posix_spawnattr_init(attr)
  var pid: Pid
  let rc = posix_spawn(pid, exe.cstring, actions, attr, argv, envp)
  discard posix_spawn_file_actions_destroy(actions)
  discard posix_spawnattr_destroy(attr)
  deallocCStringArray(argv)
  deallocCStringArray(envp)
  if rc != 0: fail("IOError", "cannot start a worker: " & $strerror(rc))

  nextId = id
  if not trapped:
    trapped = true
    for s in [SIGINT, SIGTERM, SIGHUP]: handle(s, onStop)

  let handle = newObj({"id": newNum(id), "pid": newNum(int(pid))})
  handle.fn "kill", proc(a: seq[Value]): Value =
    let sig = signalNumber(if a.len > 0: wantStr(a[0], "signal") else: "SIGTERM")
    # never signal a pid that has been reaped: it may belong to someone else by now
    for w in workers:
      if w.id == id: return newBool(kill(w.pid, sig) == 0)
    newBool(false)
  handle.frozen = true
  workers.add Worker(id: id, pid: pid, handle: handle)
  watch()
  handle

proc clusterModule*(): Value =
  let m = namespace()
  m.props["isPrimary"] = newBool(workerId == 0)
  m.props["isWorker"] = newBool(workerId != 0)
  m.props["worker"] = if workerId == 0: Null
                      else: newObj({"id": newNum(workerId), "pid": newNum(int(getpid()))})
  m.fn "availableParallelism", proc(a: seq[Value]): Value = newNum(max(cpuinfo.countProcessors(), 1))
  m.fn "fork", proc(a: seq[Value]): Value = spawnWorker(a.arg(0))
  m.fn "workers", proc(a: seq[Value]): Value =
    var handles: seq[Value]
    for w in workers: handles.add w.handle
    newArr(handles)
  m.fn "on", proc(a: seq[Value]): Value =
    let event = wantStr(a.arg(0), "event name")
    if event != "exit": rangeErr("cluster only emits 'exit'")
    exitListeners.add wantFn(a.arg(1), "listener")
    Null
  m.frozen = true
  m
