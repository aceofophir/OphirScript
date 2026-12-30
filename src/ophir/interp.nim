## Compiles the AST to Nim closures, resolving every name statically.
import std/[tables, math, strutils, unicode, os]
import lexer, parser, value, builtins, async

type
  Scope = ref object
    vars: seq[Value]      ## nil slot == declared but not yet initialised
    up: Scope
  Sig = enum sNone, sBreak, sContinue, sReturn
  Eval = proc(s: Scope): Value {.closure.}
  Exec = proc(s: Scope): Sig {.closure.}
  Binder = proc(s: Scope, v: Value) {.closure.}
  Binding = ref object
    idx: int
    isConst, ready: bool
  CScope = ref object
    names: Table[string, Binding]
    up: CScope
    isFn: bool
    count: int
  Interp* = ref object
    globalCs: CScope
    globals: Scope
    modules: Table[string, Value]
    loading: seq[string]
    natives*: Table[string, proc(): Value {.closure.}]
    libs*: Table[string, string]     ## standard modules written in OphirScript
  Ctx = object
    it: Interp
    file, dir: string
    exports: ref seq[(string, int)]

var retVal: Value

let
  MapClass = ClassInfo(name: "Map")
  SetClass = ClassInfo(name: "Set")

proc cerr(n: Node, msg: string) {.noreturn.} = synErr(msg, n.line, n.col)

# ---- static scopes ----------------------------------------------------------------
proc declare(cs: CScope, n: Node, name: string, isConst: bool, ready = false): Binding =
  if name in cs.names: cerr(n, "'" & name & "' is already declared in this scope")
  result = Binding(idx: cs.count, isConst: isConst, ready: ready)
  inc cs.count
  cs.names[name] = result

proc resolve(cs: CScope, n: Node, name: string): tuple[hops, idx: int, b: Binding] =
  var c = cs
  var hops = 0
  var crossedFn = false
  while c != nil:
    if name in c.names:
      let b = c.names[name]
      if not b.ready and not crossedFn: cerr(n, "'" & name & "' is used before its declaration")
      return (hops, b.idx, b)
    if c.isFn: crossedFn = true
    c = c.up
    inc hops
  if name == "this": cerr(n, "'this' is only available inside methods")
  cerr(n, "'" & name & "' is not defined")

proc ancestor(s: Scope, hops: int): Scope {.inline.} =
  result = s
  for _ in 0 ..< hops: result = result.up

proc load(cs: CScope, n: Node, name: string): Eval =
  let (hops, idx, _) = resolve(cs, n, name)
  template check(v: Value): Value =
    let x = v
    if x == nil: fail("ReferenceError", "'" & name & "' is used before it is initialised")
    x
  case hops
  of 0: result = proc(s: Scope): Value = check(s.vars[idx])
  of 1: result = proc(s: Scope): Value = check(s.up.vars[idx])
  else: result = proc(s: Scope): Value = check(ancestor(s, hops).vars[idx])

proc names(pat: Node, into: var seq[Node]) =
  if pat == nil: return
  case pat.kind
  of kIdent: into.add pat
  of kElem: names(pat.kids[0], into)
  of kRest: names(pat.kids[0], into)
  of kArrayPat, kObjectPat:
    for k in pat.kids: names(k, into)
  else: discard

proc unwrapExport(n: Node): Node =
  if n.kind == kExport and n.s == "decl": n.kids[0] else: n

proc hoist(cs: CScope, stmts: seq[Node]) =
  for raw in stmts:
    let st = unwrapExport(raw)
    if st.kind == kDecls:
      for d in st.kids:
        var ids: seq[Node]
        names(d.kids[0], ids)
        for id in ids: discard cs.declare(id, id.s, st.flag, ready = st.s == "function")
    elif st.kind == kImport:
      for k in st.kids:
        discard cs.declare(k, (if st.flag: k.s else: k.kids[0].s), true)

proc declaresNames(stmts: seq[Node]): bool =
  for s in stmts:
    if unwrapExport(s).kind in {kDecls, kImport}: return true

# ---- operations --------------------------------------------------------------------
proc lookupMethod(c: ClassInfo, name: string): Value =
  var x = c
  while x != nil:
    x.methods.withValue(name, m): return m[]
    x = x.parent

proc lookupStatic(c: ClassInfo, name: string): Value =
  var x = c
  while x != nil:
    if name in x.statics: return x.statics[name]
    x = x.parent

proc bindFn(f, self: Value): Value =
  newFn(f.name, proc(_: Value, args: seq[Value]): Value = invoke(f, self, args), f.arity)

proc boundBuiltin(obj: Value, name: string): Value =
  newFn(name, proc(_: Value, args: seq[Value]): Value = callMethod(obj, name, args))

proc noProp(obj: Value, name: string) {.noreturn.} =
  let what = if obj.kind == vkObject and obj.cls != nil: "instance of " & obj.cls.name else: obj.typeName
  typeErr(what & " has no property '" & name & "'")

proc getMember(obj: Value, name: string): Value =
  case obj.kind
  of vkObject:
    if name in obj.props: return obj.props[name]
    if obj.cls != nil:
      let m = lookupMethod(obj.cls, name)
      if m != nil: return bindFn(m, obj)
      if name == "toString": return boundBuiltin(obj, name)
      noProp(obj, name)
    return Null
  of vkNull, vkShort: typeErr("cannot read property '" & name & "' of null")
  of vkClass:
    let v = lookupStatic(obj.info, name)
    if v != nil: return v
    if name == "name": return newStr(obj.info.name)
    noProp(obj, name)
  else:
    if name == "length":
      case obj.kind
      of vkArray: return newNum(obj.arr.len)
      of vkStr: return newNum(obj.str.runeLen)
      of vkFunc: return newNum(obj.arity)
      else: discard
    if name == "size" and obj.kind in {vkMap, vkSet}: return newNum(obj.entries.len)
    if name == "name" and obj.kind == vkFunc: return newStr(obj.name)
    if hasMethod(obj, name): return boundBuiltin(obj, name)
    noProp(obj, name)

