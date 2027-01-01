## Non-blocking client sockets (TCP and Unix) with optional TLS, driven by the event loop.
## Every operation returns a promise. Failures reject with an IOError that has a `code`:
## ENOTFOUND, ECONNREFUSED, ECONNRESET, ETIMEDOUT, ECLOSED, ETLS, EIO, EBUSY.
import std/[posix, monotimes, times, nativesockets, strutils, tables]
import value, builtins, ffi, async

type
  Sock = ref object
    fd: cint
    ssl, ctx: pointer
    host: string
    buf: string          ## received, not yet consumed (from `start`)
    start: int
    closed: bool
    reading, writing: bool
  Op = ref object
    sock: Sock
    promise: Promise
    events: cshort
    deadline: MonoTime
    limited: bool
    advance: proc(): bool {.closure.}    ## true once the promise has been settled
    release: proc() {.closure.}

var
  ops: seq[Op]
  netSource: Source

const maxRead = 1 shl 30

proc netError(code, msg: string): Value =
  result = makeError("IOError", msg)
  result.props["code"] = newStr(code)

proc close(s: Sock) =
  if s.closed: return
  s.closed = true
  if s.ssl != nil:
    tls().sslFree(s.ssl)
    tls().ctxFree(s.ctx)
    s.ssl = nil
    s.ctx = nil
  if s.fd >= 0: discard posix.close(s.fd)
  s.fd = -1
  s.buf = ""
  s.start = 0

proc done(op: Op, v: Value) =
  if op.release != nil: op.release()
  resolve(op.promise, v)

proc failed(op: Op, code, msg: string) =
  if op.release != nil: op.release()
  op.sock.close()            # a failed socket is never usable again
  reject(op.promise, netError(code, msg))

proc pump(waitMs: int) =
  proc progress(): bool =
    var i = 0
    while i < ops.len:
      let op = ops[i]
      var finished = false
      if op.sock.closed and op.sock.fd < 0 and op.events != 0:
        failed(op, "ECLOSED", "socket was closed")
        finished = true
      elif op.advance(): finished = true
      elif op.limited and getMonoTime() >= op.deadline:
        failed(op, "ETIMEDOUT", "socket operation timed out")
        finished = true
      if finished:
        ops.delete(i)
        result = true
      else: inc i
  if progress() or ops.len == 0 or waitMs <= 0: return
  var fds: seq[TPollfd]
  var wait = waitMs
  let now = getMonoTime()
  for op in ops:
    fds.add TPollfd(fd: op.sock.fd, events: op.events)
    if op.limited: wait = max(0, min(wait, int((op.deadline - now).inMilliseconds) + 1))
  discard posix.poll(addr fds[0], Tnfds(fds.len), cint(wait))
  discard progress()

proc start(s: Sock, events: cshort, timeoutMs: int, advance: proc(op: Op): bool {.closure.},
           release: proc() {.closure.} = nil): Value =
  result = newPromise()
  let op = Op(sock: s, promise: result.prom, events: events, release: release)
  if timeoutMs > 0:
    op.limited = true
    op.deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  op.advance = proc(): bool = advance(op)
  if op.advance(): return
  ops.add op
  if netSource == nil or netSource notin sources:
    netSource = Source(active: proc(): bool = ops.len > 0, step: pump)
    sources.add netSource

proc rejected(code, msg: string): Value =
  result = newPromise()
  reject(result.prom, netError(code, msg))

proc setNonBlocking(fd: cint) =
  discard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) or O_NONBLOCK)
  discard fcntl(fd, F_SETFD, FD_CLOEXEC)

proc sslFailure(s: Sock): string =
  var text: array[256, char]
  let e = tls().errGet()
  if e != 0:
    tls().errText(e, cast[cstring](addr text[0]), 256)
    return $cast[cstring](addr text[0])
  "connection closed during TLS"

# ---- connect -------------------------------------------------------------------
type Address = object
  family, kind, protocol: cint
  data: string

