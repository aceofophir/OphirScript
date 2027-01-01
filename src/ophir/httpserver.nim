## The HTTP/1.1 server behind `http.createServer`.
##
## Nothing here blocks: every connection is non-blocking, requests are assembled as their
## bytes arrive and responses are written as fast as each client takes them. A client that is
## slow, silent or half-way through a request only holds up itself.
import std/[posix, monotimes, times, nativesockets, net, strutils, tables, uri]
import value, builtins, async, cluster

const
  maxBody = 10 * 1024 * 1024
  maxHead = 64 * 1024
  maxHeaders = 100
  maxLine = 8192
  maxConnections = 512    ## well under the usual limit of 1024 open files
  idleMs = 5_000        ## no bytes at all while a request is arriving
  headMs = 10_000       ## the whole request line and headers
  requestMs = 120_000   ## the whole request, body included
  writeIdleMs = 30_000  ## a client that stops reading its response
  lingerMs = 2_000      ## after an error reply, time to let the client finish sending

type
  State = enum
    sReading,     ## waiting for the rest of the request
    sHandling,    ## the script has it (possibly awaiting something)
    sWriting,     ## sending the response
    sDraining,    ## error sent; discarding what the client is still sending
    sClosed
  Conn = ref object
    fd: cint
    state: State
    input: string
    scanned: int             ## how far we have looked for the end of the headers
    headDone: bool
    need: int                ## body bytes expected
    parts: seq[string]       ## the request line
    headers: Value
    output: string
    sent: int
    failed: bool             ## the reply is a protocol error: linger before closing
    started, active: MonoTime
  Server* = ref object
    sock*: Socket
    handler*: Value
    open*: bool
    conns: seq[Conn]
    source: Source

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

proc setNonBlocking(fd: cint) =
  discard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) or O_NONBLOCK)
  discard fcntl(fd, F_SETFD, FD_CLOEXEC)

proc retry(): bool = errno == posix.EAGAIN or errno == posix.EWOULDBLOCK or errno == posix.EINTR

proc close(c: Conn) =
  if c.state == sClosed: return
  c.state = sClosed
  discard posix.close(c.fd)
  c.input = ""
  c.output = ""

# ---- the event loop source -------------------------------------------------------
proc step(server: Server, waitMs: int)

proc busy(server: Server): bool =
  for c in server.conns:
    if c.state in {sWriting, sDraining}: return true

proc register(server: Server) =
  ## keep the loop alive while listening, or while a response is still going out
  if server.source != nil and server.source in sources: return
  server.source = Source(
    active: proc(): bool = server.open or server.busy,
    step: proc(waitMs: int) = server.step(waitMs))
  sources.add server.source

# ---- responses ---------------------------------------------------------------------
proc flush(c: Conn) =
  while c.sent < c.output.len:
    let n = posix.send(SocketHandle(c.fd), addr c.output[c.sent], min(c.output.len - c.sent, 1 shl 18),
                       MSG_NOSIGNAL)
    if n < 0:
      if not retry(): c.close()
      return
    c.sent += n
    c.active = getMonoTime()
  if c.failed:
    discard posix.shutdown(SocketHandle(c.fd), cint(1))     # SHUT_WR
    c.state = sDraining
    c.output = ""
    c.active = getMonoTime()
  else: c.close()

proc respond(server: Server, c: Conn, status: int, headers: seq[(string, string)], body: string) =
  var head = "HTTP/1.1 " & $status & " " & reason(status) & "\r\n"
  var hasType = false
  for (k, v) in headers:
    if k.contains({'\r', '\n', ':'}) or v.contains({'\r', '\n'}):
      typeErr("invalid characters in response header '" & k.escape & "'")
    if k.toLowerAscii == "content-type": hasType = true
    if k.toLowerAscii notin ["content-length", "connection"]: head.add k & ": " & v & "\r\n"
  if not hasType: head.add "Content-Type: text/plain; charset=utf-8\r\n"
  head.add "Content-Length: " & $body.len & "\r\nConnection: close\r\n\r\n"
  if c.state == sClosed: return      # the client has already gone
  c.output = head & body
  c.sent = 0
  c.state = sWriting
  c.active = getMonoTime()
  c.flush()                          # most responses leave at once
  if c.state != sClosed: server.register()

