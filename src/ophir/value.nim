## Runtime values, errors and formatting.
import std/[tables, math, strutils, unicode]

type
  VKind* = enum vkNull, vkBool, vkNum, vkStr, vkArray, vkObject, vkFunc, vkClass, vkMap, vkSet, vkPromise, vkShort
  NativeProc* = proc(self: Value, args: seq[Value]): Value {.closure.}
  Entry* = tuple[k, v: Value]
  PState* = enum pPending, pFulfilled, pRejected
  Promise* = ref object
    state*: PState
    result*: Value
    reactions*: seq[proc() {.closure.}]
    handled*, locked*: bool
  ClassInfo* = ref object
    name*: string
    parent*: ClassInfo
    ctor*: NativeProc
    methods*: Table[string, Value]
    statics*: OrderedTable[string, Value]
    initFields*: proc(self: Value) {.closure.}
  Value* = ref object
    frozen*: bool
    case kind*: VKind
    of vkNull, vkShort: discard
    of vkBool: b*: bool
    of vkNum: num*: float
    of vkStr: str*: string
    of vkArray: arr*: seq[Value]
    of vkObject:
      props*: OrderedTable[string, Value]
      cls*: ClassInfo      ## nil for plain objects
    of vkFunc:
      name*: string
      call*: NativeProc
      arity*: int
    of vkClass: info*: ClassInfo
    of vkMap, vkSet: entries*: OrderedTable[string, Entry]
    of vkPromise: prom*: Promise
  OphirError* = object of CatchableError
    value*: Value
  ExitSignal* = object of CatchableError
    code*: int

let
  Null* = Value(kind: vkNull)
  True* = Value(kind: vkBool, b: true)
  False* = Value(kind: vkBool, b: false)
  Short* = Value(kind: vkShort)   ## marker for a short-circuited ?. chain

var
  curFile* = "<main>"
  curLine* = 0

const maxSafe* = 9007199254740991.0

proc newBool*(b: bool): Value {.inline.} = (if b: True else: False)
proc newNum*(n: float): Value {.inline.} = Value(kind: vkNum, num: n)
proc newNum*(n: int): Value {.inline.} = Value(kind: vkNum, num: float(n))
proc newStr*(s: sink string): Value {.inline.} = Value(kind: vkStr, str: s)
proc newArr*(a: sink seq[Value] = @[]): Value = Value(kind: vkArray, arr: a)
proc newObj*(cls: ClassInfo = nil): Value = Value(kind: vkObject, cls: cls)
proc newObj*(pairs: openArray[(string, Value)]): Value =
  result = newObj()
  for (k, v) in pairs: result.props[k] = v
proc newFn*(name: string, f: NativeProc, arity = 0): Value =
  Value(kind: vkFunc, name: name, call: f, arity: arity)

proc typeName*(v: Value): string =
  case v.kind
  of vkNull, vkShort: "null"
  of vkBool: "boolean"
  of vkNum: "number"
  of vkStr: "string"
  of vkArray: "array"
  of vkFunc: "function"
  of vkClass: "class"
  of vkObject, vkMap, vkSet, vkPromise: "object"

# ---- errors -----------------------------------------------------------------
proc makeErrorClass(name: string, parent: ClassInfo): ClassInfo =
  let c = ClassInfo(name: name, parent: parent)
  c.ctor = proc(self: Value, args: seq[Value]): Value =
    let msg = if args.len > 0 and args[0].kind == vkStr: args[0].str else: ""
    self.props["name"] = newStr(name)
    self.props["message"] = newStr(msg)
    self.props["stack"] = newStr(curFile & ":" & $curLine)
    if args.len > 1 and args[1].kind == vkObject:
      for k, v in args[1].props: self.props[k] = v
    Null
  c

let ErrorClass* = makeErrorClass("Error", nil)
var errorClasses*: OrderedTable[string, ClassInfo]
errorClasses["Error"] = ErrorClass
for n in ["TypeError", "RangeError", "ReferenceError", "SyntaxError", "IOError", "AssertionError"]:
  errorClasses[n] = makeErrorClass(n, ErrorClass)

proc thrown*(v: Value): ref OphirError =
  result = newException(OphirError, "OphirScript error")
  result.value = v

proc makeError*(cls, msg: string): Value =
  let c = errorClasses[cls]
  result = newObj(c)
  discard c.ctor(result, @[newStr(msg)])

proc fail*(cls, msg: string) {.noreturn.} = raise thrown(makeError(cls, msg))
proc typeErr*(msg: string) {.noreturn.} = fail("TypeError", msg)
proc rangeErr*(msg: string) {.noreturn.} = fail("RangeError", msg)

# ---- conversion and checks ---------------------------------------------------
proc numStr*(n: float): string =
  if n == floor(n) and abs(n) < 1e21:
    if abs(n) <= maxSafe: return $int64(n)
    return formatFloat(n, ffDecimal, 0).strip(chars = {'.'}, leading = false)
  result = $n

proc wantNum*(v: Value, what = "value"): float =
  if v.kind != vkNum: typeErr(what & " must be a number, got " & v.typeName)
  v.num
proc wantInt*(v: Value, what = "value"): int =
  let n = wantNum(v, what)
  if n != floor(n) or abs(n) > maxSafe: rangeErr(what & " must be a safe integer, got " & numStr(n))
  int(n)
proc wantStr*(v: Value, what = "value"): string =
  if v.kind != vkStr: typeErr(what & " must be a string, got " & v.typeName)
  v.str