proc attempt(s: Sock, a: Address): cint =
  ## 0 = connected, otherwise errno (EINPROGRESS while pending)
  if s.fd >= 0: discard posix.close(s.fd)
  s.fd = cint(posix.socket(a.family, a.kind, a.protocol))
  if s.fd < 0: return errno
  discard posix.fcntl(s.fd, posix.F_SETFD, posix.FD_CLOEXEC)   # not for child processes
  setNonBlocking(s.fd)
  if a.family != posix.AF_UNIX:
    var one: cint = 1
    discard posix.setsockopt(SocketHandle(s.fd), cint(posix.IPPROTO_TCP), cint(1), addr one, SockLen(sizeof(one)))  # TCP_NODELAY
    discard posix.setsockopt(SocketHandle(s.fd), posix.SOL_SOCKET, posix.SO_KEEPALIVE, addr one, SockLen(sizeof(one)))
  if posix.connect(SocketHandle(s.fd), cast[ptr SockAddr](unsafeAddr a.data[0]), SockLen(a.data.len)) == 0: 0.cint
  else: errno

proc resolveAddresses(host: string, port: int): seq[Address] =
  var hints: posix.AddrInfo
  var list: ptr posix.AddrInfo
  hints.ai_family = posix.AF_UNSPEC
  hints.ai_socktype = posix.SOCK_STREAM
  if posix.getaddrinfo(host.cstring, ($port).cstring, addr hints, list) != 0: return
  var it = list
  while it != nil:
    var data = newString(int(it.ai_addrlen))
    copyMem(addr data[0], it.ai_addr, int(it.ai_addrlen))
    result.add Address(family: it.ai_family, kind: it.ai_socktype, protocol: it.ai_protocol, data: data)
    it = it.ai_next
  posix.freeaddrinfo(list)

proc unixAddress(path: string): Address =
  var a: Sockaddr_un
  if path.len == 0 or '\0' in path: typeErr("invalid unix socket path")
  if path.len >= a.sun_path.len: rangeErr("unix socket path is too long")
  a.sun_family = TSa_Family(posix.AF_UNIX)
  copyMem(addr a.sun_path[0], unsafeAddr path[0], path.len)
  var data = newString(sizeof(a))
  copyMem(addr data[0], addr a, sizeof(a))
  Address(family: posix.AF_UNIX, kind: posix.SOCK_STREAM, protocol: 0, data: data)

proc wrap(s: Sock): Value

proc connect(s: Sock, addresses: seq[Address], label: string, timeoutMs: int): Value =
  var next = 0
  var pending = false
  var lastError: cint = 0
  s.start(POLLOUT, timeoutMs, proc(op: Op): bool =
    while true:
      if pending:
        var fds = TPollfd(fd: s.fd, events: POLLOUT)
        if posix.poll(addr fds, 1, 0) == 0: return false
        var err: cint = 0
        var size = SockLen(sizeof(err))
        discard posix.getsockopt(SocketHandle(s.fd), posix.SOL_SOCKET, posix.SO_ERROR, addr err, addr size)
        pending = false
        if err == 0:
          done(op, wrap(s))
          return true
        lastError = err
      if next >= addresses.len:
        let code = if lastError == posix.ECONNREFUSED or lastError == posix.ENOENT: "ECONNREFUSED" else: "EIO"
        failed(op, code, "cannot connect to " & label & ": " & $posix.strerror(lastError))
        return true
      let rc = attempt(s, addresses[next])
      inc next
      if rc == 0:
        done(op, wrap(s))
        return true
      if rc == posix.EINPROGRESS:
        pending = true
        return false
      lastError = rc)

# ---- read and write -------------------------------------------------------------
proc fill(s: Sock, events: var cshort): string =
  ## read what is available now; returns an error message, or "" (events = what to wait for)
  var chunk: array[65536, char]
  var n: int
  events = POLLIN
  if s.ssl != nil:
    let api = tls()
    api.errClear()
    n = api.read(s.ssl, addr chunk[0], cint(chunk.len))
    if n <= 0:
      case api.getError(s.ssl, cint(n))
      of 2: return ""
      of 3:
        events = POLLOUT
        return ""
      of 6: return "server closed the connection"
      else: return s.sslFailure()
  else:
    n = posix.recv(SocketHandle(s.fd), addr chunk[0], chunk.len, 0)
    if n == 0: return "server closed the connection"
    if n < 0:
      if errno in {posix.EAGAIN, posix.EWOULDBLOCK, posix.EINTR}: return ""
      return $posix.strerror(errno)
  let at = s.buf.len
  s.buf.setLen(at + n)
  copyMem(addr s.buf[at], addr chunk[0], n)

proc take(s: Sock, n: int): string =
  result = s.buf[s.start ..< s.start + n]
  s.start += n
  if s.start == s.buf.len:
    s.buf = ""
    s.start = 0
  elif s.start > 65536 and s.start > s.buf.len div 2:
    s.buf = s.buf[s.start .. ^1]
    s.start = 0

