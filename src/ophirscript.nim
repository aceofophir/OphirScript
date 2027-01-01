## OphirScript command line.
import std/[os, strutils, tables]
import ophir/[lexer, value, interp, stdlib, async, coro, cluster]

const
  version = "0.4.0"
  eventsLib = staticRead("../lib/events.oph")
  assertLib = staticRead("../lib/assert.oph")
  usage = """OphirScript """ & version & """

usage:
  ophir <file.oph> [args...]     run a script
  ophir run <file.oph> [args...]
  ophir check <file.oph>         syntax and name checks only
  ophir -e "<code>"              evaluate a snippet
  ophir repl                     interactive prompt
"""

proc setup(args: seq[string]): Interp =
  scriptArgs = args
  var extra = timerGlobals()
  extra.add(("process", processObject()))
  result = newInterp(extra)
  result.natives = nativeModules()
  result.libs = {"events": eventsLib, "assert": assertLib}.toTable

proc report(v: Value) =
  var where = ""
  var text = display(v)
  if v.kind == vkObject and v.cls != nil and v.cls.isA(ErrorClass):
    let st = v.props.getOrDefault("stack", Null)
    if st.kind == vkStr: where = "\n    at " & st.str
  stderr.writeLine "Uncaught " & text & where

proc guarded(body: proc()): int =
  try:
    body()
    return 0
  except SyntaxErr as e: stderr.writeLine e.msg
  except OphirError as e: report(e.value)
  except ExitSignal as e: return e.code
  except CatchableError as e: stderr.writeLine "Error: " & e.msg
  return 1

proc repl() =
  let r = newInterp(timerGlobals() & @[("process", processObject())])
  r.natives = nativeModules()
  r.libs = {"events": eventsLib, "assert": assertLib}.toTable
  let session = newRepl(r)
  echo "OphirScript ", version, " (Ctrl+D to exit)"
  var buffer = ""
  while true:
    stdout.write(if buffer.len == 0: "> " else: "... ")
    flushFile stdout
    var line: string
    if not stdin.readLine(line): break
    buffer.add line & "\n"
    var opened = 0
    try:
      for t in lexer.tokenize(buffer):
        if t.kind == tkPunct and t.text in ["{", "(", "["]: inc opened
        elif t.kind == tkPunct and t.text in ["}", ")", "]"]: dec opened
    except SyntaxErr: discard
    if opened > 0 or buffer.count('`') mod 2 == 1: continue
    let src = buffer
    buffer = ""
    var exitCode = -1
    try:
      let v = session.eval(src)
      if v != nil:
        var seen: seq[Value]
        echo inspect(v, seen, 1)
      runLoop()
    except SyntaxErr as e: echo e.msg
    except OphirError as e: report(e.value)
    except ExitSignal as e: exitCode = e.code
    except CatchableError as e: echo "Error: ", e.msg
    if exitCode >= 0: quit exitCode

proc main(): int =
  var args = commandLineParams()
  if args.len == 0 or args[0] == "repl":
    repl()
    return 0
  case args[0]
  of "-h", "--help": echo usage
  of "-v", "--version": echo version
  of "-e":
    if args.len < 2: (stderr.writeLine usage; return 2)
    let it = setup(args)
    return guarded(proc() =
      it.runSource(args[1], "<eval>")
      runLoop())
  of "check":
    if args.len < 2: (stderr.writeLine usage; return 2)
    let it = setup(args)
    let file = args[1]
    return guarded(proc() =
      it.check(readFile(file), file)
      echo "OK: ", file)
  else:
    if args[0] == "run": args.delete(0)
    if args.len == 0: (stderr.writeLine usage; return 2)
    let it = setup(args)
    let file = args[0]
    return guarded(proc() =
      it.runFile(file)
      runLoop())

initCluster()
var status = 0
onBigStack(proc() =
  status = main())
stopWorkers()     # do not leave workers behind after process.exit() or an uncaught error
quit status
