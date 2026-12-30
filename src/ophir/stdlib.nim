## Node-style native modules and the event loop.
import std/[tables, os, osproc, streams, strutils, times, monotimes, net, nativesockets,
            base64, uri, cpuinfo, posix]
import value, builtins, ffi, async

type
  Server = ref object
    sock: Socket
    handler: Value
    open: bool

var scriptArgs*: seq[string]

# ---- http server ---------------------------------------------------------------------
const maxBody = 10 * 1024 * 1024

proc reason(code: int): string =
  case code
  of 200: "OK"
  of 201: "Created"
  of 204: "No Content"
  of 301: "Moved Permanently"
  of 302: "Found"
  of 400: "Bad Request"
  of 401: "Unauthorized"
  of 403: "Forbidden"
  of 404: "Not Found"
  of 405: "Method Not Allowed"
  of 413: "Payload Too Large"
  of 500: "Internal Server Error"
  else: "Status"

proc respond(client: Socket, status: int, headers: seq[(string, string)], body: string) =
  var head = "HTTP/1.1 " & $status & " " & reason(status) & "\r\n"
  var hasType = false
  for (k, v) in headers:
    if k.contains({'\r', '\n', ':'}) or v.contains({'\r', '\n'}):
      typeErr("invalid characters in response header '" & k.escape & "'")
    if k.toLowerAscii == "content-type": hasType = true
    if k.toLowerAscii notin ["content-length", "connection"]: head.add k & ": " & v & "\r\n"
  if not hasType: head.add "Content-Type: text/plain; charset=utf-8\r\n"
  head.add "Content-Length: " & $body.len & "\r\nConnection: close\r\n\r\n"
  client.send(head & body)

proc sendError(client: Socket, err: Value) =
  stderr.writeLine "Error in request handler: " & display(err)
  try: respond(client, 500, @[], "Internal Server Error")
  except OSError: discard

proc sendResult(client: Socket, res: Value) =
  var status = 200
  var outHeaders: seq[(string, string)]
  var outBody = ""
  var failure: Value = nil
  try:
    case res.kind
    of vkStr: outBody = res.str
    of vkNull: status = 204
    of vkObject:
      if "status" in res.props: status = wantInt(res.props["status"], "status")
      if "headers" in res.props:
        if res.props["headers"].kind != vkObject: typeErr("response headers must be an object")
        for k, v in res.props["headers"].props: outHeaders.add((k, display(v)))
      if "body" in res.props:
        let b = res.props["body"]
        outBody = if b.kind == vkStr: b.str else: jsonStringify(b)
        if b.kind != vkStr: outHeaders.add(("Content-Type", "application/json"))
    else: typeErr("request handler must return a string, object or null")
    respond(client, status, outHeaders, outBody)
  except OphirError as e: failure = e.value
  except OSError: discard
  if failure != nil: sendError(client, failure)

proc handleClient(server: Server, client: Socket) =
  var deferred = false
  try:
    var line = client.recvLine(timeout = 5000, maxLength = 8192)
    let parts = line.split(' ')
    if parts.len != 3:
      respond(client, 400, @[], "Bad Request")
      return
    let headers = newObj()
    var count = 0
    while true:
      line = client.recvLine(timeout = 5000, maxLength = 8192)
      if line == "\r\L" or line == "": break
      inc count
      if count > 100:
        respond(client, 400, @[], "Too many headers")
        return
      let i = line.find(':')
      if i > 0: headers.props[line[0 ..< i].toLowerAscii] = newStr(line[i + 1 .. ^1].strip)
    var body = ""
    if "content-length" in headers.props:
      let n = try: parseInt(headers.props["content-length"].str) except ValueError: -1
      if n < 0 or n > maxBody:
        respond(client, 413, @[], "Payload Too Large")
        return
      if n > 0: body = client.recv(n, timeout = 5000)
    let target = parts[1]
    let q = target.find('?')
    let query = newObj()
    if q >= 0:
      for (k, v) in decodeQuery(target[q + 1 .. ^1]): query.props[k] = newStr(v)
    let req = newObj({"method": newStr(parts[0]), "url": newStr(target),
      "path": newStr(if q >= 0: target[0 ..< q] else: target), "query": query,
      "headers": headers, "body": newStr(body)})
    var res: Value = nil
    var failure: Value = nil
    try: res = callFn(server.handler, req)
    except OphirError as e: failure = e.value
    if failure != nil: sendError(client, failure)
    elif res.kind == vkPromise:
      let p = res.prom
      deferred = true        # other requests are served while this one waits
      whenSettled(p, proc() =
        if p.state == pRejected: sendError(client, p.result)
        else: sendResult(client, p.result)
        client.close())
    else: sendResult(client, res)
  except OSError, TimeoutError:
    discard   # client went away or was too slow
  finally:
    if not deferred: client.close()

