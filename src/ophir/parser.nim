## Recursive-descent / precedence-climbing parser producing a generic AST.
import std/strutils
import lexer

type
  NodeKind* = enum
    kNum, kStr, kTemplate, kBool, kNull, kIdent, kThis, kSuperCall, kSuperMember,
    kArray, kObject, kProp, kComputedProp, kSpread, kFunc, kClass, kMethod, kField,
    kUnary, kBinary, kLogical, kAssign, kUpdate, kCond, kCall, kNew, kMember, kIndex, kChain,
    kArrayPat, kObjectPat, kElem, kRest, kHole,
    kDecls, kDecl, kExprStmt, kBlock, kIf, kWhile, kDoWhile, kFor, kForOf, kReturn, kBreak,
    kContinue, kThrow, kTry, kSwitch, kCase, kImport, kImportName, kExport, kEmpty, kAwait
  Node* = ref object
    kind*: NodeKind
    s*: string
    n*: float
    flag*: bool            ## arrow / static / optional / prefix / const / namespace
    kids*: seq[Node]
    isAsync*: bool
    line*, col*: int
  Parser = object
    toks: seq[Token]
    pos: int
    fnDepth, loopDepth, switchDepth: int
    inAsync: bool          ## is 'await' allowed here?

proc peek(p: Parser, k = 0): Token = p.toks[min(p.pos + k, p.toks.high)]
proc advance(p: var Parser): Token =
  result = p.peek
  if p.pos < p.toks.high: inc p.pos
proc isP(p: Parser, s: string, k = 0): bool = p.peek(k).kind == tkPunct and p.peek(k).text == s
proc isK(p: Parser, s: string, k = 0): bool = p.peek(k).kind == tkKeyword and p.peek(k).text == s
proc err(p: Parser, msg: string) {.noreturn.} = synErr(msg, p.peek.line, p.peek.col)
proc accept(p: var Parser, s: string): bool =
  if p.isP(s) or p.isK(s):
    discard p.advance
    return true
proc expect(p: var Parser, s: string) =
  if not p.accept(s): p.err("expected '" & s & "' but found '" & p.peek.text & "'")

proc node(p: Parser, kind: NodeKind, kids: seq[Node] = @[], s = ""): Node =
  Node(kind: kind, kids: kids, s: s, line: p.peek.line, col: p.peek.col)
proc at(n: Node, t: Token): Node =
  n.line = t.line; n.col = t.col; n

proc banned(p: Parser) =
  let why = case p.peek.text
    of "var": "'var' was removed; use 'let' or 'const'"
    of "delete": "'delete' was removed; use Map, Object.without() or array.splice()"
    of "void": "'void' was removed; use null"
    of "with": "'with' was removed"
    of "eval": "'eval' was removed"
    of "arguments": "'arguments' was removed; use a rest parameter (...args)"
    of "undefined": "'undefined' does not exist; use null"
    of "yield": "'" & p.peek.text & "' is not supported in this version"
    else: ""
  if why.len > 0 and p.peek.kind == tkKeyword: p.err(why)

proc ident(p: var Parser): string =
  p.banned
  if p.peek.kind == tkIdent or p.isK("from") or p.isK("as") or p.isK("of"):
    return p.advance.text
  p.err("expected a name but found '" & p.peek.text & "'")

proc propName(p: var Parser): string =
  ## any word, string or number is a valid property name
  let t = p.peek
  case t.kind
  of tkIdent, tkKeyword, tkStr: result = p.advance.text
  else: p.err("expected a property name")

proc expression(p: var Parser): Node
proc statement(p: var Parser): Node
proc unary(p: var Parser): Node
proc blockStmt(p: var Parser): Node
proc pattern(p: var Parser): Node

proc elemWithDefault(p: var Parser, target: Node): Node =
  result = Node(kind: kElem, kids: @[target, nil], line: target.line, col: target.col)
  if p.accept("="): result.kids[1] = p.expression