proc reject(server: Server, c: Conn, status: int, message: string) =
  c.failed = true
  c.input = ""
  server.respond(c, status, @[], message)

proc sendError(server: Server, c: Conn, err: Value) =
  stderr.writeLine "Error in request handler: " & display(err)
  server.respond(c, 500, @[], "Internal Server Error")

proc sendResult(server: Server, c: Conn, res: Value) =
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
    server.respond(c, status, outHeaders, outBody)
  except OphirError as e: failure = e.value
  if failure != nil: server.sendError(c, failure)

# ---- requests ------------------------------------------------------------------------
proc decodeTarget(target: string): (string, Value) =
  let q = target.find('?')
  let query = newObj()
  if q >= 0:
    for (k, v) in decodeQuery(target[q + 1 .. ^1]): query.props[k] = newStr(v)
  ((if q >= 0: target[0 ..< q] else: target), query)

proc dispatch(server: Server, c: Conn) =
  c.state = sHandling     # set first: the handler may run the event loop itself
  let body = if c.input.len > c.need: c.input[0 ..< c.need] else: move(c.input)
  c.input = ""
  let (path, query) = decodeTarget(c.parts[1])
  let req = newObj({"method": newStr(c.parts[0]), "url": newStr(c.parts[1]),
    "path": newStr(path), "query": query, "headers": c.headers, "body": newStr(body)})
  var res: Value = nil
  var failure: Value = nil
  try: res = callFn(server.handler, req)
  except OphirError as e: failure = e.value
  if failure != nil: server.sendError(c, failure)
  elif res.kind == vkPromise:
    let p = res.prom        # other requests are served while this one waits
    whenSettled(p, proc() =
      if p.state == pRejected: server.sendError(c, p.result)
      else: server.sendResult(c, p.result))
  else: server.sendResult(c, res)

proc headerEnd(c: Conn): int =
  ## the index just past the blank line that ends the headers, or -1
  var i = c.input.find('\n', c.scanned)
  while i >= 0:
    if i + 1 < c.input.len and c.input[i + 1] == '\n': return i + 2
    if i + 2 < c.input.len and c.input[i + 1] == '\r' and c.input[i + 2] == '\n': return i + 3
    c.scanned = i          # look again from here once more has arrived
    i = c.input.find('\n', i + 1)
  -1

proc parseHead(server: Server, c: Conn, head: string): bool =
  var lines = head.split('\n')
  for line in lines.mitems:
    if line.endsWith('\r'): line.setLen(line.len - 1)
    if line.len > maxLine:
      server.reject(c, 400, "Bad Request")
      return false
  c.parts = lines[0].split(' ')
  if c.parts.len != 3:
    server.reject(c, 400, "Bad Request")
    return false
  c.headers = newObj()
  var count = 0
  for i in 1 ..< lines.len:
    if lines[i].len == 0: break
    inc count
    if count > maxHeaders:
      server.reject(c, 400, "Too many headers")
      return false
    let colon = lines[i].find(':')
    if colon <= 0: continue
    let key = lines[i][0 ..< colon].toLowerAscii
    let v = lines[i][colon + 1 .. ^1].strip
    # two different lengths is how requests get smuggled past a proxy
    if key == "content-length" and key in c.headers.props and c.headers.props[key].str != v:
      server.reject(c, 400, "Bad Request")
      return false
    c.headers.props[key] = newStr(v)
  if "content-length" in c.headers.props:
    let n = try: parseInt(c.headers.props["content-length"].str) except ValueError: -1
    if n < 0 or n > maxBody:
      server.reject(c, 413, "Payload Too Large")
      return false
    c.need = n
  true

proc advance(server: Server, c: Conn) =
  ## act on whatever has arrived so far
  if not c.headDone:
    let stop = c.headerEnd()
    if stop < 0:
      if c.input.len > maxHead: server.reject(c, 400, "Bad Request")
      return
    if stop > maxHead:
      server.reject(c, 400, "Bad Request")
      return
    if not server.parseHead(c, c.input[0 ..< stop]): return
    c.headDone = true
    c.input = c.input.substr(stop)
  if c.input.len >= c.need: server.dispatch(c)

