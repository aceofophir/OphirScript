## Global objects (Math, JSON, Object, ...) and methods on primitive types.
import std/[tables, math, strutils, unicode, algorithm, sets, json, random, times]
import value, async

const
  arrayMethods = ["push", "pop", "shift", "unshift", "slice", "splice", "concat", "join", "reverse",
    "indexOf", "lastIndexOf", "includes", "find", "findIndex", "filter", "map", "forEach", "reduce",
    "some", "every", "sort", "flat", "flatMap", "at", "fill", "toString"].toHashSet
  stringMethods = ["split", "trim", "trimStart", "trimEnd", "toUpperCase", "toLowerCase", "includes",
    "indexOf", "lastIndexOf", "startsWith", "endsWith", "slice", "replace", "replaceAll", "repeat",
    "padStart", "padEnd", "charAt", "codePointAt", "at", "concat", "toString", "localeCompare"].toHashSet
  numberMethods = ["toFixed", "toString"].toHashSet
  mapMethods = ["get", "set", "has", "remove", "clear", "keys", "values", "entries", "forEach"].toHashSet
  promiseMethods = ["then", "catch", "finally"].toHashSet
  setMethods = ["add", "has", "remove", "clear", "values", "forEach"].toHashSet

proc hasMethod*(v: Value, name: string): bool =
  case v.kind
  of vkArray: name in arrayMethods
  of vkStr: name in stringMethods
  of vkNum: name in numberMethods
  of vkMap: name in mapMethods
  of vkSet: name in setMethods
  of vkPromise: name in promiseMethods
  of vkBool, vkObject, vkFunc, vkClass: name == "toString"
  else: false

proc sliceBounds(args: seq[Value], n: int): (int, int) =
  proc norm(v: Value, dflt: int): int =
    if v.kind == vkNull: return dflt
    var i = wantInt(v, "index")
    if i < 0: i += n
    clamp(i, 0, n)
  let a = norm(args.arg(0), 0)
  let b = norm(args.arg(1), n)
  (a, max(a, b))

proc compareValues*(a, b: Value): int =
  if a.kind == vkNum and b.kind == vkNum: cmp(a.num, b.num)
  elif a.kind == vkStr and b.kind == vkStr: cmp(a.str, b.str)
  else: typeErr("cannot order " & a.typeName & " and " & b.typeName & "; pass a comparator")

proc guard(v: Value) =
  if v.frozen: typeErr("cannot modify a frozen " & v.typeName)

proc flatten(dst: var seq[Value], v: Value, depth: int) =
  for x in v.arr:
    if x.kind == vkArray and depth > 0: flatten(dst, x, depth - 1)
    else: dst.add x

