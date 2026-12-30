## Tokenizer for OphirScript.
import std/[strutils, unicode]

type
  TokKind* = enum tkNum, tkStr, tkTemplate, tkIdent, tkKeyword, tkPunct, tkEof
  TplPart* = tuple[isExpr: bool, text: string, line: int]
  Token* = object
    kind*: TokKind
    text*: string
    num*: float
    parts*: seq[TplPart]
    line*, col*: int
    nl*: bool            ## a newline precedes this token
  SyntaxErr* = object of CatchableError

const keywords = ["let", "const", "function", "return", "if", "else", "while", "do", "for",
  "of", "in", "break", "continue", "new", "class", "extends", "super", "this", "static",
  "null", "true", "false", "typeof", "instanceof", "throw", "try", "catch", "finally",
  "switch", "case", "default", "import", "export", "from", "as",
  # reserved: rejected by the parser with an explanation
  "var", "delete", "void", "with", "eval", "arguments", "undefined", "async", "await", "yield"]

const puncts = ["...", "===", "!==", "**=", "??=", "&&=", "||=", "<<=", ">>=",
  "=>", "==", "!=", "<=", ">=", "&&", "||", "??", "?.", "++", "--", "+=", "-=", "*=", "/=",
  "%=", "**", "<<", ">>", "&=", "|=", "^=",
  "{", "}", "(", ")", "[", "]", ";", ",", "<", ">", "+", "-", "*", "/", "%", "&", "|", "^",
  "!", "~", "?", ":", "=", "."]

proc synErr*(msg: string, line, col: int) {.noreturn.} =
  raise newException(SyntaxErr, $line & ":" & $col & ": SyntaxError: " & msg)

proc tokenize*(src: string, startLine = 1): seq[Token] =
  var i = 0
  var line = startLine
  var lineStart = 0
  var nl = false
  template col: int = i - lineStart + 1
  template peek(k: int): char = (if i + k < src.len: src[i + k] else: '\0')

  proc readEscape(res: var string) =
    inc i  # backslash
    if i >= src.len: synErr("unterminated escape", line, col)
    let c = src[i]
    inc i
    case c
    of 'n': res.add '\n'
    of 't': res.add '\t'
    of 'r': res.add '\r'
    of '0': res.add '\0'
    of '\\', '"', '\'', '`', '$': res.add c
    of 'u':
      var hex = ""
      if peek(0) == '{':
        inc i
        while i < src.len and src[i] != '}': (hex.add src[i]; inc i)
        inc i
      else:
        hex = src[i ..< min(i + 4, src.len)]
        i += 4
      try: res.add $Rune(parseHexInt(hex))
      except ValueError: synErr("bad unicode escape", line, col)
    else: synErr("unknown escape \\" & c, line, col)

  while i < src.len:
    let c = src[i]
    if c == '\n':
      inc i; inc line; lineStart = i; nl = true
    elif c in {' ', '\t', '\r'}: inc i
    elif c == '#' and i == 0 and peek(1) == '!':
      while i < src.len and src[i] != '\n': inc i
    elif c == '/' and peek(1) == '/':
      while i < src.len and src[i] != '\n': inc i
    elif c == '/' and peek(1) == '*':
      i += 2
      while i < src.len and not (src[i] == '*' and peek(1) == '/'):
        if src[i] == '\n': (inc line; lineStart = i + 1; nl = true)
        inc i
      if i >= src.len: synErr("unterminated comment", line, col)
      i += 2
    else:
      var t = Token(line: line, col: col, nl: nl)
      nl = false
      if c in Digits:
        t.kind = tkNum
        var s = ""
        if c == '0' and peek(1) in {'x', 'X', 'b', 'B', 'o', 'O'}:
          let base = peek(1).toLowerAscii
          i += 2
          while i < src.len and src[i] in HexDigits + {'_'}: (if src[i] != '_': s.add src[i]); inc i
          try:
            t.num = float(if base == 'x': parseHexInt(s) elif base == 'b': parseBinInt(s) else: parseOctInt(s))
          except ValueError: synErr("bad number literal", line, col)
        else:
          if c == '0' and peek(1) in Digits:
            synErr("leading zeros are not allowed (use 0o for octal)", line, col)
          while i < src.len and src[i] in Digits + {'_'}: (if src[i] != '_': s.add src[i]); inc i
          if peek(0) == '.' and peek(1) in Digits:
            s.add '.'; inc i
            while i < src.len and src[i] in Digits: (s.add src[i]; inc i)
          if peek(0) in {'e', 'E'}:
            s.add 'e'; inc i
            if peek(0) in {'+', '-'}: (s.add src[i]; inc i)
            while i < src.len and src[i] in Digits: (s.add src[i]; inc i)
          try: t.num = parseFloat(s)
          except ValueError: synErr("bad number literal", line, col)
        if peek(0) in IdentStartChars: synErr("identifier starts right after a number", line, col)
      elif c in IdentStartChars + {'$'} or c.ord >= 128:
        var s = ""
        while i < src.len and (src[i] in IdentChars + {'$'} or src[i].ord >= 128): (s.add src[i]; inc i)
        t.text = s
        t.kind = if s in keywords: tkKeyword else: tkIdent
      elif c == '"' or c == '\'':
        t.kind = tkStr
        inc i
        while true:
          if i >= src.len or src[i] == '\n': synErr("unterminated string", t.line, t.col)
          if src[i] == c: (inc i; break)
          if src[i] == '\\': readEscape(t.text)
          else: (t.text.add src[i]; inc i)
      elif c == '`':
        t.kind = tkTemplate
        inc i
        var lit = ""
        while true:
          if i >= src.len: synErr("unterminated template literal", t.line, t.col)
          if src[i] == '`': (inc i; break)
          if src[i] == '\\': readEscape(lit)
          elif src[i] == '$' and peek(1) == '{':
            t.parts.add((false, lit, line)); lit = ""
            i += 2
            var depth = 1
            var expr = ""
            var quote = '\0'
            let exprLine = line
            while i < src.len:
              let d = src[i]
              if quote != '\0':
                if d == '\\': (expr.add d; inc i)
                elif d == quote: quote = '\0'
              elif d in {'"', '\'', '`'}: quote = d
              elif d == '{': inc depth
              elif d == '}':
                dec depth
                if depth == 0: break
              if d == '\n': (inc line; lineStart = i + 1)
              if i < src.len: expr.add src[i]
              inc i
            if i >= src.len: synErr("unterminated ${", exprLine, 1)
            inc i
            t.parts.add((true, expr, exprLine))
          else:
            if src[i] == '\n': (inc line; lineStart = i + 1)
            lit.add src[i]; inc i
        t.parts.add((false, lit, line))
      else:
        var found = false
        for p in puncts:
          if src.continuesWith(p, i):
            if p == "?." and peek(2) in Digits: continue
            t.kind = tkPunct; t.text = p; i += p.len; found = true
            break
        if not found: synErr("unexpected character '" & c & "'", line, col)
      result.add t
  result.add Token(kind: tkEof, text: "end of file", line: line, col: col, nl: true)
