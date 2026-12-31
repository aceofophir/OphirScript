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
    # Nim can emit one C typedef for two proc types that differ only in `varargs`, which GCC 14+
    # rejects. The option number is cuint here so these two cannot collide with (pointer, cint).
    setopt*: proc(h: pointer, opt: cuint): cint {.cdecl, varargs.}
    perform*: proc(h: pointer): cint {.cdecl.}
    getinfo*: proc(h: pointer, info: cuint): cint {.cdecl, varargs.}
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

# ---- libssl (TLS) ----
type
  Tls* = object
    method_client*: proc(): pointer {.cdecl.}
    ctxNew*: proc(m: pointer): pointer {.cdecl.}
    ctxFree*: proc(c: pointer) {.cdecl.}
    ctxCtrl*: proc(c: pointer, cmd: cint, larg: clong, parg: pointer): clong {.cdecl.}
    ctxDefaultPaths*: proc(c: pointer): cint {.cdecl.}
    ctxLoadVerify*: proc(c: pointer, file, dir: cstring): cint {.cdecl.}
    ctxSetVerify*: proc(c: pointer, mode: cint, cb: pointer) {.cdecl.}
    ctxUseCert*: proc(c: pointer, file: cstring): cint {.cdecl.}
    ctxUseKey*: proc(c: pointer, file: cstring, kind: cint): cint {.cdecl.}
    sslNew*: proc(c: pointer): pointer {.cdecl.}
    sslFree*: proc(s: pointer) {.cdecl.}
    setFd*: proc(s: pointer, fd: cint): cint {.cdecl.}
    ctrl*: proc(s: pointer, cmd: cint, larg: clong, parg: pointer): clong {.cdecl.}
    setHost*: proc(s: pointer, name: cstring): cint {.cdecl.}
    param*: proc(s: pointer): pointer {.cdecl.}
    setIp*: proc(p: pointer, ip: cstring): cint {.cdecl.}       ## libcrypto
    connect*: proc(s: pointer): cint {.cdecl.}
    read*: proc(s: pointer, buf: pointer, n: cint): cint {.cdecl.}
    write*: proc(s: pointer, buf: pointer, n: cint): cint {.cdecl.}
    getError*: proc(s: pointer, ret: cint): cint {.cdecl.}
    verifyResult*: proc(s: pointer): clong {.cdecl.}
    verifyText*: proc(code: clong): cstring {.cdecl.}           ## libcrypto
    errGet*: proc(): culong {.cdecl.}                           ## libcrypto
    errClear*: proc() {.cdecl.}                                 ## libcrypto
    errText*: proc(e: culong, buf: cstring, n: csize_t) {.cdecl.}