proc serverSource(server: Server): Source =
  Source(
    active: proc(): bool = server.open,
    step: proc(waitMs: int) =
      if not server.open: return
      var fds = @[server.sock.getFd]
      if selectRead(fds, waitMs) > 0:
        var client: Socket
        server.sock.accept(client)
        handleClient(server, client))

# ---- helpers ----------------------------------------------------------------------------
proc s0(a: seq[Value], i = 0, what = "argument"): string = wantStr(a.arg(i), what)

template io(body: untyped): untyped =
  ## turn Nim I/O exceptions into OphirScript IOError
  try: body
  except OSError as e: fail("IOError", e.msg.splitLines[0])
  except IOError as e: fail("IOError", e.msg)

proc optField(o: Value, key: string): Value =
  if o.kind == vkObject: o.props.getOrDefault(key, Null) else: Null

proc strArr(xs: openArray[string]): Value =
  var r: seq[Value]
  for x in xs: r.add newStr(x)
  newArr(r)

# ---- modules --------------------------------------------------------------------------------
proc fsModule(): Value =
  let m = namespace()
  m.fn "readFile", proc(a: seq[Value]): Value = io(newStr(readFile(s0(a, 0, "path"))))
  m.fn "writeFile", proc(a: seq[Value]): Value =
    io(writeFile(s0(a, 0, "path"), s0(a, 1, "data")))
    Null
  m.fn "appendFile", proc(a: seq[Value]): Value =
    io:
      let f = open(s0(a, 0, "path"), fmAppend)
      defer: f.close()
      f.write(s0(a, 1, "data"))
    Null
  m.fn "exists", proc(a: seq[Value]): Value = newBool(fileExists(s0(a)) or dirExists(s0(a)))
  m.fn "mkdir", proc(a: seq[Value]): Value =
    io(createDir(s0(a)))    # creates parents too
    Null
  m.fn "readdir", proc(a: seq[Value]): Value =
    let dir = s0(a)
    if not dirExists(dir): fail("IOError", "not a directory: " & dir)
    var r: seq[string]
    io:
      for _, p in walkDir(dir, relative = true): r.add p
    var v = strArr(r)
    v.callMethod("sort", @[])
  m.fn "unlink", proc(a: seq[Value]): Value =
    if not fileExists(s0(a)): fail("IOError", "no such file: " & s0(a))
    io(removeFile(s0(a)))
    Null
  m.fn "rmdir", proc(a: seq[Value]): Value =
    ## only removes a directory recursively when { recursive: true }
    let dir = s0(a)
    if not dirExists(dir): fail("IOError", "not a directory: " & dir)
    let recursive = a.arg(1).optField("recursive") == True
    if not recursive:
      for _ in walkDir(dir): fail("IOError", "directory not empty: " & dir)
    io(removeDir(dir))
    Null
  m.fn "copyFile", proc(a: seq[Value]): Value =
    io(copyFile(s0(a), s0(a, 1)))
    Null
  m.fn "rename", proc(a: seq[Value]): Value =
    io(moveFile(s0(a), s0(a, 1)))
    Null
  m.fn "stat", proc(a: seq[Value]): Value =
    io:
      let i = getFileInfo(s0(a))
      return newObj({"size": newNum(int(i.size)), "isFile": newBool(i.kind == pcFile),
        "isDirectory": newBool(i.kind == pcDir),
        "mtime": newNum(float(i.lastWriteTime.toUnix) * 1000)})
  m