proc alive(s: Sock): bool =
  ## for an idle connection: false when the peer has closed it or sent something unasked
  if s.closed or s.buf.len > s.start: return false
  var fds = TPollfd(fd: s.fd, events: POLLIN)
  posix.poll(addr fds, 1, 0) == 0

proc read(s: Sock, n, timeoutMs: int): Value =
  if n < 0 or n > maxRead: rangeErr("read size must be 0.." & $maxRead)
  if s.closed: return rejected("ECLOSED", "socket is closed")
  if s.reading: return rejected("EBUSY", "another read is already waiting on this socket")
  s.reading = true
  s.start(POLLIN, timeoutMs, proc(op: Op): bool =
    var rounds = 0
    while s.buf.len - s.start < n:
      let before = s.buf.len
      var events: cshort
      let error = s.fill(events)
      if error.len > 0:
        failed(op, "ECONNRESET", error)
        return true
      op.events = events
      inc rounds
      if s.buf.len == before or rounds >= 64: return false   # let other work run
    let data = s.take(n)
    done(op, newStr(data))
    return true
  , proc() = s.reading = false)

proc write(s: Sock, data: string, timeoutMs: int): Value =
  if s.closed: return rejected("ECLOSED", "socket is closed")
  if s.writing: return rejected("EBUSY", "another write is already waiting on this socket")
  s.writing = true
  var sent = 0
  s.start(POLLOUT, timeoutMs, proc(op: Op): bool =
    while sent < data.len:
      let size = min(data.len - sent, 1 shl 20)
      var n: int
      if s.ssl != nil:
        let api = tls()
        api.errClear()
        n = api.write(s.ssl, unsafeAddr data[sent], cint(size))
        if n <= 0:
          case api.getError(s.ssl, cint(n))
          of 2:
            op.events = POLLIN
            return false
          of 3:
            op.events = POLLOUT
            return false
          else:
            failed(op, "ECONNRESET", s.sslFailure())
            return true
      else:
        n = posix.send(SocketHandle(s.fd), unsafeAddr data[sent], size, MSG_NOSIGNAL)
        if n < 0:
          if errno in {posix.EAGAIN, posix.EWOULDBLOCK, posix.EINTR}: return false
          failed(op, "ECONNRESET", $posix.strerror(errno))
          return true
      sent += n
    done(op, Null)
    return true
  , proc() = s.writing = false)

# ---- TLS -------------------------------------------------------------------------
proc option(o: Value, key: string): Value =
  if o.kind == vkObject: o.props.getOrDefault(key, Null) else: Null