proc arrayMethod(self: Value, name: string, args: seq[Value]): Value =
  template fn: Value = wantFn(args.arg(0), "callback")
  template each(body: untyped) =
    var i {.inject.} = 0
    while i < self.arr.len:
      let item {.inject.} = self.arr[i]
      body
      inc i
  template test(): bool = wantBool(callFn(f, item, newNum(i)), "predicate result")
  case name
  of "push":
    guard self
    for a in args: self.arr.add a
    newNum(self.arr.len)
  of "pop":
    guard self
    if self.arr.len == 0: Null else: self.arr.pop
  of "shift":
    guard self
    if self.arr.len == 0: Null
    else:
      let x = self.arr[0]
      self.arr.delete(0)
      x
  of "unshift":
    guard self
    for i, a in args: self.arr.insert(a, i)
    newNum(self.arr.len)
  of "slice":
    let (a, b) = sliceBounds(args, self.arr.len)
    newArr(self.arr[a ..< b])
  of "splice":
    guard self
    var start = wantInt(args.arg(0), "start")
    if start < 0: start += self.arr.len
    start = clamp(start, 0, self.arr.len)
    let count = if args.len > 1: clamp(wantInt(args[1], "count"), 0, self.arr.len - start)
                else: self.arr.len - start
    let removed = self.arr[start ..< start + count]
    var rest = self.arr[0 ..< start]
    for i in 2 ..< args.len: rest.add args[i]
    rest.add self.arr[start + count .. ^1]
    self.arr = rest
    newArr(removed)
  of "concat":
    var r = self.arr
    for a in args: r.add wantArr(a, "concat argument").arr
    newArr(r)
  of "join":
    let sep = if args.len > 0: wantStr(args[0], "separator") else: ","
    var parts: seq[string]
    for x in self.arr: parts.add(if x.kind == vkNull: "" else: display(x))
    newStr(parts.join(sep))
  of "reverse":            # returns a new array
    newArr(reversed(self.arr))
  of "sort":               # returns a new array, never mutates
    var r = self.arr
    if args.len > 0:
      let f = fn
      r.sort(proc(a, b: Value): int = cmp(wantNum(callFn(f, a, b), "comparator result"), 0.0))
    else:
      r.sort(compareValues)
    newArr(r)
  of "indexOf", "includes":
    var found = -1
    each:
      if equals(item, args.arg(0)): (found = i; break)
    if name == "includes": newBool(found >= 0) else: newNum(found)
  of "lastIndexOf":
    var found = -1
    each:
      if equals(item, args.arg(0)): found = i
    newNum(found)
  of "find", "findIndex":
    let f = fn
    var r = if name == "find": Null else: newNum(-1)
    each:
      if test(): (r = (if name == "find": item else: newNum(i)); break)
    r
  of "filter":
    let f = fn
    var r: seq[Value]
    each:
      if test(): r.add item
    newArr(r)
  of "some", "every":
    let f = fn
    let want = name == "some"
    var r = not want
    each:
      if test() == want: (r = want; break)
    newBool(r)
  of "map":
    let f = fn
    var r = newSeqOfCap[Value](self.arr.len)
    each: r.add callFn(f, item, newNum(i))
    newArr(r)
  of "flatMap":
    let f = fn
    var r: seq[Value]
    each:
      let x = callFn(f, item, newNum(i))
      if x.kind == vkArray: r.add x.arr else: r.add x
    newArr(r)
  of "forEach":
    let f = fn
    each: discard callFn(f, item, newNum(i))
    Null
  of "reduce":
    let f = fn
    var start = 0
    var acc: Value
    if args.len > 1: acc = args[1]
    elif self.arr.len > 0: (acc = self.arr[0]; start = 1)
    else: typeErr("reduce of empty array with no initial value")
    for i in start ..< self.arr.len: acc = callFn(f, acc, self.arr[i], newNum(i))
    acc
  of "flat":
    var r: seq[Value]
    flatten(r, self, if args.len > 0: clamp(wantInt(args[0]), 0, 1000) else: 1)
    newArr(r)
  of "at":
    var i = wantInt(args.arg(0), "index")
    if i < 0: i += self.arr.len
    if i >= 0 and i < self.arr.len: self.arr[i] else: Null
  of "fill":
    guard self
    for x in self.arr.mitems: x = args.arg(0)
    self
  else: newStr(display(self))

proc stringMethod(self: Value, name: string, args: seq[Value]): Value =
  let s = self.str
  template a0: string = wantStr(args.arg(0), name & " argument")
  proc runeIndex(byteIdx: int): Value =
    if byteIdx < 0: newNum(-1) else: newNum(runeLen(s[0 ..< byteIdx]))
  case name
  of "split":
    let sep = a0
    var r: seq[Value]
    if sep.len == 0:
      for c in s.runes: r.add newStr($c)
    else:
      for p in s.split(sep): r.add newStr(p)
    newArr(r)
  of "trim": newStr(strutils.strip(s))
  of "trimStart": newStr(strutils.strip(s, trailing = false))
  of "trimEnd": newStr(strutils.strip(s, leading = false))
  of "toUpperCase": newStr(unicode.toUpper(s))
  of "toLowerCase": newStr(unicode.toLower(s))
  of "includes": newBool(a0 in s)
  of "indexOf": runeIndex(s.find(a0))
  of "lastIndexOf": runeIndex(s.rfind(a0))
  of "startsWith": newBool(s.startsWith(a0))
  of "endsWith": newBool(s.endsWith(a0))
  of "localeCompare": newNum(cmp(s, a0))
  of "slice":
    let r = s.toRunes
    let (a, b) = sliceBounds(args, r.len)
    newStr($r[a ..< b])
  of "replace", "replaceAll":
    let pat = a0
    let rep = wantStr(args.arg(1), "replacement")
    if pat.len == 0: typeErr("search string cannot be empty")
    if name == "replaceAll": newStr(s.replace(pat, rep))
    else:
      let i = s.find(pat)
      if i < 0: self else: newStr(s[0 ..< i] & rep & s[i + pat.len .. ^1])
  of "repeat":
    let n = wantInt(args.arg(0), "count")
    if n < 0 or (s.len > 0 and n > 100_000_000 div s.len): rangeErr("invalid repeat count")
    newStr(strutils.repeat(s, n))
  of "padStart", "padEnd":
    let target = wantInt(args.arg(0), "length")
    if target > 100_000_000: rangeErr("pad length too large")
    let fill = (if args.len > 1: wantStr(args[1], "fill") else: " ").toRunes
    var pad: seq[Rune]
    let need = target - s.runeLen
    if fill.len > 0:
      for i in 0 ..< max(0, need): pad.add fill[i mod fill.len]
    newStr(if name == "padStart": $pad & s else: s & $pad)
  of "charAt", "at", "codePointAt":
    let r = s.toRunes
    var i = wantInt(args.arg(0), "index")
    if i < 0 and name == "at": i += r.len
    if i < 0 or i >= r.len: Null
    elif name == "codePointAt": newNum(int(r[i]))
    else: newStr($r[i])
  of "concat":
    var r = s
    for x in args: r.add wantStr(x, "concat argument")
    newStr(r)
  else: self