proc pathModule(): Value =
  let m = namespace()
  m.props["sep"] = newStr($DirSep)
  proc clean(p: string): string =
    result = p
    normalizePath(result)
    if result.len == 0: result = "."
  proc joinAll(a: seq[Value]): string =
    for i in 0 ..< a.len:
      let part = s0(a, i, "path segment")
      if part.len > 0: result = if result.len == 0: part else: result & "/" & part
  m.fn "join", proc(a: seq[Value]): Value = newStr(clean(joinAll(a)))
  m.fn "resolve", proc(a: seq[Value]): Value =
    var r = getCurrentDir()
    for i in 0 ..< a.len:
      let part = s0(a, i, "path segment")
      if part.isAbsolute: r = part
      elif part.len > 0: r = r / part
    newStr(clean(r))
  m.fn "normalize", proc(a: seq[Value]): Value = newStr(clean(s0(a)))
  m.fn "dirname", proc(a: seq[Value]): Value =
    let d = parentDir(s0(a))
    newStr(if d.len == 0: "." else: d)
  m.fn "basename", proc(a: seq[Value]): Value =
    var b = extractFilename(s0(a))
    if a.len > 1:
      let ext = s0(a, 1)
      if b.endsWith(ext) and b.len > ext.len: b.setLen(b.len - ext.len)
    newStr(b)
  m.fn "extname", proc(a: seq[Value]): Value = newStr(splitFile(s0(a)).ext)
  m.fn "relative", proc(a: seq[Value]): Value =
    newStr(relativePath(absolutePath(s0(a, 1)), absolutePath(s0(a))))
  m.fn "isAbsolute", proc(a: seq[Value]): Value = newBool(isAbsolute(s0(a)))
  m

proc osModule(): Value =
  let m = namespace()
  m.props["EOL"] = newStr(when defined(windows): "\r\n" else: "\n")
  m.fn "platform", proc(a: seq[Value]): Value = newStr(hostOS)
  m.fn "arch", proc(a: seq[Value]): Value = newStr(hostCPU)
  m.fn "cpuCount", proc(a: seq[Value]): Value = newNum(cpuinfo.countProcessors())
  m.fn "homedir", proc(a: seq[Value]): Value = newStr(getHomeDir())
  m.fn "tmpdir", proc(a: seq[Value]): Value = newStr(getTempDir())
  m.fn "hostname", proc(a: seq[Value]): Value = newStr(getHostname())
  m

proc processObject*(): Value =
  let m = namespace()
  m.props["argv"] = strArr(scriptArgs)
  m.props["argv"].frozen = true
  let env = newObj()
  for k, v in envPairs(): env.props[k] = newStr(v)
  env.frozen = true
  m.props["env"] = env
  m.fn "cwd", proc(a: seq[Value]): Value = newStr(getCurrentDir())
  m.fn "exit", proc(a: seq[Value]): Value =
    var e = newException(ExitSignal, "exit")
    e.code = if a.len > 0: wantInt(a[0], "exit code") else: 0
    raise e
  m.fn "write", proc(a: seq[Value]): Value =
    stdout.write display(a.arg(0))
    flushFile stdout
    Null
  m.fn "readLine", proc(a: seq[Value]): Value =
    if a.len > 0:
      stdout.write display(a[0])
      flushFile stdout
    var line: string
    if stdin.readLine(line): newStr(line) else: Null
  m.fn "uptime", proc(a: seq[Value]): Value = newNum(cpuTime())
  m

proc spawn(cmd: string, args: seq[string]): Value =
  var p: Process
  io: p = startProcess(cmd, args = args, options = {poStdErrToStdOut, poUsePath})
  let fd = cint(p.outputHandle)
  discard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) or O_NONBLOCK)
  result = newPromise()
  let promise = result.prom
  var output = ""
  var finished = false
  proc readAvailable() =
    var buf: array[4096, char]
    while output.len < 50 * 1024 * 1024:
      let n = posix.read(fd, addr buf[0], buf.len)
      if n <= 0: break
      let at = output.len
      output.setLen(at + n)
      copyMem(addr output[at], addr buf[0], n)
  sources.add Source(
    active: proc(): bool = not finished,
    step: proc(waitMs: int) =
      if finished: return
      readAvailable()
      if p.running:
        if waitMs > 0: sleep(min(waitMs, 5))
      else:
        readAvailable()
        finished = true
        let code = p.waitForExit()
        p.close()
        resolve(promise, newObj({"status": newNum(code), "output": newStr(output)})))