proc pattern(p: var Parser): Node =
  if p.isP("["):
    result = p.node(kArrayPat)
    discard p.advance
    while not p.isP("]"):
      if p.isP(","):
        result.kids.add p.node(kHole)
      elif p.accept("..."):
        result.kids.add p.node(kRest, @[p.pattern])
      else:
        result.kids.add p.elemWithDefault(p.pattern)
      if not p.accept(","): break
    p.expect "]"
  elif p.isP("{"):
    result = p.node(kObjectPat)
    discard p.advance
    while not p.isP("}"):
      if p.accept("..."):
        result.kids.add p.node(kRest, @[p.pattern])
      else:
        let t = p.peek
        let key = p.propName
        var target: Node
        if p.accept(":"): target = p.pattern
        else:
          if t.kind != tkIdent: p.err("'" & key & "' cannot be used as a variable name")
          target = Node(kind: kIdent, s: key, line: t.line, col: t.col)
        let e = p.elemWithDefault(target)
        e.s = key
        result.kids.add e
      if not p.accept(","): break
    p.expect "}"
  else:
    let t = p.peek
    result = Node(kind: kIdent, s: p.ident, line: t.line, col: t.col)

proc funcBody(p: var Parser, fn: Node, isAsync: bool) =
  fn.isAsync = isAsync
  let outer = p.inAsync
  p.inAsync = isAsync
  let (l, s) = (p.loopDepth, p.switchDepth)
  p.loopDepth = 0; p.switchDepth = 0; inc p.fnDepth
  fn.kids.add p.blockStmt
  p.loopDepth = l; p.switchDepth = s; dec p.fnDepth
  p.inAsync = outer

proc params(p: var Parser): Node =
  let outer = p.inAsync
  p.inAsync = false
  defer: p.inAsync = outer
  p.expect "("
  result = p.node(kArray)
  while not p.isP(")"):
    if p.accept("..."):
      result.kids.add p.node(kRest, @[p.pattern])
      break
    result.kids.add p.elemWithDefault(p.pattern)
    if not p.accept(","): break
  p.expect ")"

proc funcRest(p: var Parser, name: string, t: Token, isAsync = false): Node =
  result = Node(kind: kFunc, s: name, line: t.line, col: t.col)
  result.kids.add p.params
  p.funcBody(result, isAsync)

proc arrow(p: var Parser, isAsync = false): Node =
  let t = p.peek
  result = Node(kind: kFunc, flag: true, line: t.line, col: t.col)
  if p.isP("("):
    result.kids.add p.params
  else:
    let id = p.pattern
    result.kids.add p.node(kArray, @[Node(kind: kElem, kids: @[id, nil], line: id.line)])
  p.expect "=>"
  if p.isP("{"):
    p.funcBody(result, isAsync)
  else:
    result.isAsync = isAsync
    let outer = p.inAsync
    p.inAsync = isAsync
    inc p.fnDepth
    let e = p.expression
    dec p.fnDepth
    p.inAsync = outer
    result.kids.add Node(kind: kBlock, kids: @[Node(kind: kReturn, kids: @[e], line: e.line)], line: e.line)

proc looksLikeArrow(p: Parser, start = 0): bool =
  if p.peek(start).kind == tkIdent: return p.isP("=>", start + 1)
  if not p.isP("(", start): return false
  var depth = 0
  var k = start
  while p.peek(k).kind != tkEof:
    if p.isP("(", k) or p.isP("[", k) or p.isP("{", k): inc depth
    elif p.isP(")", k) or p.isP("]", k) or p.isP("}", k):
      dec depth
      if depth == 0: return p.isP("=>", k + 1)
    inc k

proc classExpr(p: var Parser): Node =
  let t = p.advance  # class
  var name = ""
  if p.peek.kind == tkIdent: name = p.advance.text
  result = Node(kind: kClass, s: name, line: t.line, col: t.col, kids: @[nil])
  if p.accept("extends"): result.kids[0] = p.unary
  p.expect "{"
  while not p.accept("}"):
    if p.accept(";"): continue
    let mt = p.peek
    var isStatic = false
    if p.isK("static") and not p.isP("(", 1):
      discard p.advance
      isStatic = true
    var isAsync = false
    if p.isK("async") and not p.isP("(", 1) and not p.isP("=", 1):
      discard p.advance
      isAsync = true
    let mname = p.propName
    if isAsync and not p.isP("("): p.err("'async' must be followed by a method")
    if isAsync and mname == "constructor": p.err("a constructor cannot be async")
    if p.isP("("):
      let fn = p.funcRest(mname, mt, isAsync)
      result.kids.add Node(kind: kMethod, s: mname, flag: isStatic, kids: @[fn], line: mt.line)
    else:
      var init: Node = nil
      if p.accept("="):
        let outer = p.inAsync
        p.inAsync = false
        init = p.expression
        p.inAsync = outer
      result.kids.add Node(kind: kField, s: mname, flag: isStatic, kids: @[init], line: mt.line)
      discard p.accept(";")