proc toFixed(n: float, digits: int): string =
  ## Rounds half away from zero on the decimal form people see: (1.005).toFixed(2) == "1.01"
  if digits < 0 or digits > 20: rangeErr("toFixed digits must be 0..20")
  let shortest = $abs(n)
  if 'e' in shortest: return formatFloat(n, ffDecimal, digits).strip(chars = {'.'}, leading = false)
  let parts = shortest.split('.')
  var intPart = parts[0]
  var frac = if parts.len > 1: parts[1] else: ""
  let roundUp = frac.len > digits and frac[digits] >= '5'
  frac = if frac.len >= digits: frac[0 ..< digits] else: frac & repeat('0', digits - frac.len)
  var all = intPart & frac
  if roundUp:
    var i = all.high
    while i >= 0 and all[i] == '9': (all[i] = '0'; dec i)
    if i < 0: all = "1" & all else: all[i] = succ(all[i])
  result = if digits > 0: all[0 ..< all.len - digits] & "." & all[all.len - digits .. ^1] else: all
  if n < 0 and result.contains({'1'..'9'}): result = "-" & result

proc callMethod*(self: Value, name: string, args: seq[Value]): Value =
  ## Precondition: hasMethod(self, name)
  case self.kind
  of vkArray: arrayMethod(self, name, args)
  of vkStr: stringMethod(self, name, args)
  of vkNum:
    if name == "toFixed": newStr(toFixed(self.num, if args.len > 0: wantInt(args[0]) else: 0))
    else: newStr(numStr(self.num))
  of vkPromise:
    case name
    of "then": chain(self.prom, args.arg(0), args.arg(1), nil)
    of "catch": chain(self.prom, nil, wantFn(args.arg(0), "catch handler"), nil)
    else: chain(self.prom, nil, nil, wantFn(args.arg(0), "finally handler"))
  of vkMap, vkSet:
    case name
    of "get": (let k = hashKey(args.arg(0)); if k in self.entries: self.entries[k].v else: Null)
    of "set":
      guard self
      self.entries[hashKey(args.arg(0))] = (args.arg(0), args.arg(1))
      self
    of "add":
      guard self
      self.entries[hashKey(args.arg(0))] = (args.arg(0), args.arg(0))
      self
    of "has": newBool(hashKey(args.arg(0)) in self.entries)
    of "remove":
      guard self
      let k = hashKey(args.arg(0))
      let had = k in self.entries
      self.entries.del(k)
      newBool(had)
    of "clear":
      guard self
      self.entries.clear()
      Null
    of "forEach":
      let f = wantFn(args.arg(0))
      var snapshot: seq[Entry]
      for e in self.entries.values: snapshot.add e
      for e in snapshot: discard callFn(f, e.v, e.k)
      Null
    else:
      var r: seq[Value]
      for e in self.entries.values:
        if name == "keys": r.add e.k
        elif name == "values": r.add e.v
        else: r.add newArr(@[e.k, e.v])
      newArr(r)
  else: newStr(display(self))