proc callProp(obj: Value, name: string, args: seq[Value]): Value =
  case obj.kind
  of vkObject:
    if name in obj.props: return invoke(obj.props[name], obj, args)
    if obj.cls != nil:
      let m = lookupMethod(obj.cls, name)
      if m != nil: return invoke(m, obj, args)
    if name == "toString": return newStr(display(obj))
    typeErr("'" & name & "' is not a method of this object")
  of vkClass:
    let v = lookupStatic(obj.info, name)
    if v != nil: return invoke(v, obj, args)
    typeErr(obj.info.name & " has no static method '" & name & "'")
  of vkNull: typeErr("cannot call '" & name & "' on null")
  else:
    if hasMethod(obj, name): return callMethod(obj, name, args)
    typeErr(obj.typeName & " has no method '" & name & "'")

proc elemIndex(len: int, key: Value): int =
  result = wantInt(key, "index")
  if result < 0 or result >= len:
    rangeErr("index " & $result & " is out of bounds for length " & $len)

proc getIndex(obj, key: Value): Value =
  case obj.kind
  of vkArray: obj.arr[elemIndex(obj.arr.len, key)]
  of vkStr:
    let r = obj.str.toRunes
    newStr($r[elemIndex(r.len, key)])
  of vkObject, vkClass: getMember(obj, wantStr(key, "object key"))
  of vkMap: typeErr("use map.get(key) to read a Map")
  else: typeErr("cannot index a value of type " & obj.typeName)

proc setProp(obj, key, v: Value) =
  if obj.frozen: typeErr("cannot modify a frozen " & obj.typeName)
  case obj.kind
  of vkObject: obj.props[wantStr(key, "object key")] = v
  of vkArray:
    let i = wantInt(key, "index")
    if i == obj.arr.len: obj.arr.add v
    else: obj.arr[elemIndex(obj.arr.len, key)] = v
  of vkClass: obj.info.statics[wantStr(key, "key")] = v
  else: typeErr("cannot set a property on " & obj.typeName)

proc arith(a, b, r: float): Value =
  result = checkNum(r)
  if a == floor(a) and b == floor(b) and abs(a) <= maxSafe and abs(b) <= maxSafe and
     r == floor(r) and abs(r) > maxSafe:
    rangeErr("integer result exceeds the safe integer range")