proc arguments(p: var Parser): seq[Node] =
  p.expect "("
  while not p.isP(")"):
    if p.accept("..."): result.add p.node(kSpread, @[p.expression])
    else: result.add p.expression
    if not p.accept(","): break
  p.expect ")"

proc primary(p: var Parser): Node =
  p.banned
  let t = p.peek
  if p.looksLikeArrow: return p.arrow
  if p.isK("async"):
    if p.isK("function", 1):
      discard p.advance
      discard p.advance
      var name = ""
      if p.peek.kind == tkIdent: name = p.advance.text
      return p.funcRest(name, t, true)
    if p.looksLikeArrow(1):
      discard p.advance
      return p.arrow(true)
    p.err("'async' must be followed by a function")
  case t.kind
  of tkNum:
    discard p.advance
    result = Node(kind: kNum, n: t.num)
  of tkStr:
    discard p.advance
    result = Node(kind: kStr, s: t.text)
  of tkTemplate:
    discard p.advance
    result = Node(kind: kTemplate)
    for part in t.parts:
      if part.isExpr:
        var sub = Parser(toks: tokenize(part.text, part.line), fnDepth: p.fnDepth, inAsync: p.inAsync)
        result.kids.add sub.expression
        if sub.peek.kind != tkEof: sub.err("unexpected '" & sub.peek.text & "' inside ${}")
      else:
        result.kids.add Node(kind: kStr, s: part.text, line: part.line)
  of tkIdent:
    discard p.advance
    result = Node(kind: kIdent, s: t.text)
  of tkKeyword:
    case t.text
    of "true", "false":
      discard p.advance
      result = Node(kind: kBool, flag: t.text == "true")
    of "null":
      discard p.advance
      result = Node(kind: kNull)
    of "this":
      discard p.advance
      result = Node(kind: kThis)
    of "function":
      discard p.advance
      var name = ""
      if p.peek.kind == tkIdent: name = p.advance.text
      return p.funcRest(name, t)
    of "class": return p.classExpr
    of "super":
      discard p.advance
      if p.isP("("):
        return Node(kind: kSuperCall, kids: p.arguments, line: t.line, col: t.col)
      p.expect "."
      result = Node(kind: kSuperMember, s: p.propName)
    of "from", "as", "of":
      discard p.advance
      result = Node(kind: kIdent, s: t.text)
    of "new":
      discard p.advance
      var callee = p.primary
      while p.accept("."): callee = p.node(kMember, @[callee], p.propName)
      var args = @[callee]
      if p.isP("("): args.add p.arguments
      result = Node(kind: kNew, kids: args)
    else: p.err("unexpected '" & t.text & "'")
  of tkPunct:
    case t.text
    of "(":
      discard p.advance
      result = p.expression
      if p.isP(","): p.err("the comma operator was removed")
      p.expect ")"
      return
    of "[":
      discard p.advance
      result = Node(kind: kArray)
      while not p.isP("]"):
        if p.accept("..."): result.kids.add p.node(kSpread, @[p.expression])
        else: result.kids.add p.expression
        if not p.accept(","): break
      p.expect "]"
    of "{":
      discard p.advance
      result = Node(kind: kObject)
      while not p.isP("}"):
        let kt = p.peek
        if p.accept("..."):
          result.kids.add p.node(kSpread, @[p.expression])
        elif p.accept("["):
          let key = p.expression
          p.expect "]"
          p.expect ":"
          result.kids.add p.node(kComputedProp, @[key, p.expression])
        else:
          var isAsync = false
          if p.isK("async") and not (p.isP("(", 1) or p.isP(":", 1) or p.isP(",", 1) or p.isP("}", 1)):
            discard p.advance
            isAsync = true
          let key = p.propName
          var v: Node
          if isAsync and not p.isP("("): p.err("'async' must be followed by a method")
          if p.accept(":"): v = p.expression
          elif p.isP("("):
            v = p.funcRest(key, kt, isAsync)
            v.n = 1  # object method: has its own 'this'
          elif kt.kind == tkIdent: v = Node(kind: kIdent, s: key, line: kt.line, col: kt.col)
          else: p.err("expected ':' after property name")
          result.kids.add Node(kind: kProp, s: key, kids: @[v], line: kt.line)
        if not p.accept(","): break
      p.expect "}"
    else: p.err("unexpected '" & t.text & "'")
  of tkEof: p.err("unexpected end of file")
  result.line = t.line; result.col = t.col