# ---- JSON -----------------------------------------------------------------------
proc fromJson*(j: JsonNode): Value =
  case j.kind
  of JNull: Null
  of JBool: newBool(j.getBool)
  of JInt: newNum(float(j.getBiggestInt))
  of JFloat: checkNum(j.getFloat)
  of JString: newStr(j.getStr)
  of JArray:
    var r: seq[Value]
    for x in j: r.add fromJson(x)
    newArr(r)
  of JObject:
    let o = newObj()
    for k, v in j: o.props[k] = fromJson(v)
    o

proc toJson(v: Value, indent: int, level: int, seen: var HashSet[int]): string =
  if level > 1000: rangeErr("structure is nested too deeply for JSON")
  case v.kind
  of vkNull, vkShort: "null"
  of vkBool: $v.b
  of vkNum: numStr(v.num)
  of vkStr: escapeJson(v.str)
  of vkArray, vkObject:
    let id = cast[int](v)
    if id in seen: typeErr("cannot convert a circular structure to JSON")
    seen.incl id
    var parts: seq[string]
    if v.kind == vkArray:
      for x in v.arr: parts.add toJson(x, indent, level + 1, seen)
    else:
      for k, x in v.props:
        if v.cls != nil and v.cls.isA(ErrorClass) and k == "stack": continue
        parts.add escapeJson(k) & (if indent > 0: ": " else: ":") & toJson(x, indent, level + 1, seen)
    seen.excl id
    let (o, c) = if v.kind == vkArray: ("[", "]") else: ("{", "}")
    if parts.len == 0 or indent == 0: o & parts.join(",") & c
    else:
      let ind = repeat(' ', indent * (level + 1))
      o & "\n" & ind & parts.join(",\n" & ind) & "\n" & repeat(' ', indent * level) & c
  else: typeErr("cannot convert " & v.typeName & " to JSON")

proc jsonStringify*(v: Value, indent = 0): string =
  var seen: HashSet[int]
  toJson(v, indent, 0, seen)

# ---- globals --------------------------------------------------------------------
proc fn*(o: Value, name: string, f: proc(a: seq[Value]): Value {.closure.}) =
  o.props[name] = newFn(name, proc(self: Value, args: seq[Value]): Value = f(args))

proc namespace*(): Value = newObj()

proc deepEqual*(a, b: Value, depth = 0): bool =
  if depth > 500: rangeErr("structure too deep to compare")
  if equals(a, b): return true
  if a.kind != b.kind: return false
  case a.kind
  of vkArray:
    if a.arr.len != b.arr.len: return false
    for i in 0 ..< a.arr.len:
      if not deepEqual(a.arr[i], b.arr[i], depth + 1): return false
    true
  of vkObject:
    if a.cls != b.cls or a.props.len != b.props.len: return false
    for k, v in a.props:
      if k notin b.props or not deepEqual(v, b.props[k], depth + 1): return false
    true
  of vkMap, vkSet:
    if a.entries.len != b.entries.len: return false
    for k, e in a.entries:
      if k notin b.entries or not deepEqual(e.v, b.entries[k].v, depth + 1): return false
    true
  else: false

proc parseNumber(s: string): Value =
  ## strict: the whole string must be a number, else null
  let t = strutils.strip(s)
  if t.len == 0 or t[0] notin {'0'..'9', '-', '+', '.'} or '_' in t: return Null
  try:
    let n = parseFloat(t)
    if n != n or abs(n) == Inf: Null else: newNum(n)
  except ValueError: Null