var tlsApi: Tls
proc tls*(): Tls =
  if tlsApi.method_client == nil:
    let h = load(["libssl.so.3", "libssl.so", "libssl.3.dylib"])
    let c = load(["libcrypto.so.3", "libcrypto.so", "libcrypto.3.dylib"])
    tlsApi.ctxNew = sym[typeof(tlsApi.ctxNew)](h, "SSL_CTX_new")
    tlsApi.ctxFree = sym[typeof(tlsApi.ctxFree)](h, "SSL_CTX_free")
    tlsApi.ctxCtrl = sym[typeof(tlsApi.ctxCtrl)](h, "SSL_CTX_ctrl")
    tlsApi.ctxDefaultPaths = sym[typeof(tlsApi.ctxDefaultPaths)](h, "SSL_CTX_set_default_verify_paths")
    tlsApi.ctxLoadVerify = sym[typeof(tlsApi.ctxLoadVerify)](h, "SSL_CTX_load_verify_locations")
    tlsApi.ctxSetVerify = sym[typeof(tlsApi.ctxSetVerify)](h, "SSL_CTX_set_verify")
    tlsApi.ctxUseCert = sym[typeof(tlsApi.ctxUseCert)](h, "SSL_CTX_use_certificate_chain_file")
    tlsApi.ctxUseKey = sym[typeof(tlsApi.ctxUseKey)](h, "SSL_CTX_use_PrivateKey_file")
    tlsApi.sslNew = sym[typeof(tlsApi.sslNew)](h, "SSL_new")
    tlsApi.sslFree = sym[typeof(tlsApi.sslFree)](h, "SSL_free")
    tlsApi.setFd = sym[typeof(tlsApi.setFd)](h, "SSL_set_fd")
    tlsApi.ctrl = sym[typeof(tlsApi.ctrl)](h, "SSL_ctrl")
    tlsApi.setHost = sym[typeof(tlsApi.setHost)](h, "SSL_set1_host")
    tlsApi.param = sym[typeof(tlsApi.param)](h, "SSL_get0_param")
    tlsApi.setIp = sym[typeof(tlsApi.setIp)](c, "X509_VERIFY_PARAM_set1_ip_asc")
    tlsApi.connect = sym[typeof(tlsApi.connect)](h, "SSL_connect")
    tlsApi.read = sym[typeof(tlsApi.read)](h, "SSL_read")
    tlsApi.write = sym[typeof(tlsApi.write)](h, "SSL_write")
    tlsApi.getError = sym[typeof(tlsApi.getError)](h, "SSL_get_error")
    tlsApi.verifyResult = sym[typeof(tlsApi.verifyResult)](h, "SSL_get_verify_result")
    tlsApi.verifyText = sym[typeof(tlsApi.verifyText)](c, "X509_verify_cert_error_string")
    tlsApi.errGet = sym[typeof(tlsApi.errGet)](c, "ERR_get_error")
    tlsApi.errClear = sym[typeof(tlsApi.errClear)](c, "ERR_clear_error")
    tlsApi.errText = sym[typeof(tlsApi.errText)](c, "ERR_error_string_n")
    tlsApi.method_client = sym[typeof(tlsApi.method_client)](h, "TLS_client_method")
  tlsApi

# ---- libcrypto: key derivation and RSA ----
type
  Keys* = object
    pbkdf2*: proc(pass: cstring, passLen: cint, salt: cstring, saltLen, iter: cint,
                  digest: pointer, keyLen: cint, output: ptr uint8): cint {.cdecl.}
    bioMem*: proc(buf: cstring, n: cint): pointer {.cdecl.}
    bioFree*: proc(b: pointer): cint {.cdecl.}
    readPubkey*: proc(b, x, cb, u: pointer): pointer {.cdecl.}
    pkeyFree*: proc(k: pointer) {.cdecl.}
    ctxNew*: proc(k, engine: pointer): pointer {.cdecl.}
    ctxFree*: proc(c: pointer) {.cdecl.}
    encryptInit*: proc(c: pointer): cint {.cdecl.}
    setPadding*: proc(c: pointer, pad: cint): cint {.cdecl.}
    encrypt*: proc(c: pointer, output: ptr uint8, outLen: ptr csize_t, data: cstring, n: csize_t): cint {.cdecl.}

var keysApi: Keys
proc keys*(): Keys =
  if keysApi.pbkdf2 == nil:
    let h = load(["libcrypto.so.3", "libcrypto.so", "libcrypto.3.dylib"])
    keysApi.bioMem = sym[typeof(keysApi.bioMem)](h, "BIO_new_mem_buf")
    keysApi.bioFree = sym[typeof(keysApi.bioFree)](h, "BIO_free")
    keysApi.readPubkey = sym[typeof(keysApi.readPubkey)](h, "PEM_read_bio_PUBKEY")
    keysApi.pkeyFree = sym[typeof(keysApi.pkeyFree)](h, "EVP_PKEY_free")
    keysApi.ctxNew = sym[typeof(keysApi.ctxNew)](h, "EVP_PKEY_CTX_new")
    keysApi.ctxFree = sym[typeof(keysApi.ctxFree)](h, "EVP_PKEY_CTX_free")
    keysApi.encryptInit = sym[typeof(keysApi.encryptInit)](h, "EVP_PKEY_encrypt_init")
    keysApi.setPadding = sym[typeof(keysApi.setPadding)](h, "EVP_PKEY_CTX_set_rsa_padding")
    keysApi.encrypt = sym[typeof(keysApi.encrypt)](h, "EVP_PKEY_encrypt")
    keysApi.pbkdf2 = sym[typeof(keysApi.pbkdf2)](h, "PKCS5_PBKDF2_HMAC")
  keysApi