proc childModule(): Value =
  let m = namespace()
  proc run(cmd: string, args: seq[string], shell: bool): Value =
    io:
      let opts = if shell: {poEvalCommand, poStdErrToStdOut, poUsePath}
                 else: {poStdErrToStdOut, poUsePath}
      let p = startProcess(cmd, args = args, options = opts)
      defer: p.close()
      let output = p.outputStream.readAll()
      let code = p.waitForExit()
      return newObj({"status": newNum(code), "output": newStr(output)})
  m.fn "execFile", proc(a: seq[Value]): Value =
    var args: seq[string]
    if a.len > 1:
      for x in wantArr(a[1], "args").arr: args.add wantStr(x, "process argument")
    run(s0(a, 0, "command"), args, false)
  m.fn "exec", proc(a: seq[Value]): Value = run(s0(a, 0, "command"), @[], true)
  m.fn "execFileAsync", proc(a: seq[Value]): Value =
    var args: seq[string]
    if a.len > 1:
      for x in wantArr(a[1], "args").arr: args.add wantStr(x, "process argument")
    spawn(s0(a, 0, "command"), args)
  m

proc toHexLower(bytes: openArray[uint8]): string =
  for b in bytes: result.add toHex(int(b), 2).toLowerAscii

proc randomBytes(n: int): seq[uint8] =
  if n < 0 or n > 65536: rangeErr("random byte count must be 0..65536")
  result = newSeq[uint8](n)
  if n > 0 and libcrypto().random(addr result[0], cint(n)) != 1: fail("Error", "random generator failed")

proc cryptoModule(): Value =
  let m = namespace()
  proc kind(name: string): pointer =
    result = libcrypto().byName(name.cstring)
    if result == nil: typeErr("unknown hash algorithm '" & name & "'")
  m.fn "hash", proc(a: seq[Value]): Value =
    let alg = kind(s0(a, 0, "algorithm"))
    let data = s0(a, 1, "data")
    var md: array[64, uint8]
    var n: cuint
    if libcrypto().digest(data.cstring, csize_t(data.len), addr md[0], addr n, alg, nil) != 1:
      fail("Error", "hashing failed")
    newStr(toHexLower(md.toOpenArray(0, int(n) - 1)))
  m.fn "hmac", proc(a: seq[Value]): Value =
    let alg = kind(s0(a, 0, "algorithm"))
    let key = s0(a, 1, "key")
    let data = s0(a, 2, "data")
    var md: array[64, uint8]
    var n: cuint
    if libcrypto().hmac(alg, key.cstring, cint(key.len), data.cstring, csize_t(data.len), addr md[0], addr n) == nil:
      fail("Error", "hmac failed")
    newStr(toHexLower(md.toOpenArray(0, int(n) - 1)))
  m.fn "randomHex", proc(a: seq[Value]): Value = newStr(toHexLower(randomBytes(wantInt(a.arg(0)))))
  m.fn "randomUUID", proc(a: seq[Value]): Value =
    var b = randomBytes(16)
    b[6] = (b[6] and 0x0f) or 0x40
    b[8] = (b[8] and 0x3f) or 0x80
    let h = toHexLower(b)
    newStr(h[0..7] & "-" & h[8..11] & "-" & h[12..15] & "-" & h[16..19] & "-" & h[20..31])
  m.fn "timingSafeEqual", proc(a: seq[Value]): Value =
    let x = s0(a, 0)
    let y = s0(a, 1)
    if x.len != y.len: return False
    var diff = 0
    for i in 0 ..< x.len: diff = diff or (ord(x[i]) xor ord(y[i]))
    newBool(diff == 0)
  m.fn "base64Encode", proc(a: seq[Value]): Value = newStr(encode(s0(a)))
  m.fn "base64Decode", proc(a: seq[Value]): Value =
    try: newStr(decode(s0(a)))
    except ValueError: fail("SyntaxError", "invalid base64")
  m