proc postfix(p: var Parser): Node =
  result = p.primary
  var optional = false
  while true:
    let t = p.peek
    if p.accept("."):
      result = Node(kind: kMember, s: p.propName, kids: @[result]).at(t)
    elif p.accept("?."):
      optional = true
      if p.isP("("):
        result = Node(kind: kCall, flag: true, kids: @[result] & p.arguments).at(t)
      elif p.accept("["):
        let k = p.expression
        p.expect "]"
        result = Node(kind: kIndex, flag: true, kids: @[result, k]).at(t)
      else:
        result = Node(kind: kMember, flag: true, s: p.propName, kids: @[result]).at(t)
    elif p.isP("(") and not t.nl:
      result = Node(kind: kCall, kids: @[result] & p.arguments).at(t)
    elif p.isP("[") and not t.nl:
      discard p.advance
      let k = p.expression
      p.expect "]"
      result = Node(kind: kIndex, kids: @[result, k]).at(t)
    else: break
  if optional: result = Node(kind: kChain, kids: @[result], line: result.line)
  if (p.isP("++") or p.isP("--")) and not p.peek.nl:
    let t = p.advance
    if result.kind notin {kIdent, kMember, kIndex}: synErr("invalid " & t.text & " target", t.line, t.col)
    result = Node(kind: kUpdate, s: t.text, kids: @[result]).at(t)

proc unary(p: var Parser): Node =
  let t = p.peek
  if p.isK("await"):
    if not p.inAsync: p.err("'await' is only allowed in async functions and at the top level of a file")
    discard p.advance
    return Node(kind: kAwait, kids: @[p.unary]).at(t)
  if p.isP("!") or p.isP("-") or p.isP("+") or p.isP("~") or p.isK("typeof"):
    discard p.advance
    return Node(kind: kUnary, s: t.text, kids: @[p.unary]).at(t)
  if p.isP("++") or p.isP("--"):
    discard p.advance
    let target = p.unary
    if target.kind notin {kIdent, kMember, kIndex}: synErr("invalid " & t.text & " target", t.line, t.col)
    return Node(kind: kUpdate, s: t.text, flag: true, kids: @[target]).at(t)
  p.postfix

proc precOf(t: Token): int =
  if t.kind == tkKeyword:
    return if t.text in ["instanceof", "in"]: 8 else: 0
  if t.kind != tkPunct: return 0
  case t.text
  of "??": 1
  of "||": 2
  of "&&": 3
  of "|": 4
  of "^": 5
  of "&": 6
  of "==", "!=", "===", "!==": 7
  of "<", ">", "<=", ">=": 8
  of "<<", ">>": 9
  of "+", "-": 10
  of "*", "/", "%": 11
  of "**": 12
  else: 0

proc binary(p: var Parser, minPrec: int): Node =
  let startTok = p.peek
  result = p.unary
  while true:
    let t = p.peek
    let prec = precOf(t)
    if prec == 0 or prec < minPrec: break
    if t.text == "**" and startTok.kind == tkPunct and startTok.text == "-" and result.kind == kUnary:
      p.err("wrap the base of ** in parentheses")
    discard p.advance
    let rhs = p.binary(if t.text == "**": prec else: prec + 1)
    let kind = if t.text in ["&&", "||", "??"]: kLogical else: kBinary
    var op = t.text
    if op == "===": op = "=="
    if op == "!==": op = "!="
    result = Node(kind: kind, s: op, kids: @[result, rhs]).at(t)

proc expression(p: var Parser): Node =
  if p.looksLikeArrow: return p.arrow
  result = p.binary(1)
  if p.isP("?"):
    let t = p.advance
    let a = p.expression
    p.expect ":"
    let b = p.expression
    return Node(kind: kCond, kids: @[result, a, b]).at(t)
  let t = p.peek
  if t.kind == tkPunct and t.text in ["=", "+=", "-=", "*=", "/=", "%=", "**=", "??=", "&&=",
                                      "||=", "&=", "|=", "^=", "<<=", ">>="]:
    discard p.advance
    var ok = result.kind in {kIdent, kMember, kIndex}
    if t.text == "=" and result.kind == kArray:
      ok = true
      for k in result.kids:
        if k.kind notin {kIdent, kMember, kIndex}: ok = false
    if not ok: synErr("invalid assignment target", t.line, t.col)
    result = Node(kind: kAssign, s: t.text, kids: @[result, p.expression]).at(t)