proc makeGlobals*(): OrderedTable[string, Value] =
  var g: OrderedTable[string, Value]
  randomize()

  let console = namespace()
  for (name, toErr) in [("log", false), ("info", false), ("debug", false), ("warn", true), ("error", true)]:
    let errStream = toErr
    closureScope:
      let target = if errStream: stderr else: stdout
      console.fn name, proc(a: seq[Value]): Value =
        var parts: seq[string]
        for x in a: parts.add display(x)
        target.writeLine parts.join(" ")
        flushFile target
        Null
  g["console"] = console

  let m = namespace()
  m.props["PI"] = newNum(PI)
  m.props["E"] = newNum(E)
  for (name, f) in [("abs", proc(x: float): float {.nimcall.} = abs(x)),
      ("floor", proc(x: float): float {.nimcall.} = floor(x)),
      ("ceil", proc(x: float): float {.nimcall.} = ceil(x)),
      ("round", proc(x: float): float {.nimcall.} = round(x)),
      ("trunc", proc(x: float): float {.nimcall.} = trunc(x)),
      ("sqrt", proc(x: float): float {.nimcall.} = sqrt(x)),
      ("log", proc(x: float): float {.nimcall.} = ln(x)),
      ("log10", proc(x: float): float {.nimcall.} = log10(x)),
      ("exp", proc(x: float): float {.nimcall.} = exp(x)),
      ("sin", proc(x: float): float {.nimcall.} = sin(x)),
      ("cos", proc(x: float): float {.nimcall.} = cos(x)),
      ("tan", proc(x: float): float {.nimcall.} = tan(x))]:
    closureScope:
      let op = f
      m.fn name, proc(a: seq[Value]): Value = checkNum(op(wantNum(a.arg(0))))
  for (name, wantMax) in [("min", false), ("max", true)]:
    closureScope:
      let isMax = wantMax
      let label = name
      m.fn name, proc(a: seq[Value]): Value =
        if a.len == 0: typeErr("Math." & label & " needs at least one argument")
        var r = wantNum(a[0])
        for x in a: r = if isMax: max(r, wantNum(x)) else: min(r, wantNum(x))
        newNum(r)
  m.fn "pow", proc(a: seq[Value]): Value = checkNum(pow(wantNum(a.arg(0)), wantNum(a.arg(1))))
  m.fn "random", proc(a: seq[Value]): Value = newNum(rand(1.0) mod 1.0)
  m.fn "approx", proc(a: seq[Value]): Value =
    let x = wantNum(a.arg(0))
    let y = wantNum(a.arg(1))
    let eps = if a.len > 2: wantNum(a[2]) else: 1e-9
    newBool(abs(x - y) <= eps * max(1.0, max(abs(x), abs(y))))
  g["Math"] = m

  let js = namespace()
  js.fn "parse", proc(a: seq[Value]): Value =
    let text = wantStr(a.arg(0), "JSON text")
    var nesting = 0
    for c in text:
      if c in {'[', '{'}: inc nesting
      elif c in {']', '}'}: dec nesting
      if nesting > 1000: fail("SyntaxError", "JSON is nested too deeply")
    try: fromJson(parseJson(text))
    except JsonParsingError, ValueError: fail("SyntaxError", "invalid JSON: " & getCurrentExceptionMsg())
  js.fn "stringify", proc(a: seq[Value]): Value =
    newStr(jsonStringify(a.arg(0), if a.len > 1: clamp(wantInt(a[1], "indent"), 0, 10) else: 0))
  g["JSON"] = js

  let obj = namespace()
  proc wantObj(v: Value): Value =
    if v.kind != vkObject: typeErr("expected an object, got " & v.typeName)
    v
  obj.fn "keys", proc(a: seq[Value]): Value =
    var r: seq[Value]
    for k in wantObj(a.arg(0)).props.keys: r.add newStr(k)
    newArr(r)
  obj.fn "values", proc(a: seq[Value]): Value =
    var r: seq[Value]
    for v in wantObj(a.arg(0)).props.values: r.add v
    newArr(r)
  obj.fn "entries", proc(a: seq[Value]): Value =
    var r: seq[Value]
    for k, v in wantObj(a.arg(0)).props: r.add newArr(@[newStr(k), v])
    newArr(r)
  obj.fn "has", proc(a: seq[Value]): Value =
    newBool(wantStr(a.arg(1), "key") in wantObj(a.arg(0)).props)
  obj.fn "assign", proc(a: seq[Value]): Value =
    let t = wantObj(a.arg(0))
    guard t
    for i in 1 ..< a.len:
      if a[i].kind != vkNull:
        for k, v in wantObj(a[i]).props: t.props[k] = v
    t
  obj.fn "without", proc(a: seq[Value]): Value =
    var drop: HashSet[string]
    for i in 1 ..< a.len: drop.incl wantStr(a[i], "key")
    let r = newObj()
    for k, v in wantObj(a.arg(0)).props:
      if k notin drop: r.props[k] = v
    r
  obj.fn "fromEntries", proc(a: seq[Value]): Value =
    let r = newObj()
    for e in wantArr(a.arg(0)).arr:
      let pair = wantArr(e, "entry")
      if pair.arr.len != 2: typeErr("each entry must be [key, value]")
      r.props[wantStr(pair.arr[0], "key")] = pair.arr[1]
    r
  obj.fn "freeze", proc(a: seq[Value]): Value =
    let v = a.arg(0)
    if v.kind != vkNull and v.kind notin {vkBool, vkNum, vkStr}: v.frozen = true
    v
  g["Object"] = obj

  let arr = namespace()
  arr.fn "isArray", proc(a: seq[Value]): Value = newBool(a.arg(0).kind == vkArray)
  arr.fn "of", proc(a: seq[Value]): Value = newArr(a)
  arr.fn "from", proc(a: seq[Value]): Value =
    let v = a.arg(0)
    var r: seq[Value]
    case v.kind
    of vkArray: r = v.arr
    of vkStr:
      for c in v.str.runes: r.add newStr($c)
    of vkMap:
      for e in v.entries.values: r.add newArr(@[e.k, e.v])
    of vkSet:
      for e in v.entries.values: r.add e.k
    else: typeErr("Array.from needs an array, string, Map or Set")
    newArr(r)
  arr.fn "range", proc(a: seq[Value]): Value =
    var lo = 0.0
    var hi = wantNum(a.arg(0))
    if a.len > 1: (lo = hi; hi = wantNum(a[1]))
    let step = if a.len > 2: wantNum(a[2]) else: 1.0
    if step == 0 or (hi - lo) / step > 10_000_000: rangeErr("invalid range")
    var r: seq[Value]
    var x = lo
    while (step > 0 and x < hi) or (step < 0 and x > hi):
      r.add newNum(x)
      x += step
    newArr(r)
  g["Array"] = arr

  let num = namespace()
  num.props["MAX_SAFE_INTEGER"] = newNum(maxSafe)
  num.fn "parse", proc(a: seq[Value]): Value = parseNumber(wantStr(a.arg(0)))
  num.fn "parseRadix", proc(a: seq[Value]): Value =
    let s = wantStr(a.arg(0)).toLowerAscii
    let radix = wantInt(a.arg(1), "radix")
    if radix < 2 or radix > 36: rangeErr("radix must be 2..36")
    var r = 0.0
    var i = if s.startsWith("-"): 1 else: 0
    if i >= s.len: return Null
    while i < s.len:
      let d = if s[i] in Digits: ord(s[i]) - ord('0') elif s[i] in {'a'..'z'}: ord(s[i]) - ord('a') + 10 else: 99
      if d >= radix: return Null
      r = r * float(radix) + float(d)
      if r > maxSafe: rangeErr("number exceeds safe integer range")
      inc i
    newNum(if s[0] == '-': -r else: r)
  num.fn "isInteger", proc(a: seq[Value]): Value =
    newBool(a.arg(0).kind == vkNum and a[0].num == floor(a[0].num))
  g["Number"] = num

  g["String"] = newFn("String", proc(self: Value, a: seq[Value]): Value = newStr(display(a.arg(0))))

  let date = namespace()
  date.fn "now", proc(a: seq[Value]): Value = newNum(floor(epochTime() * 1000))
  date.fn "iso", proc(a: seq[Value]): Value =
    let ms = if a.len > 0: wantNum(a[0]) else: epochTime() * 1000
    newStr(fromUnixFloat(ms / 1000).utc.format("yyyy-MM-dd'T'HH:mm:ss'.'fff'Z'"))
  date.fn "parse", proc(a: seq[Value]): Value =
    let s = wantStr(a.arg(0))
    for f in ["yyyy-MM-dd'T'HH:mm:ss'.'fffzzz", "yyyy-MM-dd'T'HH:mm:sszzz"]:
      try: return newNum(floor(times.parse(s, f, utc()).toTime.toUnixFloat * 1000))
      except ValueError: discard
    Null
  g["Date"] = date
  g