proc regexModule(): Value =
  let m = namespace()
  proc run(a: seq[Value], subjectAt: int, all: bool): seq[(int, int, Value)] =
    ## returns (byteStart, byteEnd, matchObject)
    let pattern = s0(a, 0, "pattern")
    let subject = s0(a, subjectAt, "subject")
    var opts = 0x00080000'u32                     # UTF
    let flagsAt = subjectAt + 1
    if a.len > flagsAt:
      for f in s0(a, flagsAt, "flags"):
        case f
        of 'i': opts = opts or 0x8'u32
        of 'm': opts = opts or 0x400'u32
        of 's': opts = opts or 0x20'u32
        else: typeErr("unknown regex flag '" & f & "' (use i, m, s)")
    var errCode: cint
    var errAt: csize_t
    let api = pcre()
    let code = api.compile(pattern.cstring, csize_t(pattern.len), opts, addr errCode, addr errAt, nil)
    if code == nil: fail("SyntaxError", "invalid regular expression at offset " & $errAt)
    let md = api.matchData(code, nil)
    defer:
      api.dataFree(md)
      api.codeFree(code)
    var pos = 0
    while pos <= subject.len:
      let rc = api.exec(code, subject.cstring, csize_t(subject.len), csize_t(pos), 0, md, nil)
      if rc == -1: break
      if rc < 0: fail("Error", "regular expression matching failed (code " & $rc & ")")
      let ov = api.ovector(md)
      let start = int(ov[0])
      let stop = int(ov[1])
      var groups: seq[Value]
      for g in 1 ..< int(api.ovectorCount(md)):
        if ov[2 * g] == high(csize_t): groups.add Null
        else: groups.add newStr(subject[int(ov[2 * g]) ..< int(ov[2 * g + 1])])
      result.add((start, stop, newObj({"match": newStr(subject[start ..< stop]),
                                      "groups": newArr(groups)})))
      if not all: break
      if stop > start: pos = stop
      else:
        pos = stop + 1
        while pos < subject.len and (ord(subject[pos]) and 0xC0) == 0x80: inc pos
  m.fn "test", proc(a: seq[Value]): Value = newBool(run(a, 1, false).len > 0)
  m.fn "match", proc(a: seq[Value]): Value =
    let r = run(a, 1, false)
    if r.len == 0: Null else: r[0][2]
  m.fn "matchAll", proc(a: seq[Value]): Value =
    var r: seq[Value]
    for x in run(a, 1, true): r.add x[2]
    newArr(r)
  m.fn "replace", proc(a: seq[Value]): Value =
    ## replace(pattern, subject, replacement, flags?): every match; $0..$9 are groups
    let subject = s0(a, 1, "subject")
    let rep = s0(a, 2, "replacement")
    var rest = @[a[0], a[1]]
    if a.len > 3: rest.add a[3]
    var output = ""
    var last = 0
    for (start, stop, mo) in run(rest, 1, true):
      output.add subject[last ..< start]
      var i = 0
      while i < rep.len:
        if rep[i] == '$' and i + 1 < rep.len and rep[i + 1] in {'0'..'9', '$'}:
          if rep[i + 1] == '$': output.add '$'
          else:
            let g = ord(rep[i + 1]) - ord('0')
            let groups = mo.props["groups"].arr
            if g == 0: output.add mo.props["match"].str
            elif g <= groups.len and groups[g - 1] != Null: output.add groups[g - 1].str
          i += 2
        else:
          output.add rep[i]
          inc i
      last = stop
    output.add subject[last .. ^1]
    newStr(output)
  m

proc urlModule(): Value =
  let m = namespace()
  m.fn "parse", proc(a: seq[Value]): Value =
    let u = parseUri(s0(a, 0, "url"))
    let q = newObj()
    for (k, v) in decodeQuery(u.query): q.props[k] = newStr(v)
    newObj({"protocol": newStr(u.scheme), "hostname": newStr(u.hostname), "port": newStr(u.port),
            "pathname": newStr(u.path), "search": newStr(u.query), "query": q, "hash": newStr(u.anchor)})
  m.fn "encode", proc(a: seq[Value]): Value = newStr(encodeUrl(s0(a), usePlus = false))
  m.fn "decode", proc(a: seq[Value]): Value = newStr(decodeUrl(s0(a), decodePlus = false))
  m

proc querystringModule(): Value =
  let m = namespace()
  m.fn "parse", proc(a: seq[Value]): Value =
    let q = newObj()
    for (k, v) in decodeQuery(s0(a)): q.props[k] = newStr(v)
    q
  m.fn "stringify", proc(a: seq[Value]): Value =
    let o = a.arg(0)
    if o.kind != vkObject: typeErr("querystring.stringify needs an object")
    var parts: seq[string]
    for k, v in o.props: parts.add encodeUrl(k) & "=" & encodeUrl(display(v))
    newStr(parts.join("&"))
  m