proc opFn(op: string): proc(a, b: Value): Value {.nimcall.} =
  template num(body: untyped) =
    result = proc(a {.inject.}, b {.inject.}: Value): Value {.nimcall.} =
      let x {.inject.} = wantNum(a, "left operand")
      let y {.inject.} = wantNum(b, "right operand")
      body
  template bits(expr: untyped) =
    result = proc(a, b: Value): Value {.nimcall.} =
      let x {.inject.} = int64(wantInt(a, "left operand"))
      let y {.inject.} = int64(wantInt(b, "right operand"))
      let r: int64 = expr
      if abs(float(r)) > maxSafe: rangeErr("integer result exceeds the safe integer range")
      newNum(float(r))
  template order(test: untyped) =
    result = proc(a, b: Value): Value {.nimcall.} =
      let c {.inject.} = compareValues(a, b)
      newBool(test)
  case op
  of "+":
    result = proc(a, b: Value): Value {.nimcall.} =
      if a.kind == vkNum and b.kind == vkNum: arith(a.num, b.num, a.num + b.num)
      elif a.kind == vkStr and b.kind == vkStr: newStr(a.str & b.str)
      else: typeErr("cannot add " & a.typeName & " and " & b.typeName & " (use a template literal to build strings)")
  of "-": num(arith(x, y, x - y))
  of "*": num(arith(x, y, x * y))
  of "/": num(checkNum(x / y))
  of "%": num((if y == 0: rangeErr("modulo by zero") else: checkNum(x mod y)))
  of "**": num(arith(x, y, pow(x, y)))
  of "==": result = proc(a, b: Value): Value {.nimcall.} = newBool(equals(a, b))
  of "!=": result = proc(a, b: Value): Value {.nimcall.} = newBool(not equals(a, b))
  of "<": order(c < 0)
  of ">": order(c > 0)
  of "<=": order(c <= 0)
  of ">=": order(c >= 0)
  of "&": bits(x and y)
  of "|": bits(x or y)
  of "^": bits(x xor y)
  of "<<": bits(if y < 0 or y > 52 or abs(x) > (int64(maxSafe) shr y): (rangeErr("shift out of range"); 0'i64) else: x shl y)
  of ">>": bits(if y < 0 or y > 63: (rangeErr("shift out of range"); 0'i64) else: ashr(x, y))
  of "instanceof":
    result = proc(a, b: Value): Value {.nimcall.} =
      if b.kind != vkClass: typeErr("right side of instanceof must be a class")
      if b.info == MapClass: newBool(a.kind == vkMap)
      elif b.info == SetClass: newBool(a.kind == vkSet)
      elif b.info == PromiseClass: newBool(a.kind == vkPromise)
      else: newBool(a.kind == vkObject and a.cls != nil and a.cls.isA(b.info))
  of "in":
    result = proc(a, b: Value): Value {.nimcall.} =
      case b.kind
      of vkObject: newBool(wantStr(a, "key") in b.props)
      of vkMap, vkSet: newBool(hashKey(a) in b.entries)
      else: typeErr("'in' needs an object, Map or Set (use array.includes for arrays)")
  else: raiseAssert "unknown operator " & op

proc construct(info: ClassInfo, obj: Value, args: seq[Value]) =
  let body = newFn(info.name, proc(self: Value, a: seq[Value]): Value =
    if info.ctor != nil:
      if info.parent == nil and info.initFields != nil: info.initFields(self)
      discard info.ctor(self, a)
    else:
      if info.parent != nil: construct(info.parent, self, a)
      if info.initFields != nil: info.initFields(self)
    Null)
  discard invoke(body, obj, args)

proc instantiate(cls: Value, args: seq[Value]): Value =
  if cls.kind != vkClass: typeErr("'new' needs a class, got " & cls.typeName)
  if cls.info == PromiseClass:
    if args.len == 0: typeErr("new Promise needs a function (resolve, reject) => ...")
    result = constructPromise(args[0])
  elif cls.info == MapClass or cls.info == SetClass:
    let isMap = cls.info == MapClass
    result = if isMap: Value(kind: vkMap) else: Value(kind: vkSet)
    if args.len > 0 and args[0] != Null:
      for x in wantArr(args[0], "initial entries").arr:
        if isMap:
          let p = wantArr(x, "entry").arr
          if p.len != 2: typeErr("each Map entry must be [key, value]")
          result.entries[hashKey(p[0])] = (p[0], p[1])
        else: result.entries[hashKey(x)] = (x, x)
  else:
    result = newObj(cls.info)
    construct(cls.info, result, args)

# ---- compiler -------------------------------------------------------------------------
proc expr(c: Ctx, cs: CScope, n: Node): Eval
proc stmt(c: Ctx, cs: CScope, n: Node): Exec
proc function(c: Ctx, cs: CScope, n: Node, hasThis: bool, name: string): Eval
proc import0(it: Interp, spec, fromDir: string): Value

proc binder(c: Ctx, cs: CScope, pat: Node): Binder =
  case pat.kind
  of kIdent:
    let b = cs.names[pat.s]
    b.ready = true
    let idx = b.idx
    result = proc(s: Scope, v: Value) = s.vars[idx] = v
  of kArrayPat:
    var items: seq[(int, Binder, Eval, bool)]
    for i, k in pat.kids:
      case k.kind
      of kHole: discard
      of kRest: items.add((i, c.binder(cs, k.kids[0]), Eval(nil), true))
      else:
        let d = if k.kids[1] == nil: Eval(nil) else: c.expr(cs, k.kids[1])
        items.add((i, c.binder(cs, k.kids[0]), d, false))
    result = proc(s: Scope, v: Value) =
      let a = wantArr(v, "destructured value").arr
      for (i, bindTo, dflt, rest) in items:
        if rest: bindTo(s, newArr(if i < a.len: a[i .. ^1] else: @[]))
        elif i < a.len: bindTo(s, a[i])
        elif dflt != nil: bindTo(s, dflt(s))
        else: rangeErr("not enough elements to destructure")
  of kObjectPat:
    var items: seq[(string, Binder, Eval, bool)]
    var taken: seq[string]
    for k in pat.kids:
      if k.kind == kRest: items.add(("", c.binder(cs, k.kids[0]), Eval(nil), true))
      else:
        taken.add k.s
        let d = if k.kids[1] == nil: Eval(nil) else: c.expr(cs, k.kids[1])
        items.add((k.s, c.binder(cs, k.kids[0]), d, false))
    result = proc(s: Scope, v: Value) =
      if v.kind != vkObject: typeErr("cannot destructure " & v.typeName & " as an object")
      for (key, bindTo, dflt, rest) in items:
        if rest:
          let o = newObj()
          for k, x in v.props:
            if k notin taken: o.props[k] = x
          bindTo(s, o)
        elif key in v.props: bindTo(s, v.props[key])
        elif dflt != nil: bindTo(s, dflt(s))
        else: typeErr("property '" & key & "' is missing (give it a default)")
  else: cerr(pat, "invalid binding pattern")

proc argList(c: Ctx, cs: CScope, nodes: seq[Node]): proc(s: Scope): seq[Value] {.closure.} =
  var items: seq[(Eval, bool)]
  var anySpread = false
  for n in nodes:
    if n.kind == kSpread:
      items.add((c.expr(cs, n.kids[0]), true))
      anySpread = true
    else: items.add((c.expr(cs, n), false))
  if not anySpread:
    result = proc(s: Scope): seq[Value] =
      result = newSeq[Value](items.len)
      for i in 0 ..< items.len: result[i] = items[i][0](s)
  else:
    result = proc(s: Scope): seq[Value] =
      for (e, spread) in items:
        let v = e(s)
        if not spread: result.add v
        elif v.kind == vkArray: result.add v.arr
        elif v.kind == vkSet:
          for x in v.entries.values: result.add x.k
        else: typeErr("can only spread arrays and Sets here, got " & v.typeName)

proc setter(c: Ctx, cs: CScope, t: Node): Binder =
  case t.kind
  of kIdent:
    let (hops, idx, b) = resolve(cs, t, t.s)
    if b.isConst: cerr(t, "cannot reassign constant '" & t.s & "'")
    result = proc(s: Scope, v: Value) =
      let a = ancestor(s, hops)
      if a.vars[idx] == nil: fail("ReferenceError", "'" & t.s & "' is assigned before it is initialised")
      a.vars[idx] = v
  of kMember:
    if t.flag: cerr(t, "cannot assign through '?.'")
    let obj = c.expr(cs, t.kids[0])
    let key = newStr(t.s)
    result = proc(s: Scope, v: Value) = setProp(obj(s), key, v)
  of kIndex:
    let obj = c.expr(cs, t.kids[0])
    let key = c.expr(cs, t.kids[1])
    result = proc(s: Scope, v: Value) =
      let o = obj(s)
      setProp(o, key(s), v)
  else: cerr(t, "invalid assignment target")

proc modify(c: Ctx, cs: CScope, t: Node,
            f: proc(s: Scope, old: Value): tuple[write: bool, v, res: Value] {.closure.}): Eval =
  ## read-modify-write, evaluating the target's object and key only once
  if t.kind == kIdent:
    let get = c.expr(cs, t)
    let put = c.setter(cs, t)
    return proc(s: Scope): Value =
      let r = f(s, get(s))
      if r.write: put(s, r.v)
      r.res
  let obj = c.expr(cs, t.kids[0])
  let isMember = t.kind == kMember
  let key = if isMember: nil else: c.expr(cs, t.kids[1])
  let fixed = if isMember: newStr(t.s) else: nil
  result = proc(s: Scope): Value =
    let o = obj(s)
    let k = if isMember: fixed else: key(s)
    let old = if isMember: getMember(o, fixed.str) else: getIndex(o, k)
    let r = f(s, old)
    if r.write: setProp(o, k, r.v)
    r.res

proc classExpr(c: Ctx, cs: CScope, n: Node): Eval =
  let superE = if n.kids[0] == nil: Eval(nil) else: c.expr(cs, n.kids[0])
  let classCs = CScope(up: cs)
  discard classCs.declare(n, "%class", true, ready = true)
  if superE != nil: discard classCs.declare(n, "%derived", true, ready = true)
  let name = if n.s.len > 0: n.s else: "anonymous"
  var methods: seq[(string, Eval, bool)]
  var fields: seq[(string, CScope, Eval, bool)]
  var ctor: Eval = nil
  var seen: seq[string]

  proc hasSuper(x: Node): bool =
    if x == nil or x.kind == kClass: return false
    if x.kind == kSuperCall: return true
    for k in x.kids:
      if hasSuper(k): return true

  for i in 1 ..< n.kids.len:
    let m = n.kids[i]
    let id = (if m.flag: "static " else: "") & m.s
    if id in seen: cerr(m, "duplicate class member '" & m.s & "'")
    seen.add id
    if m.kind == kMethod:
      if m.s == "constructor" and not m.flag:
        if superE != nil and not hasSuper(m.kids[0]): cerr(m, "a subclass constructor must call super(...)")
        ctor = c.function(classCs, m.kids[0], true, name)
      else:
        methods.add((m.s, c.function(classCs, m.kids[0], true, m.s), m.flag))
    else:
      let fs = CScope(up: classCs, isFn: true)
      discard fs.declare(m, "this", true, ready = true)
      var init: Eval = proc(s: Scope): Value = Null
      if m.kids[0] != nil: init = c.expr(fs, m.kids[0])
      fields.add((m.s, fs, init, m.flag))

  result = proc(s: Scope): Value =
    let env = Scope(vars: newSeq[Value](classCs.count), up: s)
    let info = ClassInfo(name: name)
    result = Value(kind: vkClass, info: info)
    env.vars[0] = result
    if superE != nil:
      let p = superE(s)
      if p.kind != vkClass or p.info == MapClass or p.info == SetClass or p.info == PromiseClass:
        typeErr("class " & name & " can only extend a class")
      info.parent = p.info
      env.vars[1] = p
    for (mname, make, isStatic) in methods:
      if isStatic: info.statics[mname] = make(env)
      else: info.methods[mname] = make(env)
    if ctor != nil:
      let f = ctor(env)
      info.ctor = proc(self: Value, args: seq[Value]): Value = f.call(self, args)
    info.initFields = proc(self: Value) =
      for (fname, fs, init, isStatic) in fields:
        if not isStatic:
          self.props[fname] = init(Scope(vars: @[self], up: env))
    for (fname, fs, init, isStatic) in fields:
      if isStatic: info.statics[fname] = init(Scope(vars: @[result], up: env))

proc function(c: Ctx, cs: CScope, n: Node, hasThis: bool, name: string): Eval =
  let fs = CScope(up: cs, isFn: true)
  if hasThis: discard fs.declare(n, "this", true, ready = true)
  let params = n.kids[0].kids
  var binds: seq[(Binder, Eval, bool)]
  var required = 0
  for i, p in params:
    var ids: seq[Node]
    names(p, ids)
    for id in ids: discard fs.declare(id, id.s, false)
    if p.kind == kRest:
      binds.add((c.binder(fs, p.kids[0]), Eval(nil), true))
    else:
      let d = if p.kids[1] == nil: Eval(nil) else: c.expr(fs, p.kids[1])
      binds.add((c.binder(fs, p.kids[0]), d, false))
      if d == nil: required = i + 1
  let stmts = n.kids[1].kids
  hoist(fs, stmts)
  var fnInits, execs: seq[Exec]
  var lines: seq[int]
  for st in stmts:
    if st.kind == kDecls and st.s == "function": fnInits.add c.stmt(fs, st)
    else:
      execs.add c.stmt(fs, st)
      lines.add st.line
  let file = c.file
  let isAsync = n.isAsync
  result = proc(env: Scope): Value =
    var f: Value
    f = newFn(name, proc(self: Value, args: seq[Value]): Value =
      if args.len < required:
        typeErr((if name.len > 0: name else: "function") & " expects at least " & $required &
                " argument(s), got " & $args.len)
      let s = Scope(vars: newSeq[Value](fs.count), up: env)
      curFile = file
      if hasThis: s.vars[0] = self
      for i in 0 ..< binds.len:
        let (bindTo, dflt, rest) = binds[i]
        if rest: bindTo(s, newArr(if i < args.len: args[i .. ^1] else: @[]))
        elif i < args.len: bindTo(s, args[i])
        elif dflt != nil: bindTo(s, dflt(s))
        else: bindTo(s, Null)
      for e in fnInits: discard e(s)
      for i in 0 ..< execs.len:
        curLine = lines[i]
        if execs[i](s) == sReturn:
          result = retVal
          retVal = nil
          return
      return Null, required)
    if not isAsync: return f
    let body = f
    newFn(name, proc(self: Value, args: seq[Value]): Value =
      startAsync(proc(): Value = body.call(self, args)), required)

proc expr(c: Ctx, cs: CScope, n: Node): Eval =
  case n.kind
  of kNum:
    let v = newNum(n.n)
    result = proc(s: Scope): Value = v
  of kStr:
    let v = newStr(n.s)
    result = proc(s: Scope): Value = v
  of kBool:
    let v = newBool(n.flag)
    result = proc(s: Scope): Value = v
  of kNull: result = proc(s: Scope): Value = Null
  of kIdent: result = load(cs, n, n.s)
  of kThis: result = load(cs, n, "this")
  of kTemplate:
    var parts: seq[Eval]
    for k in n.kids: parts.add c.expr(cs, k)
    result = proc(s: Scope): Value =
      var r = ""
      for p in parts: r.add display(p(s))
      newStr(r)
  of kArray:
    let items = c.argList(cs, n.kids)
    result = proc(s: Scope): Value = newArr(items(s))
  of kObject:
    var items: seq[(int, string, Eval, Eval)]
    var seen: seq[string]
    for k in n.kids:
      case k.kind
      of kSpread: items.add((1, "", Eval(nil), c.expr(cs, k.kids[0])))
      of kComputedProp: items.add((2, "", c.expr(cs, k.kids[0]), c.expr(cs, k.kids[1])))
      else:
        if k.s in seen: cerr(k, "duplicate key '" & k.s & "'")
        seen.add k.s
        let v = k.kids[0]
        if v.kind == kFunc and v.n == 1: items.add((3, k.s, Eval(nil), c.function(cs, v, true, k.s)))
        else: items.add((0, k.s, Eval(nil), c.expr(cs, v)))
    result = proc(s: Scope): Value =
      result = newObj()
      for (kind, key, keyE, val) in items:
        case kind
        of 0: result.props[key] = val(s)
        of 1:
          let src = val(s)
          if src.kind == vkObject:
            for k, v in src.props: result.props[k] = v
          elif src != Null: typeErr("can only spread objects into an object, got " & src.typeName)
        of 2:
          let k = wantStr(keyE(s), "object key")
          result.props[k] = val(s)
        else: result.props[key] = bindFn(val(s), result)
  of kFunc:
    let make = c.function(cs, n, not n.flag and n.n == 1, n.s)
    result = proc(s: Scope): Value = make(s)
  of kClass: result = c.classExpr(cs, n)
  of kChain:
    let inner = c.expr(cs, n.kids[0])
    result = proc(s: Scope): Value =
      let v = inner(s)
      if v.kind == vkShort: Null else: v
  of kMember:
    let obj = c.expr(cs, n.kids[0])
    let name = n.s
    let optional = n.flag
    result = proc(s: Scope): Value =
      let o = obj(s)
      if o.kind == vkShort or (optional and o.kind == vkNull): return Short
      getMember(o, name)
  of kIndex:
    let obj = c.expr(cs, n.kids[0])
    let key = c.expr(cs, n.kids[1])
    let optional = n.flag
    result = proc(s: Scope): Value =
      let o = obj(s)
      if o.kind == vkShort or (optional and o.kind == vkNull): return Short
      getIndex(o, key(s))
  of kCall:
    let callee = n.kids[0]
    let args = c.argList(cs, n.kids[1 .. ^1])
    let optCall = n.flag
    if callee.kind == kMember and not optCall:
      let obj = c.expr(cs, callee.kids[0])
      let name = callee.s
      let optional = callee.flag
      result = proc(s: Scope): Value =
        let o = obj(s)
        if o.kind == vkShort or (optional and o.kind == vkNull): return Short
        let a = args(s)
        callProp(o, name, a)
    else:
      let f = c.expr(cs, callee)
      result = proc(s: Scope): Value =
        let fv = f(s)
        if fv.kind == vkShort or (optCall and fv.kind == vkNull): return Short
        invoke(fv, Null, args(s))
  of kNew:
    let cls = c.expr(cs, n.kids[0])
    let args = c.argList(cs, n.kids[1 .. ^1])
    result = proc(s: Scope): Value =
      let k = cls(s)
      instantiate(k, args(s))
  of kSuperCall:
    let cls = load(cs, n, "%class")
    discard resolve(cs, n, "%derived")
    let self = load(cs, n, "this")
    let args = c.argList(cs, n.kids)
    result = proc(s: Scope): Value =
      let info = cls(s).info
      let obj = self(s)
      construct(info.parent, obj, args(s))
      if info.initFields != nil: info.initFields(obj)
      Null
  of kSuperMember:
    let cls = load(cs, n, "%class")
    discard resolve(cs, n, "%derived")
    let self = load(cs, n, "this")
    let name = n.s
    result = proc(s: Scope): Value =
      let parent = cls(s).info.parent
      let obj = self(s)
      let m = if obj.kind == vkClass: lookupStatic(parent, name) else: lookupMethod(parent, name)
      if m == nil: typeErr("parent class has no method '" & name & "'")
      bindFn(m, obj)
  of kUnary:
    let a = c.expr(cs, n.kids[0])
    case n.s
    of "!": result = proc(s: Scope): Value = newBool(not wantBool(a(s), "operand of '!'"))
    of "-": result = proc(s: Scope): Value = newNum(-wantNum(a(s), "operand of '-'"))
    of "+": result = proc(s: Scope): Value = newNum(wantNum(a(s), "operand of unary '+' (use Number.parse for strings)"))
    of "~": result = proc(s: Scope): Value = newNum(float(not wantInt(a(s))))
    else: result = proc(s: Scope): Value = newStr(typeName(a(s)))
  of kBinary:
    let a = c.expr(cs, n.kids[0])
    let b = c.expr(cs, n.kids[1])
    let op = opFn(n.s)
    result = proc(s: Scope): Value =
      let x = a(s)
      let y = b(s)
      op(x, y)
  of kLogical:
    let a = c.expr(cs, n.kids[0])
    let b = c.expr(cs, n.kids[1])
    case n.s
    of "&&": result = proc(s: Scope): Value =
      newBool(wantBool(a(s), "left of '&&'") and wantBool(b(s), "right of '&&'"))
    of "||": result = proc(s: Scope): Value =
      newBool(wantBool(a(s), "left of '||' (use '??' for defaults)") or wantBool(b(s), "right of '||'"))
    else: result = proc(s: Scope): Value =
      let x = a(s)
      if x.kind == vkNull: b(s) else: x
  of kCond:
    let t = c.expr(cs, n.kids[0])
    let a = c.expr(cs, n.kids[1])
    let b = c.expr(cs, n.kids[2])
    result = proc(s: Scope): Value =
      if wantBool(t(s)): a(s) else: b(s)
  of kAssign:
    let target = n.kids[0]
    let rhs = c.expr(cs, n.kids[1])
    if n.s == "=":
      if target.kind == kArray:
        var puts: seq[Binder]
        for t in target.kids: puts.add c.setter(cs, t)
        result = proc(s: Scope): Value =
          let v = rhs(s)
          let a = wantArr(v, "destructured value").arr
          if a.len < puts.len: rangeErr("not enough elements to destructure")
          let copy = a
          for i, put in puts: put(s, copy[i])
          v
      else:
        let put = c.setter(cs, target)
        result = proc(s: Scope): Value =
          let v = rhs(s)
          put(s, v)
          v
    else:
      let op = n.s[0 .. ^2]
      case op
      of "??": result = c.modify(cs, target, proc(s: Scope, old: Value): tuple[write: bool, v, res: Value] =
        if old != Null: return (false, old, old)
        let v = rhs(s)
        (true, v, v))
      of "||", "&&":
        let isOr = op == "||"
        result = c.modify(cs, target, proc(s: Scope, old: Value): tuple[write: bool, v, res: Value] =
          if wantBool(old, "assignment target") == isOr: return (false, old, old)
          let v = newBool(wantBool(rhs(s), "right side"))
          (true, v, v))
      else:
        let f = opFn(op)
        result = c.modify(cs, target, proc(s: Scope, old: Value): tuple[write: bool, v, res: Value] =
          let v = f(old, rhs(s))
          (true, v, v))
  of kUpdate:
    let delta = if n.s == "++": 1.0 else: -1.0
    let prefix = n.flag
    result = c.modify(cs, n.kids[0], proc(s: Scope, old: Value): tuple[write: bool, v, res: Value] =
      let x = wantNum(old, "operand of ++/--")
      let v = arith(x, delta, x + delta)
      (true, v, if prefix: v else: old))
  of kAwait:
    let e = c.expr(cs, n.kids[0])
    let line = n.line
    result = proc(s: Scope): Value =
      let v = e(s)
      curLine = line
      awaitValue(v)
  else: cerr(n, "unexpected syntax")

proc blockExec(c: Ctx, cs: CScope, stmts: seq[Node]): Exec =
  let scoped = declaresNames(stmts)
  let inner = if scoped: CScope(up: cs) else: cs
  if scoped: hoist(inner, stmts)
  var execs: seq[Exec]
  var lines: seq[int]
  for st in stmts:
    if st.kind == kDecls and st.s == "function":
      execs.insert(c.stmt(inner, st), 0)
      lines.insert(st.line, 0)
    else:
      execs.add c.stmt(inner, st)
      lines.add st.line
  result = proc(s: Scope): Sig =
    let env = if scoped: Scope(vars: newSeq[Value](inner.count), up: s) else: s
    for i in 0 ..< execs.len:
      curLine = lines[i]
      let sig = execs[i](env)
      if sig != sNone: return sig
    sNone

proc body(c: Ctx, cs: CScope, n: Node): Exec =
  ## body of if/loop: a lone declaration still gets its own scope
  if n.kind == kBlock: c.blockExec(cs, n.kids) else: c.blockExec(cs, @[n])

proc escapes(n: Node, inLoop, inSwitch: bool): bool =
  if n == nil or n.kind in {kFunc, kClass}: return false
  if n.kind == kReturn: return true
  if n.kind == kContinue and not inLoop: return true
  if n.kind == kBreak and not (inLoop or inSwitch): return true
  let loop = inLoop or n.kind in {kFor, kForOf, kWhile, kDoWhile}
  for k in n.kids:
    if escapes(k, loop, inSwitch or n.kind == kSwitch): return true

template loopSig(run: Sig) =
  let sig = run      # evaluate the loop body exactly once
  if sig == sBreak: break
  if sig == sReturn: return sReturn

proc stmt(c: Ctx, cs: CScope, n: Node): Exec =
  case n.kind
  of kEmpty: result = proc(s: Scope): Sig = sNone
  of kExprStmt:
    let e = c.expr(cs, n.kids[0])
    result = proc(s: Scope): Sig =
      discard e(s)
      sNone
  of kDecls:
    var items: seq[(Binder, Eval)]
    for d in n.kids:
      let target = d.kids[0]
      var init: Eval
      if d.kids[1] == nil: init = proc(s: Scope): Value = Null
      elif d.kids[1].kind == kFunc and target.kind == kIdent:
        let fnNode = d.kids[1]
        if fnNode.s.len == 0: fnNode.s = target.s
        init = c.expr(cs, fnNode)
      else: init = c.expr(cs, d.kids[1])
      items.add((c.binder(cs, target), init))
    result = proc(s: Scope): Sig =
      for (bindTo, init) in items: bindTo(s, init(s))
      sNone
  of kBlock: result = c.blockExec(cs, n.kids)
  of kIf:
    let t = c.expr(cs, n.kids[0])
    let a = c.body(cs, n.kids[1])
    let b = if n.kids[2] == nil: Exec(nil) else: c.body(cs, n.kids[2])
    result = proc(s: Scope): Sig =
      if wantBool(t(s)): a(s)
      elif b != nil: b(s)
      else: sNone
  of kWhile, kDoWhile:
    let t = c.expr(cs, n.kids[0])
    let b = c.body(cs, n.kids[1])
    let isDo = n.kind == kDoWhile
    result = proc(s: Scope): Sig =
      var first = isDo
      while first or wantBool(t(s)):
        first = false
        loopSig(b(s))
      sNone
  of kFor:
    let init = n.kids[0]
    let scoped = init != nil and init.kind == kDecls
    let inner = if scoped: CScope(up: cs) else: cs
    if scoped: hoist(inner, @[init])
    let i = if init == nil: Exec(nil) else: c.stmt(inner, init)
    let t = if n.kids[1] == nil: Eval(nil) else: c.expr(inner, n.kids[1])
    let u = if n.kids[2] == nil: Eval(nil) else: c.expr(inner, n.kids[2])
    let b = c.body(inner, n.kids[3])
    result = proc(s: Scope): Sig =
      var env = if scoped: Scope(vars: newSeq[Value](inner.count), up: s) else: s
      if i != nil: discard i(env)
      while t == nil or wantBool(t(env)):
        loopSig(b(env))
        if scoped: env = Scope(vars: env.vars, up: s)   # fresh binding per iteration
        if u != nil: discard u(env)
      sNone
  of kForOf:
    let it = c.expr(cs, n.kids[1])
    let inner = CScope(up: cs)
    var ids: seq[Node]
    names(n.kids[0], ids)
    for id in ids: discard inner.declare(id, id.s, n.flag)
    let bindTo = c.binder(inner, n.kids[0])
    let b = c.body(inner, n.kids[2])
    result = proc(s: Scope): Sig =
      let src = it(s)
      var items: seq[Value]
      case src.kind
      of vkArray: items = src.arr
      of vkStr:
        for r in src.str.runes: items.add newStr($r)
      of vkMap:
        for e in src.entries.values: items.add newArr(@[e.k, e.v])
      of vkSet:
        for e in src.entries.values: items.add e.k
      else: typeErr("for...of needs an array, string, Map or Set, got " & src.typeName)
      for x in items:
        let env = Scope(vars: newSeq[Value](inner.count), up: s)
        bindTo(env, x)
        loopSig(b(env))
      sNone
  of kReturn:
    var e: Eval = proc(s: Scope): Value = Null
    if n.kids[0] != nil: e = c.expr(cs, n.kids[0])
    result = proc(s: Scope): Sig =
      retVal = e(s)
      sReturn
  of kBreak: result = proc(s: Scope): Sig = sBreak
  of kContinue: result = proc(s: Scope): Sig = sContinue
  of kThrow:
    let e = c.expr(cs, n.kids[0])
    let line = n.line
    result = proc(s: Scope): Sig =
      let v = e(s)
      curLine = line
      raise thrown(v)
  of kTry:
    let t = c.blockExec(cs, n.kids[0].kids)
    var catchExec: Exec = nil
    var bindErr: Binder = nil
    var catchCs: CScope = nil
    if n.kids[2] != nil:
      catchCs = CScope(up: cs)
      if n.kids[1] != nil:
        var ids: seq[Node]
        names(n.kids[1], ids)
        for id in ids: discard catchCs.declare(id, id.s, false)
        bindErr = c.binder(catchCs, n.kids[1])
      catchExec = c.blockExec(catchCs, n.kids[2].kids)
    var fin: Exec = nil
    if n.kids[3] != nil:
      if escapes(n.kids[3], false, false): cerr(n.kids[3], "'return', 'break' and 'continue' cannot leave 'finally'")
      fin = c.blockExec(cs, n.kids[3].kids)
    result = proc(s: Scope): Sig =
      let file = curFile
      var pending: ref CatchableError = nil
      try: result = t(s)
      except CatchableError as e:
        if e of ExitSignal: raise
        pending = e
      if pending != nil and catchExec != nil:
        curFile = file
        let v = if pending of OphirError: (ref OphirError)(pending).value
                else: makeError("Error", pending.msg)
        pending = nil
        try:
          let env = Scope(vars: newSeq[Value](catchCs.count), up: s)
          if bindErr != nil: bindErr(env, v)
          result = catchExec(env)
        except CatchableError as e:
          if e of ExitSignal: raise
          pending = e
      if fin != nil:
        let saved = retVal
        discard fin(s)
        retVal = saved
      if pending != nil: raise pending
  of kSwitch:
    let d = c.expr(cs, n.kids[0])
    var cases: seq[(seq[Eval], bool, Exec)]
    for i in 1 ..< n.kids.len:
      let k = n.kids[i]
      var vals: seq[Eval]
      for v in k.kids[0].kids: vals.add c.expr(cs, v)
      var stmts = k.kids[1].kids
      if stmts.len > 0 and stmts[^1].kind == kBreak: stmts.setLen(stmts.len - 1)
      cases.add((vals, k.flag, c.blockExec(cs, stmts)))
    result = proc(s: Scope): Sig =
      let v = d(s)
      var chosen = -1
      block find:
        for i, k in cases:
          for e in k[0]:
            if equals(v, e(s)):
              chosen = i
              break find
      if chosen < 0:
        for i, k in cases:
          if k[1]: chosen = i
      if chosen < 0: return sNone
      let sig = cases[chosen][2](s)     # no fall-through
      if sig == sBreak: sNone else: sig
  of kImport:
    if cs.up != c.it.globalCs: cerr(n, "'import' is only allowed at the top level of a file")
    let spec = n.s
    let it = c.it
    let dir = c.dir
    var binds: seq[(string, int)]
    for k in n.kids:
      let b = cs.names[if n.flag: k.s else: k.kids[0].s]
      b.ready = true
      let exported = if n.flag: "" else: k.s
      binds.add((exported, b.idx))
    result = proc(s: Scope): Sig =
      let m = it.import0(spec, dir)
      for (name, idx) in binds:
        if name.len == 0: s.vars[idx] = m
        elif name in m.props: s.vars[idx] = m.props[name]
        else: fail("SyntaxError", "module '" & spec & "' has no export '" & name & "'")
      sNone
  of kExport:
    if cs.up != c.it.globalCs: cerr(n, "'export' is only allowed at the top level of a file")
    if n.s == "decl":
      result = c.stmt(cs, n.kids[0])
      for d in n.kids[0].kids:
        var ids: seq[Node]
        names(d.kids[0], ids)
        for id in ids: c.exports[].add((id.s, cs.names[id.s].idx))
    else:
      for id in n.kids:
        if id.s notin cs.names: cerr(id, "cannot export '" & id.s & "': not declared in this module")
        c.exports[].add((id.s, cs.names[id.s].idx))
      result = proc(s: Scope): Sig = sNone
  else: cerr(n, "unexpected statement")

# ---- modules and entry points ------------------------------------------------------------
type Program = object
  run: proc(): Value {.closure.}

proc compileModule(it: Interp, src, file, dir: string): Program =
  try:
    let ast = parse(src)
    let c = Ctx(it: it, file: file, dir: dir, exports: new(seq[(string, int)]))
    let cs = CScope(up: it.globalCs, isFn: false)
    hoist(cs, ast)
    var fnInits, execs: seq[Exec]
    var lines: seq[int]
    for st in ast:
      if unwrapExport(st).s == "function" and unwrapExport(st).kind == kDecls: fnInits.add c.stmt(cs, st)
      else:
        execs.add c.stmt(cs, st)
        lines.add st.line
    result.run = proc(): Value =
      let s = Scope(vars: newSeq[Value](cs.count), up: it.globals)
      let (oldFile, oldLine) = (curFile, curLine)
      curFile = file
      for e in fnInits: discard e(s)
      for i in 0 ..< execs.len:
        curLine = lines[i]
        discard execs[i](s)
      curFile = oldFile
      curLine = oldLine
      result = newObj()
      for (name, idx) in c.exports[]: result.props[name] = s.vars[idx]
      result.frozen = true
  except SyntaxErr as e:
    raise newException(SyntaxErr, file & ":" & e.msg)

proc import0(it: Interp, spec, fromDir: string): Value =
  var key, src, dir: string
  if spec.startsWith(".") or spec.isAbsolute:
    var path = absolutePath(spec, fromDir)
    if path.splitFile.ext.len == 0: path.add ".oph"
    path.normalizePath
    key = path
    dir = path.parentDir
    if key in it.modules: return it.modules[key]
    if not fileExists(path): fail("IOError", "cannot find module '" & spec & "'")
    src = readFile(path)
  else:
    let name = if spec.startsWith("node:"): spec[5 .. ^1] else: spec
    key = name
    if key in it.modules: return it.modules[key]
    if name in it.natives:
      result = it.natives[name]()
      result.frozen = true
      it.modules[key] = result
      return
    if name notin it.libs: fail("IOError", "unknown module '" & spec & "' (local files start with ./)")
    src = it.libs[name]
    dir = fromDir
  if key in it.loading: fail("SyntaxError", "circular import: " & (it.loading & key).join(" -> "))
  it.loading.add key
  try:
    result = it.compileModule(src, key, dir).run()
    it.modules[key] = result
  finally: discard it.loading.pop

proc newInterp*(extra: openArray[(string, Value)]): Interp =
  result = Interp(globalCs: CScope(), globals: Scope())
  var g = makeGlobals()
  for name, info in errorClasses: g[name] = Value(kind: vkClass, info: info)
  g["Map"] = Value(kind: vkClass, info: MapClass)
  g["Set"] = Value(kind: vkClass, info: SetClass)
  setupPromiseClass()
  g["Promise"] = Value(kind: vkClass, info: PromiseClass)
  for (k, v) in extra: g[k] = v
  for name, v in g:
    discard result.globalCs.declare(Node(), name, true, ready = true)
    if v.kind == vkObject: v.frozen = true
    result.globals.vars.add v

proc check*(it: Interp, src, file: string) =
  discard it.compileModule(src, file, getCurrentDir())

proc runFile*(it: Interp, path: string) =
  discard it.import0(absolutePath(path), getCurrentDir())

proc runSource*(it: Interp, src, file: string) =
  discard it.compileModule(src, file, getCurrentDir()).run()

type Repl* = ref object
  it: Interp
  cs: CScope
  env: Scope

proc newRepl*(it: Interp): Repl =
  Repl(it: it, cs: CScope(up: it.globalCs), env: Scope(up: it.globals))

proc eval*(r: Repl, src: string): Value =
  ## returns nil when there is nothing to echo
  let ast = parse(src)
  let c = Ctx(it: r.it, file: "<repl>", dir: getCurrentDir(), exports: new(seq[(string, int)]))
  let saved = (r.cs.names, r.cs.count)
  var steps: seq[proc(): Value {.closure.}]
  try:
    hoist(r.cs, ast)
    for st in ast:
      closureScope:
        if st.kind == kExprStmt:
          let e = c.expr(r.cs, st.kids[0])
          steps.add(proc(): Value = e(r.env))
        else:
          let x = c.stmt(r.cs, st)
          steps.add(proc(): Value = (discard x(r.env); nil))
  except SyntaxErr:
    r.cs.names = saved[0]
    r.cs.count = saved[1]
    raise
  r.env.vars.setLen(r.cs.count)
  for step in steps: result = step()