proc startTls(s: Sock, opts: Value): Value =
  if s.closed: return rejected("ECLOSED", "socket is closed")
  if s.ssl != nil: return rejected("ETLS", "TLS is already active")
  # bytes received before the handshake are unauthenticated (STARTTLS injection)
  if s.buf.len > s.start or s.reading or s.writing:
    s.close()
    return rejected("ETLS", "unexpected data before the TLS handshake")
  let verify = if option(opts, "verify") == Null: "full" else: wantStr(option(opts, "verify"), "verify")
  if verify notin ["none", "ca", "full"]: typeErr("verify must be 'none', 'ca' or 'full'")
  let name = if option(opts, "servername") == Null: s.host else: wantStr(option(opts, "servername"), "servername")
  let timeoutMs = if option(opts, "timeout") == Null: 0 else: wantInt(option(opts, "timeout"), "timeout")
  let api = tls()
  discard posix.signal(posix.SIGPIPE, SIG_IGN)     # OpenSSL writes without MSG_NOSIGNAL
  s.ctx = api.ctxNew(api.method_client())
  if s.ctx == nil: fail("IOError", "cannot create a TLS context")
  proc abort(msg: string): Value =
    if s.ssl == nil:
      api.ctxFree(s.ctx)
      s.ctx = nil
    s.close()
    rejected("ETLS", msg)
  discard api.ctxCtrl(s.ctx, 123, 0x0303, nil)      # minimum TLS 1.2
  if verify != "none":
    if option(opts, "ca") != Null:
      if api.ctxLoadVerify(s.ctx, wantStr(option(opts, "ca"), "ca").cstring, nil) != 1:
        return abort("cannot load the CA file")
    else: discard api.ctxDefaultPaths(s.ctx)
  api.ctxSetVerify(s.ctx, (if verify == "none": 0 else: 1), nil)
  if option(opts, "cert") != Null:
    if api.ctxUseCert(s.ctx, wantStr(option(opts, "cert"), "cert").cstring) != 1:
      return abort("cannot load the client certificate")
    if api.ctxUseKey(s.ctx, wantStr(option(opts, "key"), "key").cstring, 1) != 1:
      return abort("cannot load the client key")
  s.ssl = api.sslNew(s.ctx)
  if s.ssl == nil or api.setFd(s.ssl, s.fd) != 1: return abort("cannot set up TLS")
  let isIp = name.len > 0 and (':' in name or name.allCharsInSet({'0'..'9', '.'}))
  if name.len > 0 and not isIp: discard api.ctrl(s.ssl, 55, 0, unsafeAddr name[0])   # SNI
  if verify == "full":
    if name.len == 0: return abort("verify 'full' needs a server name")
    let ok = if isIp: api.setIp(api.param(s.ssl), name.cstring) else: api.setHost(s.ssl, name.cstring)
    if ok != 1: return abort("invalid server name")
  s.reading = true
  s.writing = true
  s.start(POLLOUT, timeoutMs, proc(op: Op): bool =
    api.errClear()
    let rc = api.connect(s.ssl)
    if rc == 1:
      done(op, Null)
      return true
    case api.getError(s.ssl, rc)
    of 2:
      op.events = POLLIN
      return false
    of 3:
      op.events = POLLOUT
      return false
    else:
      let bad = api.verifyResult(s.ssl)
      let why = if verify != "none" and bad != 0: "certificate rejected: " & $api.verifyText(bad)
                else: s.sslFailure()
      failed(op, "ETLS", "TLS handshake failed: " & why)
      return true
  , proc() =
    s.reading = false
    s.writing = false)

# ---- script objects -----------------------------------------------------------------
proc timeoutArg(a: seq[Value], i: int): int =
  if a.arg(i) == Null: 0 else: wantInt(a[i], "timeout")

proc wrap(s: Sock): Value =
  let o = namespace()
  o.fn "read", proc(a: seq[Value]): Value = s.read(wantInt(a.arg(0), "size"), timeoutArg(a, 1))
  o.fn "tryRead", proc(a: seq[Value]): Value =
    ## exactly n bytes if they have already arrived, else null
    let n = wantInt(a.arg(0), "size")
    if n < 0: rangeErr("size cannot be negative")
    if s.closed or s.reading or s.buf.len - s.start < n: Null else: newStr(s.take(n))
  o.fn "isAlive", proc(a: seq[Value]): Value = newBool(s.alive)
  o.fn "write", proc(a: seq[Value]): Value = s.write(wantStr(a.arg(0), "data"), timeoutArg(a, 1))
  o.fn "startTls", proc(a: seq[Value]): Value = s.startTls(a.arg(0))
  o.fn "isEncrypted", proc(a: seq[Value]): Value = newBool(s.ssl != nil)
  o.fn "isClosed", proc(a: seq[Value]): Value = newBool(s.closed)
  o.fn "close", proc(a: seq[Value]): Value =
    s.close()          # pending operations reject with ECLOSED on the next loop turn
    Null
  o.frozen = true
  o

proc netModule*(): Value =
  let m = namespace()
  m.fn "connect", proc(a: seq[Value]): Value =
    let o = a.arg(0)
    if o.kind != vkObject: typeErr("net.connect needs an options object")
    let timeoutMs = if option(o, "timeout") == Null: 0 else: wantInt(option(o, "timeout"), "timeout")
    let s = Sock(fd: -1)
    if option(o, "path") != Null:
      let path = wantStr(option(o, "path"), "path")
      return s.connect(@[unixAddress(path)], path, timeoutMs)
    s.host = if option(o, "host") == Null: "127.0.0.1" else: wantStr(option(o, "host"), "host")
    let port = wantInt(option(o, "port"), "port")
    if port < 1 or port > 65535: rangeErr("port must be 1..65535")
    if '\0' in s.host: typeErr("invalid host name")
    let addresses = resolveAddresses(s.host, port)      # name lookup blocks
    if addresses.len == 0: return rejected("ENOTFOUND", "cannot resolve host " & s.host)
    s.connect(addresses, s.host & ":" & $port, timeoutMs)
  m
