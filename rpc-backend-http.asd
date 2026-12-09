(defsystem "rpc-backend-http"
  :version "0.1.3"
  :description "HTTP POST JSON-RPC transport for rpc-protocol"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ("rpc-protocol" "rpc-protocol-json" "http-protocol"
               (:version "http-server-protocol" "0.8.0")
               "sse-protocol" "encoding-protocol")
  :properties (:cl-repo (:ci (:with ("dissect"))))
  :serial t
  :pathname "src"
  :components ((:file "package")
               (:file "backend"))
  :in-order-to ((test-op (test-op "rpc-backend-http/tests"))))

(defsystem "rpc-backend-http/tests"
  :depends-on ("rpc-backend-http"
               "http-server-backend-hunchentoot"
               "http-backend-async"
               "http-backend-dexador"
               "event-protocol"
               "rove"
               "usocket")
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "backend-test"))
  :perform (test-op (o c)
             (unless (symbol-call :rove :run c)
               (error "tests failed for ~A" (component-name c)))))