proc receive(server: Server, c: Conn) =
  var chunk: array[65536, char]
  var total = 0
  while total < (1 shl 20) and c.state in {sReading, sDraining}:   # then let others have a turn
    let n = posix.recv(SocketHandle(c.fd), addr chunk[0], chunk.len, 0)
    if n == 0:
      c.close()
      return
    if n < 0:
      if not retry(): c.close()
      return
    total += n
    if c.state == sReading:
      c.active = getMonoTime()
      let at = c.input.len
      c.input.setLen(at + n)
      copyMem(addr c.input[at], addr chunk[0], n)
      server.advance(c)

proc dropOldest(server: Server): bool =
  ## make room by dropping whoever has been sending a request the longest
  var oldest: Conn = nil
  for c in server.conns:
    if c.state in {sReading, sDraining} and (oldest == nil or c.started < oldest.started): oldest = c
  if oldest == nil: return false
  oldest.close()
  true

proc accept(server: Server) =
  for _ in 0 ..< 64:
    let fd = cint(posix.accept(server.sock.getFd, nil, nil))
    if fd < 0:
      # out of file descriptors: free one, or the listener stays readable and spins
      if (errno == posix.EMFILE or errno == posix.ENFILE) and server.dropOldest(): continue
      return
    setNonBlocking(fd)
    var live = 0
    for c in server.conns:
      if c.state != sClosed: inc live
    if live >= maxConnections and not server.dropOldest():
      discard posix.close(fd)
      continue
    let now = getMonoTime()
    server.conns.add Conn(fd: fd, state: sReading, started: now, active: now)

proc expired(c: Conn, now: MonoTime): bool =
  let quiet = (now - c.active).inMilliseconds
  let age = (now - c.started).inMilliseconds
  case c.state
  of sReading: quiet >= idleMs or age >= requestMs or (not c.headDone and age >= headMs)
  of sWriting: quiet >= writeIdleMs
  of sDraining: quiet >= lingerMs
  else: false

proc prune(server: Server) =
  let now = getMonoTime()
  var kept: seq[Conn]
  for c in server.conns:
    if c.expired(now) or (not server.open and c.state == sReading): c.close()
    if c.state != sClosed: kept.add c
  server.conns = kept

proc step(server: Server, waitMs: int) =
  server.prune()
  var fds: seq[TPollfd]
  var watched: seq[Conn]     # a snapshot: handlers may change server.conns
  if server.open:
    fds.add TPollfd(fd: cint(server.sock.getFd), events: POLLIN)
    watched.add nil
  for c in server.conns:
    if c.state in {sReading, sDraining}: fds.add TPollfd(fd: c.fd, events: POLLIN)
    elif c.state == sWriting: fds.add TPollfd(fd: c.fd, events: POLLOUT)
    else: continue
    watched.add c
  if fds.len == 0: return
  if posix.poll(addr fds[0], Tnfds(fds.len), cint(max(waitMs, 0))) <= 0: return
  for i, p in fds:
    if p.revents == 0: continue
    let c = watched[i]
    if c == nil:
      if server.open: server.accept()
    elif c.state in {sReading, sDraining}: server.receive(c)
    elif c.state == sWriting: c.flush()
  server.prune()

# ---- listen and close ------------------------------------------------------------------
proc listen*(server: Server, port: int, host: string): int =
  server.sock = newSocket()
  server.sock.setSockOpt(OptReuseAddr, true)
  # cluster workers all listen on the same port; the kernel shares connections between them
  if workerId != 0: server.sock.setSockOpt(OptReusePort, true)
  server.sock.bindAddr(Port(port), host)
  server.sock.listen()
  setNonBlocking(cint(server.sock.getFd))
  server.open = true
  server.register()
  int(server.sock.getLocalAddr()[1])

proc close*(server: Server) =
  if not server.open: return
  server.open = false
  server.sock.close()
  server.prune()      # unfinished requests are dropped; replies under way are still sent