proc endStmt(p: var Parser) =
  if p.accept(";"): return
  if p.isP("}") or p.peek.kind == tkEof or p.peek.nl: return
  p.err("expected ';' or a new line before '" & p.peek.text & "'")

proc decls(p: var Parser): Node =
  let t = p.advance  # let / const
  result = Node(kind: kDecls, flag: t.text == "const", line: t.line, col: t.col)
  while true:
    let target = p.pattern
    var init: Node = nil
    if p.accept("="): init = p.expression
    elif result.flag or target.kind != kIdent:
      if not (p.isK("of")): p.err("this declaration needs an initial value")
    result.kids.add Node(kind: kDecl, kids: @[target, init], line: target.line)
    if not p.accept(","): break

proc blockStmt(p: var Parser): Node =
  result = p.node(kBlock)
  p.expect "{"
  while not p.accept("}"):
    if p.peek.kind == tkEof: p.err("missing '}'")
    result.kids.add p.statement

proc condition(p: var Parser): Node =
  p.expect "("
  result = p.expression
  p.expect ")"

proc loopStmt(p: var Parser): Node =
  inc p.loopDepth
  result = p.statement
  dec p.loopDepth

proc statement(p: var Parser): Node =
  p.banned
  let t = p.peek
  if p.isP("{"): return p.blockStmt
  if p.accept(";"): return Node(kind: kEmpty, line: t.line)
  if t.kind == tkIdent and p.isP(":", 1): p.err("labels were removed; use a function and 'return'")
  if t.kind == tkKeyword:
    case t.text
    of "let", "const":
      result = p.decls
      for d in result.kids:
        if d.kids[1] == nil and (result.flag or d.kids[0].kind != kIdent):
          synErr("this declaration needs an initial value", t.line, t.col)
      p.endStmt
      return
    of "function", "async":
      if t.text == "async":
        if not p.isK("function", 1):
          result = Node(kind: kExprStmt, kids: @[p.expression], line: t.line, col: t.col)
          p.endStmt
          return
        discard p.advance
      discard p.advance
      let name = p.ident
      let fn = p.funcRest(name, t, t.text == "async")
      return Node(kind: kDecls, flag: true, s: "function", line: t.line, col: t.col,
        kids: @[Node(kind: kDecl, kids: @[Node(kind: kIdent, s: name, line: t.line, col: t.col), fn], line: t.line)])
    of "class":
      let c = p.classExpr
      if c.s.len == 0: synErr("class declaration needs a name", t.line, t.col)
      return Node(kind: kDecls, flag: true, s: "class", line: t.line, col: t.col,
        kids: @[Node(kind: kDecl, kids: @[Node(kind: kIdent, s: c.s, line: t.line, col: t.col), c], line: t.line)])
    of "return":
      discard p.advance
      if p.fnDepth == 0: synErr("'return' outside a function", t.line, t.col)
      result = Node(kind: kReturn, kids: @[nil], line: t.line, col: t.col)
      if not (p.isP(";") or p.isP("}") or p.peek.kind == tkEof):
        if p.peek.nl:
          p.err("ambiguous 'return': put the value on the same line, or write 'return;'")
        result.kids[0] = p.expression
      p.endStmt
      return
    of "if":
      discard p.advance
      result = Node(kind: kIf, line: t.line, col: t.col)
      result.kids.add p.condition
      result.kids.add p.statement
      result.kids.add(if p.accept("else"): p.statement else: nil)
      return
    of "while":
      discard p.advance
      let c = p.condition
      return Node(kind: kWhile, kids: @[c, p.loopStmt], line: t.line)
    of "do":
      discard p.advance
      let body = p.loopStmt
      p.expect "while"
      let c = p.condition
      p.endStmt
      return Node(kind: kDoWhile, kids: @[c, body], line: t.line)
    of "for":
      discard p.advance
      p.expect "("
      var init: Node = nil
      if p.isK("let") or p.isK("const"):
        let isConst = p.peek.text == "const"
        if p.isK("of", 2) or p.isP("[", 1) or p.isP("{", 1):
          discard p.advance
          let target = p.pattern
          if p.isK("in"): p.err("'for...in' was removed; use 'for (const k of Object.keys(o))'")
          p.expect "of"
          let it = p.expression
          p.expect ")"
          return Node(kind: kForOf, flag: isConst, kids: @[target, it, p.loopStmt], line: t.line, col: t.col)
        if p.isK("in", 2): p.err("'for...in' was removed; use 'for (const k of Object.keys(o))'")
        init = p.decls
      elif not p.isP(";"):
        init = Node(kind: kExprStmt, kids: @[p.expression], line: t.line)
      p.expect ";"
      let c = if p.isP(";"): nil else: p.expression
      p.expect ";"
      let u = if p.isP(")"): nil else: p.expression
      if p.isP(","): p.err("the comma operator was removed")
      p.expect ")"
      return Node(kind: kFor, kids: @[init, c, u, p.loopStmt], line: t.line, col: t.col)
    of "break", "continue":
      discard p.advance
      if p.loopDepth == 0 and not (t.text == "break" and p.switchDepth > 0):
        synErr("'" & t.text & "' outside a loop", t.line, t.col)
      p.endStmt
      return Node(kind: (if t.text == "break": kBreak else: kContinue), line: t.line, col: t.col)
    of "throw":
      discard p.advance
      result = Node(kind: kThrow, kids: @[p.expression], line: t.line, col: t.col)
      p.endStmt
      return
    of "try":
      discard p.advance
      result = Node(kind: kTry, kids: @[p.blockStmt, nil, nil, nil], line: t.line)
      if p.accept("catch"):
        if p.accept("("):
          result.kids[1] = p.pattern
          p.expect ")"
        result.kids[2] = p.blockStmt
      if p.accept("finally"): result.kids[3] = p.blockStmt
      if result.kids[2] == nil and result.kids[3] == nil: p.err("'try' needs 'catch' or 'finally'")
      return
    of "switch":
      discard p.advance
      result = Node(kind: kSwitch, kids: @[p.condition], line: t.line)
      p.expect "{"
      inc p.switchDepth
      while not p.accept("}"):
        let c = p.node(kCase, @[p.node(kArray), p.node(kBlock)])
        while true:
          if p.accept("case"):
            c.kids[0].kids.add p.expression
            while p.accept(","): c.kids[0].kids.add p.expression
          elif p.accept("default"): c.flag = true
          else: break
          p.expect ":"
        if c.kids[0].kids.len == 0 and not c.flag: p.err("expected 'case' or 'default'")
        while not (p.isK("case") or p.isK("default") or p.isP("}")):
          if p.peek.kind == tkEof: p.err("missing '}'")
          c.kids[1].kids.add p.statement
        result.kids.add c
      dec p.switchDepth
      return
    of "import":
      discard p.advance
      result = Node(kind: kImport, line: t.line, col: t.col)
      if p.accept("{"):
        while not p.accept("}"):
          let name = p.propName
          let alias = if p.accept("as"): p.ident else: name
          result.kids.add p.node(kImportName, @[p.node(kIdent, s = alias)], name)
          if not p.accept(","):
            p.expect "}"
            break
      else:
        if p.accept("*"): p.expect "as"
        result.flag = true
        result.kids.add p.node(kIdent, s = p.ident)
      p.expect "from"
      if p.peek.kind != tkStr: p.err("expected a module path string")
      result.s = p.advance.text
      p.endStmt
      return
    of "export":
      discard p.advance
      result = Node(kind: kExport, line: t.line, col: t.col)
      if p.accept("{"):
        while not p.accept("}"):
          result.kids.add p.node(kIdent, s = p.ident)
          if not p.accept(","):
            p.expect "}"
            break
        p.endStmt
      else:
        if not (p.isK("const") or p.isK("let") or p.isK("function") or p.isK("class") or p.isK("async")):
          p.err("'export' must be followed by a declaration or { names } (there is no default export)")
        result.s = "decl"
        result.kids.add p.statement
      return
    else: discard
  result = Node(kind: kExprStmt, kids: @[p.expression], line: t.line, col: t.col)
  if p.isP(","): p.err("the comma operator was removed")
  p.endStmt

proc parse*(src: string): seq[Node] =
  var p = Parser(toks: tokenize(src), inAsync: true)
  while p.peek.kind != tkEof:
    result.add p.statement
