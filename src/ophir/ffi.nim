## Thin bindings to PCRE2, OpenSSL libcrypto and libcurl (loaded on first use).
import std/dynlib

proc load(names: openArray[string]): LibHandle =
  for n in names:
    result = loadLib(n)
    if result != nil: return
  raise newException(IOError, "cannot load native library " & names[0])

proc sym[T](h: LibHandle, name: string): T =
  let p = h.symAddr(name)
  if p == nil: raise newException(IOError, "missing symbol " & name)
  cast[T](p)

# ---- PCRE2 ----
type
  Pcre* = object
    compile*: proc(pat: cstring, len: csize_t, opts: uint32, err: ptr cint, off: ptr csize_t, ctx: pointer): pointer {.cdecl.}
    matchData*: proc(code, ctx: pointer): pointer {.cdecl.}
    exec*: proc(code: pointer, subj: cstring, len, start: csize_t, opts: uint32, md, ctx: pointer): cint {.cdecl.}
    ovector*: proc(md: pointer): ptr UncheckedArray[csize_t] {.cdecl.}
    ovectorCount*: proc(md: pointer): uint32 {.cdecl.}
    codeFree*, dataFree*: proc(p: pointer) {.cdecl.}

var pcreApi: Pcre
proc pcre*(): Pcre =
  if pcreApi.compile == nil:
    let h = load(["libpcre2-8.so.0", "libpcre2-8.so", "libpcre2-8.dylib"])
    pcreApi.matchData = sym[typeof(pcreApi.matchData)](h, "pcre2_match_data_create_from_pattern_8")
    pcreApi.exec = sym[typeof(pcreApi.exec)](h, "pcre2_match_8")
    pcreApi.ovector = sym[typeof(pcreApi.ovector)](h, "pcre2_get_ovector_pointer_8")
    pcreApi.ovectorCount = sym[typeof(pcreApi.ovectorCount)](h, "pcre2_get_ovector_count_8")
    pcreApi.codeFree = sym[typeof(pcreApi.codeFree)](h, "pcre2_code_free_8")
    pcreApi.dataFree = sym[typeof(pcreApi.dataFree)](h, "pcre2_match_data_free_8")
    pcreApi.compile = sym[typeof(pcreApi.compile)](h, "pcre2_compile_8")
  pcreApi

# ---- libcrypto ----
type
  Crypto* = object
    byName*: proc(name: cstring): pointer {.cdecl.}
    digest*: proc(data: cstring, n: csize_t, md: ptr uint8, size: ptr cuint, kind, engine: pointer): cint {.cdecl.}
    hmac*: proc(kind: pointer, key: cstring, klen: cint, data: cstring, n: csize_t, md: ptr uint8, size: ptr cuint): pointer {.cdecl.}
    random*: proc(buf: ptr uint8, n: cint): cint {.cdecl.}

var cryptoApi: Crypto
proc libcrypto*(): Crypto =
  if cryptoApi.byName == nil:
    let h = load(["libcrypto.so.3", "libcrypto.so", "libcrypto.3.dylib"])
    cryptoApi.digest = sym[typeof(cryptoApi.digest)](h, "EVP_Digest")
    cryptoApi.hmac = sym[typeof(cryptoApi.hmac)](h, "HMAC")
    cryptoApi.random = sym[typeof(cryptoApi.random)](h, "RAND_bytes")
    cryptoApi.byName = sym[typeof(cryptoApi.byName)](h, "EVP_get_digestbyname")
  cryptoApi

# ---- libcurl ----
type
  CurlMsg* = object
    msg*: cint
    easy*: pointer
    result*: cint
  Curl* = object
    init*: proc(): pointer {.cdecl.}
    setopt*: proc(h: pointer, opt: cint): cint {.cdecl, varargs.}
    perform*: proc(h: pointer): cint {.cdecl.}
    getinfo*: proc(h: pointer, info: cint): cint {.cdecl, varargs.}
    cleanup*: proc(h: pointer) {.cdecl.}
    strerror*: proc(code: cint): cstring {.cdecl.}
    append*: proc(list: pointer, s: cstring): pointer {.cdecl.}
    freeAll*: proc(list: pointer) {.cdecl.}
    multiInit*: proc(): pointer {.cdecl.}
    multiAdd*, multiRemove*: proc(m, easy: pointer): cint {.cdecl.}
    multiPerform*: proc(m: pointer, running: ptr cint): cint {.cdecl.}
    multiPoll*: proc(m, fds: pointer, n: cuint, timeout: cint, numfds: ptr cint): cint {.cdecl.}
    multiInfo*: proc(m: pointer, left: ptr cint): ptr CurlMsg {.cdecl.}

var curlApi: Curl
proc curl*(): Curl =
  if curlApi.init == nil:
    let h = load(["libcurl.so.4", "libcurl.so", "libcurl.4.dylib"])
    curlApi.setopt = sym[typeof(curlApi.setopt)](h, "curl_easy_setopt")
    curlApi.perform = sym[typeof(curlApi.perform)](h, "curl_easy_perform")
    curlApi.getinfo = sym[typeof(curlApi.getinfo)](h, "curl_easy_getinfo")
    curlApi.cleanup = sym[typeof(curlApi.cleanup)](h, "curl_easy_cleanup")
    curlApi.multiInit = sym[typeof(curlApi.multiInit)](h, "curl_multi_init")
    curlApi.multiAdd = sym[typeof(curlApi.multiAdd)](h, "curl_multi_add_handle")
    curlApi.multiRemove = sym[typeof(curlApi.multiRemove)](h, "curl_multi_remove_handle")
    curlApi.multiPerform = sym[typeof(curlApi.multiPerform)](h, "curl_multi_perform")
    curlApi.multiPoll = sym[typeof(curlApi.multiPoll)](h, "curl_multi_poll")
    curlApi.multiInfo = sym[typeof(curlApi.multiInfo)](h, "curl_multi_info_read")
    curlApi.strerror = sym[typeof(curlApi.strerror)](h, "curl_easy_strerror")
    curlApi.append = sym[typeof(curlApi.append)](h, "curl_slist_append")
    curlApi.freeAll = sym[typeof(curlApi.freeAll)](h, "curl_slist_free_all")
    curlApi.init = sym[typeof(curlApi.init)](h, "curl_easy_init")
  curlApi