proc collect(data: cstring, size, n: csize_t, into: ptr string): csize_t {.cdecl.} =
  let total = int(size * n)
  if into[].len + total > 50 * 1024 * 1024: return 0     # abort oversized responses
  if total > 0:
    let at = into[].len
    into[].setLen(at + total)
    copyMem(addr into[][at], data, total)
  csize_t(total)

type Transfer = ref object
  easy, list: pointer
  url, verb, sendBody, outBody, outHead: string
  promise: Promise

var
  multi: pointer
  transfers: Table[pointer, Transfer]
  multiSource: Source

proc finish(t: Transfer, rc: cint) =
  let api = curl()
  if rc != 0:
    reject(t.promise, makeError("IOError", "request failed: " & $api.strerror(rc)))
  else:
    var status: clong
    discard api.getinfo(t.easy, 0x200002, addr status)
    let rh = newObj()
    for line in t.outHead.splitLines:
      if line.startsWith("HTTP/"): rh.props.clear()      # keep only the final response
      let i = line.find(':')
      if i > 0: rh.props[line[0 ..< i].toLowerAscii] = newStr(line[i + 1 .. ^1].strip)
    resolve(t.promise, newObj({"status": newNum(int(status)), "headers": rh, "body": newStr(t.outBody)}))
  discard api.multiRemove(multi, t.easy)
  api.cleanup(t.easy)
  if t.list != nil: api.freeAll(t.list)

proc pump(waitMs: int) =
  let api = curl()
  var running, numfds, left: cint
  discard api.multiPerform(multi, addr running)
  if running > 0 and waitMs > 0:
    discard api.multiPoll(multi, nil, 0, cint(waitMs), addr numfds)
    discard api.multiPerform(multi, addr running)
  while true:
    let msg = api.multiInfo(multi, addr left)
    if msg == nil: break
    if msg.msg == 1 and msg.easy in transfers:
      let t = transfers[msg.easy]
      let rc = msg.result
      transfers.del(msg.easy)
      finish(t, rc)

proc httpRequest(url, verb, body: string, headers: seq[string], timeoutMs: int): Value =
  let api = curl()
  if multi == nil: multi = api.multiInit()
  let h = api.init()
  if h == nil or multi == nil: fail("IOError", "cannot initialise libcurl")
  let t = Transfer(easy: h, url: url, verb: verb, sendBody: body)
  result = newPromise()
  t.promise = result.prom
  discard api.setopt(h, 10002, t.url.cstring)
  discard api.setopt(h, 10318, "http,https".cstring)     # PROTOCOLS_STR
  discard api.setopt(h, 10319, "http,https".cstring)     # REDIR_PROTOCOLS_STR
  discard api.setopt(h, 20011, collect)
  discard api.setopt(h, 10001, addr t.outBody)
  discard api.setopt(h, 20079, collect)
  discard api.setopt(h, 10029, addr t.outHead)
  discard api.setopt(h, 52, clong(1))                    # follow redirects
  discard api.setopt(h, 68, clong(10))
  discard api.setopt(h, 155, clong(timeoutMs))
  discard api.setopt(h, 99, clong(1))
  if t.verb == "HEAD": discard api.setopt(h, 44, clong(1))
  else: discard api.setopt(h, 10036, t.verb.cstring)
  if t.sendBody.len > 0:
    discard api.setopt(h, 60, clong(t.sendBody.len))
    discard api.setopt(h, 10015, t.sendBody.cstring)
  for line in headers: t.list = api.append(t.list, line.cstring)
  if t.list != nil: discard api.setopt(h, 10023, t.list)
  transfers[h] = t
  discard api.multiAdd(multi, h)
  if multiSource == nil or multiSource notin sources:
    multiSource = Source(active: proc(): bool = transfers.len > 0, step: pump)
    sources.add multiSource

