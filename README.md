# rpc-backend-http

HTTP POST JSON-RPC transport for rpc-protocol.

Part of [cl-stack](https://github.com/egao1980/cl-stack) agent-wire ([brief](https://github.com/egao1980/cl-stack/blob/main/docs/capabilities/agent-wire.md)).

```lisp
(asdf:load-system "rpc-backend-http")

(http-server-protocol:with-server
    (s (rpc-backend-http:make-rpc-app
        (lambda (method params) (declare (ignore method)) params)
        :path "/rpc")
       :port 8080)
  (rpc-protocol:rpc-call "echo" "hi"
    :transport (rpc-backend-http:make-http-rpc-transport
                :url "http://127.0.0.1:8080/rpc")))

;; :call-stream — POST Accept: text/event-stream, :want-stream t
(let ((s (rpc-protocol:rpc-call-stream "tick" nil
           :transport (rpc-backend-http:make-http-rpc-transport
                       :url "http://127.0.0.1:8080/rpc"))))
  (loop for ev = (rpc-protocol:rpc-recv s)
        until (eq ev :eof)
        collect ev))
```

### Server checks (0.2.0)

`make-rpc-app` / `make-rpc-stream-app` refuse before the handler runs:

- Host / Origin not naming the server: 403 ([middleware-cors](https://github.com/egao1980/middleware-cors) `wrap-origin-guard`). Loopback names by default; `:allowed-hosts '("rpc.example")` / `:allowed-hosts :any` behind a proxy; `:allowed-origins '("https://app.example")`. Same keys on `rpc-serve`.
- Content-Type not `application/json`: 415 (no cross-site "simple" POST).
- A body that is not a request: 400 with -32700 / -32600 (`rpc-protocol-json:classify-request`). A batch gets an array; notifications 204.
- A handler error other than `rpc-error`: -32603 "internal error" (text only with `rpc-protocol-json:*expose-internal-errors*`).

### Who is calling (0.3.0)

`:authenticate` on `make-rpc-app`, `make-rpc-stream-app` and `rpc-serve`: a function of the Clack env → principal or `NIL`, called once per request after the checks above. The handler runs with `rpc-protocol:*rpc-principal*` bound to that value, in its own request thread. `NIL` (or no `:authenticate`) = anonymous; the call is still served. To refuse callers, put a gate in front of the app.

```lisp
(rpc-protocol:rpc-serve (lambda (method params)
                          (declare (ignore method params))
                          rpc-protocol:*rpc-principal*)
                        :transport (rpc-backend-http:make-http-rpc-transport)
                        :port 8080
                        :authenticate (lambda (env) (my-token-owner env)))
```

Client: any bad response shape signals `rpc-error`; `rpc-call-stream` hands each SSE event to `rpc-recv` as it arrives.

`sbcl --load scripts/live-http.lisp`

CI: canned [`cl-repository`](https://github.com/egao1980/cl-repository) (`test-system.yml` / `setup-client` + `ci`). Deps from `ghcr.io/egao1980/cl-systems`.

## Changes

- 0.3.1: the 415 check is `http-server-protocol:request-body-text :require-type` (415 answer from `request-body-error-response`); own content-type helper and the mime-protocol dependency gone (#18). Needs http-server-protocol 0.10.0.
- 0.3.0: `:authenticate` binds `rpc-protocol:*rpc-principal*` around the handler (#15, rpc-protocol#10). Needs rpc-protocol 0.3.0.
- 0.2.0: Host / Origin guard (403), Content-Type check (415) (#11); request checks and batches from rpc-protocol-json, internal error text hidden (#12); `rpc-call-stream` reads events as they come, responses always released, bad responses are `rpc-error` (#13). Breaking: in-process callers must send Host and `Content-Type: application/json`.

## License

MIT