proc wantBool*(v: Value, what = "condition"): bool =
  if v.kind != vkBool:
    typeErr(what & " must be a boolean, got " & v.typeName & " (compare explicitly, e.g. x != null or s.length > 0)")
  v.b
proc wantArr*(v: Value, what = "value"): Value =
  if v.kind != vkArray: typeErr(what & " must be an array, got " & v.typeName)
  v
proc wantFn*(v: Value, what = "value"): Value =
  if v.kind != vkFunc: typeErr(what & " must be a function, got " & v.typeName)
  v

proc arg*(args: seq[Value], i: int): Value {.inline.} =
  if i < args.len: args[i] else: Null

proc checkNum*(n: float): Value =
  if n != n: rangeErr("operation produced a non-number (NaN)")
  if n == Inf or n == -Inf: rangeErr("number overflow or division by zero")
  newNum(n)

proc equals*(a, b: Value): bool =
  if a.kind != b.kind: return false
  case a.kind
  of vkNull, vkShort: true
  of vkBool: a.b == b.b
  of vkNum: a.num == b.num
  of vkStr: a.str == b.str
  of vkClass: a.info == b.info
  else: a == b or (system.`==`(cast[pointer](a), cast[pointer](b)))

proc hashKey*(v: Value): string =
  case v.kind
  of vkNull, vkShort: "z"
  of vkBool: "b" & $v.b
  of vkNum: "n" & (if v.num == 0: "0" else: numStr(v.num))
  of vkStr: "s" & v.str
  of vkClass: "c" & $cast[int](v.info)
  else: "p" & $cast[int](v)

proc isA*(c, parent: ClassInfo): bool =
  var x = c
  while x != nil:
    if x == parent: return true
    x = x.parent

# ---- calling -----------------------------------------------------------------
var depth* = 0
const maxDepth = 3000

proc invoke*(f: Value, self: Value, args: seq[Value]): Value =
  if f.kind != vkFunc:
    if f.kind == vkClass: typeErr("class " & f.info.name & " must be called with 'new'")
    typeErr("value of type " & f.typeName & " is not a function")
  if depth >= maxDepth: rangeErr("maximum call depth exceeded")
  inc depth
  GC_ref(f)
  let line = curLine
  let file = curFile
  try:
    result = f.call(self, args)
    curLine = line
    curFile = file
  finally:
    dec depth
    GC_unref(f)

proc callFn*(f: Value, args: varargs[Value]): Value = invoke(f, Null, @args)

# ---- formatting ---------------------------------------------------------------
proc quoteStr(s: string): string =
  result = "'"
  for c in s:
    case c
    of '\n': result.add "\\n"
    of '\t': result.add "\\t"
    of '\r': result.add "\\r"
    of '\'': result.add "\\'"
    of '\\': result.add "\\\\"
    else: result.add c
  result.add "'"

proc inspect*(v: Value, seen: var seq[Value], level: int): string =
  case v.kind
  of vkNull, vkShort: "null"
  of vkBool: $v.b
  of vkNum: numStr(v.num)
  of vkStr: (if level == 0: v.str else: quoteStr(v.str))
  of vkFunc: "[Function " & (if v.name.len > 0: v.name else: "anonymous") & "]"
  of vkClass: "[class " & v.info.name & "]"
  of vkPromise:
    case v.prom.state
    of pPending: "Promise { <pending> }"
    of pFulfilled: "Promise { " & inspect(v.prom.result, seen, level + 1) & " }"
    of pRejected: "Promise { <rejected> }"
  of vkArray, vkObject, vkMap, vkSet:
    for s in seen:
      if cast[pointer](s) == cast[pointer](v): return "[Circular]"
    if v.kind == vkObject and v.cls != nil and v.cls.isA(ErrorClass) and level == 0:
      let name = v.props.getOrDefault("name", Null)
      let msg = v.props.getOrDefault("message", Null)
      return (if name.kind == vkStr: name.str else: v.cls.name) & ": " &
             (if msg.kind == vkStr: msg.str else: "")
    if level > 6: return "..."
    seen.add v
    var parts: seq[string]
    var open = "["
    var close = "]"
    case v.kind
    of vkArray:
      for x in v.arr: parts.add inspect(x, seen, level + 1)
    of vkObject:
      open = (if v.cls != nil: v.cls.name & " {" else: "{")
      close = "}"
      for k, x in v.props:
        if v.cls != nil and v.cls.isA(ErrorClass) and k == "stack": continue
        let key = if k.validIdentifier: k else: quoteStr(k)
        parts.add key & ": " & inspect(x, seen, level + 1)
    of vkMap:
      open = "Map {"
      close = "}"
      for e in v.entries.values: parts.add inspect(e.k, seen, level + 1) & " => " & inspect(e.v, seen, level + 1)
    else:
      open = "Set {"
      close = "}"
      for e in v.entries.values: parts.add inspect(e.k, seen, level + 1)
    discard seen.pop
    if parts.len == 0: return open & close
    var total = 0
    for p in parts: total += p.len + 2
    let pad = if open.endsWith("[") : "" else: " "
    if total <= 72: open & pad & parts.join(", ") & pad & close
    else:
      let ind = repeat("  ", level + 1)
      open & "\n" & ind & parts.join(",\n" & ind) & "\n" & repeat("  ", level) & close

proc display*(v: Value): string =
  var seen: seq[Value]
  inspect(v, seen, 0)
