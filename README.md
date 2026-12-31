# cl-stack-http

requests / httpx-shaped HTTP client for Common Lisp — thin DX layer over
[`http-protocol`](https://github.com/egao1980/http-protocol) with platform-selectable
backends, JSON + S-expression serdes, and
[`cl-stack-pathlib`](https://github.com/egao1980/cl-stack-pathlib) upload/download.

Package: `cl-stack-http` (nick `stack-http`). **OCI: 0.2.0.**

## Layering (Python-shaped)

| Concern | Package |
|---------|---------|
| Wire client (urllib3 / httpx) | [`http-protocol`](https://github.com/egao1980/http-protocol) + backends |
| requests-like DX | **this package** |
| Wire `:basic` / `:bearer`, Digest, netrc, CLOS auth protocol | **this package** |
| OAuth2 get/refresh/scopes/PKCE/401 retry | [`cl-stack-oauth2`](https://github.com/egao1980/cl-stack-oauth2) **0.1.0** |
| JWT encode/decode/verify | [`cl-stack-jwt`](https://github.com/egao1980/cl-stack-jwt) **0.1.0** (jose) |

Auth CLOS protocol: `auth-object-p` / `prepare-auth` / `handle-auth-response`
(`src/auth-protocol.lisp`). Request/response hooks: `prepare-request` / `handle-response`
via `:client-class`.

Cookbook: [`cl-stack` docs/cookbooks/http-client.md](https://github.com/egao1980/cl-stack/blob/main/docs/cookbooks/http-client.md).

## Install

```lisp
(cl-repo:load-system "cl-stack-http" :version "0.2.0")
;; optional CE: http-encoding-chipz / http-encoding-brotli / http-encoding-zstd
```

OCI: `ghcr.io/egao1980/cl-systems/cl-stack-http:0.2.0`

Pins often used with this facade: `http-protocol` **0.4.3**, backends
`http-backend-async` **0.2.28** + `event-backend-libuv` **0.2.3** /
`http-backend-dexador` **0.1.5** / `http-backend-winhttp` **0.1.2**.

## Quick start

```lisp
(stack-http:with-backend (:auto)          ; :dexador / :async / :winhttp
  (stack-http:with-session (s :base-url "https://httpbin.org")
    (stack-http:session-get s "/get")
    (stack-http:session-post s "/post" :json '(("a" . 1)))
    (stack-http:response-json
     (stack-http:session-get s "/json"))))

;; pathlib upload / download
(stack-http:with-backend (:dexador)
  (stack-http:download "https://example.com/x.bin" #p"/tmp/x.bin" :overwrite t)
  (stack-http:upload #p"/tmp/x.bin" "https://httpbin.org/post" :as :files))

;; streaming
(stack-http:with-backend (:dexador)
  (stack-http:with-stream (r :get "https://example.com/")
    (stack-http:map-response-lines r #'print)))
```

## Backend selection

| Prefer | System | Notes |
|--------|--------|-------|
| `:auto` | platform order | Windows: winhttp → async → dexador. Elsewhere async → dexador, for blocking and `-async` calls. Async counts only when it has an event backend (libuv installed, or one you bound) |
| `:dexador` | `http-backend-dexador` | sync HTTP/1.1 |
| `:async` | `http-backend-async` | event-protocol; HTTP/2 when `http-protocol` asks |
| `:winhttp` | `http-backend-winhttp` | Windows; HTTP/2 via WinHTTP |

```lisp
(stack-http:ensure-http-backend :auto)
(stack-http:with-backend (:winhttp) …)
```

Off Windows `:auto` is async first for every call (#32): HTTP/2 when the
server offers it, one engine for blocking and `-async` calls. A blocking call
on the async backend runs on the client's I/O thread or a loop of its own;
loops on several threads at once are safe since
[event-backend-libuv#31](https://github.com/egao1980/event-backend-libuv/issues/31)
(test `auto-async-get-from-threads`). Dexador remains the fallback when the
async backend has no event backend. Before 0.3.0 blocking calls went dexador
first. Pass `:preferred :dexador` to keep that.

`:async` (explicit or picked by `:auto`) needs no event-loop setup:
`event-backend-libuv` is a dependency of `cl-stack-http`; when they are unset,
this facade sets `event-protocol:*event-backend*` and
`http-backend-async:*event-backend-maker*`. The maker returns the bound
`*event-backend*`, so a libev backend you bind is used instead. Your own maker
or `*event-backend*` is never replaced. A blocking call makes a loop for itself
and closes it; bind `event-protocol:*event-loop*` to run requests on your own
loop.

The default backends and `event-backend-libuv` are dependencies of
`cl-stack-http` (`http-backend-winhttp` on Windows), so they load with the
system and a request never runs `asdf:load-system` (inside a test-op that
would be a recursive `operate`, #38). `load-http-backend` remains the explicit
ASDF-load call.

`process-backend-uiop` is a dependency too (0.4.4+): `http-protocol` 0.17.0
loads no process backend, and needs one to read the Windows proxy settings (#52).

## Responses and conditions

One package for the requests-shaped surface: the `http-protocol` response
readers and conditions are re-exported (the same symbols), so
`stack-http:response-status` reads with a single colon.

| Kind | Symbols |
|------|---------|
| Response | `http-response` `response-status` `response-headers` `response-header` `response-body` `response-data` `response-url` `response-http-version` `response-cookies` `response-history` `response-request` `response-elapsed` `response-bytes-downloaded` `response-trailers` `body-stream` |
| DX | `response-text` `response-json` `response-content` `response-ok-p` `raise-for-status` `with-stream` `iter-lines` … |
| Conditions | `http-error` `http-protocol-error` `http-connection-error` `http-timeout-error` `http-tls-error` `http-redirect-error` `http-canceled` `http-incomplete-response` `http-status-error` (`http-status-error-status`, `http-status-error-response`) `http-client-error` `http-server-error` |
| Transport | `make-http-timeout` `make-http-retry` `make-secret` `reveal` `*http-backend*` (bound, it serves calls with no `:backend` / `:preferred`, ahead of `*preferred-backend*`) |

```lisp
(handler-case (stack-http:get "https://httpbin.org/status/404" :raise-for-status t)
  (stack-http:http-status-error (e)
    (stack-http:http-status-error-status e)))      ; => 404
```

## Serdes

On load, installs [`json-protocol`](https://github.com/egao1980/json-protocol)
(json-protocol, any backend) + readable S-exp codecs into `http-protocol`
`*json-encoder*` / `*data-serializers*`. JSON `null` → `:null`.

```lisp
(stack-http:post url :json ht)                 ; httpx json=
(stack-http:response-json res)
(stack-http:response-text res)                 ; charset-aware

(stack-http:post url :data '(1 2 3) :data-type :sexp)
(http-protocol:response-data res :sexp)
```

S-exp bodies are read with `sexp-protocol:safe-read-sexp` (0.4.0+): nothing is
interned or evaluated, size and depth are bounded. Keywords read as themselves
when they already exist; any other symbol, `pkg::x`, `#.` etc. signal
`serdes-protocol:serdes-decode-error`. `decode-sexp` takes `:symbols`,
`:unknown-symbol` and `:max-depth` to allow more. `charset=` names go through
`encoding-protocol:find-encoding`; an unknown one is NIL (UTF-8 is used).

## Path / files

Wire bodies stay FS-free (`http-file`). This package bridges pathlib:

- `path-http-file` / `coerce-files` — path → `http-file` (MIME via mime-protocol)
- httpx file tuples: `("name.txt" octets "text/plain")`
- `:slurp :auto` — memory on dexador, stream otherwise
- `download` / `download-many` / `upload` (+ `-async`) — streamed GET/POST with pathlib write/read
- `download` goes through `request` (auth, netrc, `:cert`, `:preferred`, … all apply). `:raise-for-status t` signals `http-status-error` on 4xx / 5xx and writes nothing. The body goes to a temporary file beside the target, renamed at the end: a failure part way leaves no file (0.4.0+)

## Session / auth / env

- default timeout **5s**, `:trust-env t` → system/env proxy + `~/.netrc`
- proxy precedence (requests-like): a request `:proxy` → the session's `:proxy` → the environment under `:trust-env`; `:trust-env nil` never reads `*_proxy` (0.2.1+)
- `:auth '(:basic u p)` / `:auth '(:bearer tok)` — wire (http-protocol)
- `:auth (digest-auth user pass)` — 401 Digest challenge retry (sync); `uri=` is the request target with its query (0.4.0+); the password is kept as an `http-protocol:secret`
- netrc (curl / Python `netrc` rules, 0.4.0+): `#` starts a comment only where a keyword is expected, so `password pa#ss` keeps its `#`; quoted tokens; `macdef` skipped. Passwords come back as `http-protocol:secret` (`http-protocol:reveal` for the string). Credentials go only to the netrc host; a redirect to another origin drops `Authorization`
- `:auth oauth2-auth` — load [`cl-stack-oauth2`](https://github.com/egao1980/cl-stack-oauth2)
- `:cert` → client cert paths on request `:extras`
- `response-elapsed` / `response-bytes-downloaded` after send (0.1.6+)
- `close-session` / `with-session` clears pool

## CLOS hooks

requests `hooks=` / httpx `event_hooks=` → specialize on a client mixin:

```lisp
(defclass logging-client (http-client) ())
(defmethod prepare-request ((c logging-client) request) … request)
(defmethod handle-response ((c logging-client) request response) … response)

(stack-http:with-session (s :preferred :async :client-class 'logging-client …)
  (stack-http:session-get s "/get"))
```

`send` / `send-async` `:around` invokes these for every `http-client`.
Auth stays on `prepare-auth` / `handle-auth-response`.

## Publish

The test workflow runs cl-repository's `test-system.yml`. It installs and
preloads `http-backend-dexador`, `http-backend-async` and
`event-backend-libuv`, and the test-op fails when Rove reports a failure.
Source publish to GHCR runs from this repo:

```bash
gh workflow run publish-checkout.yml -R egao1980/cl-stack-http
```

## License

MIT
