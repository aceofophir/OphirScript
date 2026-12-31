## Byte-level access to strings. Strings hold raw bytes; `.length`, `[i]` and `slice`
## work on characters, so binary protocols use these functions instead.
import std/[strutils, tables]
import value, builtins

proc str(a: seq[Value], i: int): string = wantStr(a.arg(i), "data")

proc range(data: string, a: seq[Value], at: int, width: int): int =
  result = wantInt(a.arg(at), "offset")
  if result < 0 or width < 0 or result > data.len - width:
    rangeErr("byte range " & $result & "+" & $width & " is outside 0.." & $data.len)

proc bytesModule*(): Value =
  let m = namespace()
  m.fn "length", proc(a: seq[Value]): Value = newNum(str(a, 0).len)
  m.fn "at", proc(a: seq[Value]): Value =
    let d = str(a, 0)
    newNum(ord(d[range(d, a, 1, 1)]))
  m.fn "slice", proc(a: seq[Value]): Value =
    ## slice(data, start, end?) with byte offsets
    let d = str(a, 0)
    let first = wantInt(a.arg(1), "start")
    let last = if a.arg(2) == Null: d.len else: wantInt(a[2], "end")
    if first < 0 or last < first or last > d.len:
      rangeErr("byte range " & $first & ".." & $last & " is outside 0.." & $d.len)
    newStr(d[first ..< last])
  m.fn "indexOf", proc(a: seq[Value]): Value =
    let d = str(a, 0)
    let start = if a.arg(2) == Null: 0 else: wantInt(a[2], "start")
    if start < 0 or start > d.len: rangeErr("start is outside the data")
    newNum(d.find(str(a, 1), start))
  m.fn "fromArray", proc(a: seq[Value]): Value =
    let items = wantArr(a.arg(0), "bytes").arr
    var r = newString(items.len)
    for i, x in items:
      let n = wantInt(x, "byte")
      if n < 0 or n > 255: rangeErr("byte must be 0..255")
      r[i] = char(n)
    newStr(r)
  m.fn "toHex", proc(a: seq[Value]): Value = newStr(toHex(str(a, 0)).toLowerAscii)
  m.fn "fromHex", proc(a: seq[Value]): Value =
    try: newStr(parseHexStr(str(a, 0)))
    except ValueError: fail("SyntaxError", "invalid hexadecimal")
  m.fn "xor", proc(a: seq[Value]): Value =
    var x = str(a, 0)
    let y = str(a, 1)
    if x.len != y.len: rangeErr("xor needs equal lengths")
    for i in 0 ..< x.len: x[i] = char(ord(x[i]) xor ord(y[i]))
    newStr(x)
  m.fn "readInt", proc(a: seq[Value]): Value =
    ## readInt(data, offset, width 1..8, signed, littleEndian)
    ## returns a number, or a decimal string when a number cannot hold it exactly
    let d = str(a, 0)
    let width = wantInt(a.arg(2), "width")
    if width < 1 or width > 8: rangeErr("width must be 1..8")
    let at = range(d, a, 1, width)
    let signed = a.arg(3) == True
    let little = a.arg(4) == True
    var u = 0'u64
    for i in 0 ..< width:
      u = (u shl 8) or uint64(ord(d[at + (if little: width - 1 - i else: i)]))
    if signed:
      if width < 8 and (u and (1'u64 shl (width * 8 - 1))) != 0:
        u = u or (high(uint64) shl (width * 8))
      let v = cast[int64](u)
      if abs(float(v)) <= maxSafe: newNum(float(v)) else: newStr($v)
    else:
      if u <= uint64(maxSafe): newNum(float(u)) else: newStr($u)
  m.fn "packInt", proc(a: seq[Value]): Value =
    ## packInt(number or decimal string, width 1..8, littleEndian), two's complement
    let v = a.arg(0)
    var u: uint64
    if v.kind == vkStr:
      try:
        u = if v.str.startsWith("-"): cast[uint64](parseBiggestInt(v.str)) else: parseBiggestUInt(v.str)
      except ValueError: rangeErr("not a 64-bit integer: " & v.str)
    else: u = cast[uint64](int64(wantInt(v, "value")))
    let width = wantInt(a.arg(1), "width")
    if width < 1 or width > 8: rangeErr("width must be 1..8")
    let little = a.arg(2) == True
    var r = newString(width)
    for i in 0 ..< width:
      r[if little: i else: width - 1 - i] = char((u shr (8 * i)) and 0xff)
    newStr(r)
  m.fn "readFloat", proc(a: seq[Value]): Value =
    ## readFloat(data, offset, width 4 or 8) little-endian IEEE 754
    let d = str(a, 0)
    let width = wantInt(a.arg(2), "width")
    if width != 4 and width != 8: rangeErr("width must be 4 or 8")
    let at = range(d, a, 1, width)
    var u = 0'u64
    for i in countdown(width - 1, 0): u = (u shl 8) or uint64(ord(d[at + i]))
    var n = if width == 4: float(cast[float32](uint32(u))) else: cast[float64](u)
    # the shortest decimal that gives the same float32: 1.1, not 1.100000023841858
    if width == 4 and n == n and abs(n) != Inf: n = parseFloat($cast[float32](uint32(u)))
    if n != n or n == Inf or n == -Inf: newStr($n) else: newNum(n)
  m.fn "packDouble", proc(a: seq[Value]): Value =
    let u = cast[uint64](wantNum(a.arg(0)))
    var r = newString(8)
    for i in 0 ..< 8: r[i] = char((u shr (8 * i)) and 0xff)
    newStr(r)
  m