proc httpModule(): Value =
  let m = namespace()
  proc request(opts: Value): Value =
    if opts.kind != vkObject: typeErr("http.request needs an options object")
    let url = wantStr(opts.optField("url"), "url")
    var verb = "GET"
    var body = ""
    var headers: seq[string]
    var timeout = 30_000
    if opts.optField("method") != Null: verb = wantStr(opts.optField("method"), "method").toUpperAscii
    let b = opts.optField("body")
    if b.kind == vkStr: body = b.str
    elif b != Null:
      body = jsonStringify(b)
      headers.add "Content-Type: application/json"
    let hs = opts.optField("headers")
    if hs.kind == vkObject:
      for k, v in hs.props:
        let line = k & ": " & display(v)
        if line.contains({'\r', '\n'}): typeErr("header values cannot contain newlines")
        headers.add line
    if opts.optField("timeout") != Null: timeout = wantInt(opts.optField("timeout"), "timeout")
    httpRequest(url, verb, body, headers, timeout)
  m.fn "request", proc(a: seq[Value]): Value = request(a.arg(0))
  m.fn "get", proc(a: seq[Value]): Value = request(newObj({"url": a.arg(0)}))
  m.fn "createServer", proc(a: seq[Value]): Value =
    let server = Server(handler: wantFn(a.arg(0), "request handler"))
    let api = namespace()
    api.fn "listen", proc(x: seq[Value]): Value =
      if server.open: fail("Error", "server is already listening")
      let port = wantInt(x.arg(0), "port")
      if port < 0 or port > 65535: rangeErr("port must be 0..65535")
      let host = if x.len > 1: wantStr(x[1], "host") else: "127.0.0.1"
      io:
        server.sock = newSocket()
        server.sock.setSockOpt(OptReuseAddr, true)
        server.sock.bindAddr(Port(port), host)
        server.sock.listen()
      server.open = true
      sources.add serverSource(server)
      newNum(int(server.sock.getLocalAddr()[1]))
    api.fn "close", proc(x: seq[Value]): Value =
      if server.open:
        server.open = false
        server.sock.close()
      Null
    api.frozen = true
    api
  m

proc utilModule(): Value =
  let m = namespace()
  m.fn "inspect", proc(a: seq[Value]): Value =
    var seen: seq[Value]
    newStr(inspect(a.arg(0), seen, 1))
  m.fn "isDeepEqual", proc(a: seq[Value]): Value = newBool(deepEqual(a.arg(0), a.arg(1)))
  m.fn "deepClone", proc(a: seq[Value]): Value =
    var memo: Table[int, Value]
    var level = 0
    proc clone(v: Value): Value =
      if level > 1000: rangeErr("structure is nested too deeply to clone")
      inc level
      defer: dec level
      if v.kind notin {vkArray, vkObject, vkMap, vkSet}: return v
      let id = cast[int](v)
      if id in memo: return memo[id]
      case v.kind
      of vkArray:
        result = newArr()
        memo[id] = result
        for x in v.arr: result.arr.add clone(x)
      of vkObject:
        result = newObj(v.cls)
        memo[id] = result
        for k, x in v.props: result.props[k] = clone(x)
      else:
        result = if v.kind == vkMap: Value(kind: vkMap) else: Value(kind: vkSet)
        memo[id] = result
        for k, e in v.entries: result.entries[k] = (e.k, clone(e.v))
    clone(a.arg(0))
  m

proc timerGlobals*(): seq[(string, Value)] =
  let g = namespace()
  g.fn "setTimeout", proc(a: seq[Value]): Value =
    newNum(addTimer(a.arg(0), (if a.len > 1: wantInt(a[1], "delay") else: 0), false))
  g.fn "setInterval", proc(a: seq[Value]): Value =
    newNum(addTimer(a.arg(0), wantInt(a.arg(1), "interval"), true))
  proc clear(a: seq[Value]): Value =
    if a.arg(0) != Null: clearTimer(wantInt(a[0], "timer id"))
    Null
  g.fn "clearTimeout", clear
  g.fn "clearInterval", clear
  g.fn "sleep", proc(a: seq[Value]): Value =
    let ms = wantInt(a.arg(0), "milliseconds")
    let value = a.arg(1)
    let r = newPromise()
    let p = r.prom
    discard addTimer(newFn("sleep", proc(self: Value, x: seq[Value]): Value = (resolve(p, value); Null)), ms, false)
    r
  for k, v in g.props: result.add((k, v))

proc nativeModules*(): Table[string, proc(): Value {.closure.}] =
  template reg(name: string, make: untyped) =
    result[name] = proc(): Value = make()
  reg("fs", fsModule)
  reg("path", pathModule)
  reg("os", osModule)
  reg("child_process", childModule)
  reg("crypto", cryptoModule)
  reg("regex", regexModule)
  reg("url", urlModule)
  reg("querystring", querystringModule)
  reg("http", httpModule)
  reg("util", utilModule)
