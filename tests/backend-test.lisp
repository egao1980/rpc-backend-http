(in-package #:rpc-backend-http/tests)

(defun %echo (method params)
  (cond
    ((equal method "echo") params)
    ((equal method "sum") (+ (elt params 0) (elt params 1)))
    ((equal method "tick") (list "a" "b" "c"))
    ((equal method "boom")
     (error 'rpc-protocol:rpc-error
            :code rpc-protocol:+internal-error+
            :message "nope"))
    (t (error 'rpc-protocol:rpc-method-not-found))))

(defun %free-port ()
  (let* ((sock (usocket:socket-listen "127.0.0.1" 0 :reuseaddress t))
         (port (usocket:get-local-port sock)))
    (usocket:socket-close sock)
    port))

(defun %bind-async-libuv ()
  "Return T after binding http-backend-async × libuv, or NIL if unusable."
  (handler-case
      (progn
        (asdf:load-system "event-backend-libuv")
        (let* ((maker (find-symbol "MAKE-LIBUV-BACKEND" :event-backend-libuv))
               (eb (funcall maker))
               (el (event-protocol:make-event-loop eb)))
          (setf http-backend-async:*event-backend-maker* (lambda () eb))
          (setf event-protocol:*event-backend* eb
                event-protocol:*event-loop* el
                http-protocol:*http-backend* (http-backend-async:make-async-backend))
          t))
    (error () nil)))

(defmacro with-live-http (&body body)
  "Hunchentoot server + http-backend-async × libuv, else dexador."
  `(progn
     (http-server-backend-hunchentoot:use-hunchentoot-backend)
     (if (%bind-async-libuv)
         (event-protocol:with-event-backend (event-protocol:*event-backend*)
           (event-protocol:with-event-loop-var (event-protocol:*event-loop*)
             ,@body))
         (let ((http-protocol:*http-backend*
                 (http-backend-dexador:make-dexador-backend)))
           ,@body))))

(defun %recv-all (stream)
  (unwind-protect
       (loop for ev = (rpc-protocol:rpc-recv stream)
             until (eq ev :eof)
             collect ev)
    (rpc-protocol:rpc-close stream)))

(deftest transport-class
  (ok (typep (rpc-backend-http:make-http-rpc-transport)
             'rpc-backend-http:http-rpc-transport)))

(deftest extra-headers
  (let ((tx (rpc-backend-http:make-http-rpc-transport
             :url "http://127.0.0.1/rpc"
             :headers '(("A2A-Version" . "1.0")
                        ("accept" . "application/json, text/event-stream")))))
    (ok (equal "1.0" (cdr (assoc "A2A-Version"
                                 (rpc-backend-http:transport-headers tx)
                                 :test #'string=))))))

(defun %env (body &key (host "127.0.0.1:8080") origin (content-type "application/json")
                    (path "/rpc"))
  "A Clack env for POST PATH with BODY, as a browser or client would send it."
  (let ((headers (make-hash-table :test 'equal)))
    (when host (setf (gethash "host" headers) host))
    (when origin (setf (gethash "origin" headers) origin))
    (when content-type (setf (gethash "content-type" headers) content-type))
    (list* :request-method :post
           :path-info path
           :url-scheme "http"
           :server-port 8080
           :raw-body body
           :headers headers
           (and content-type (list :content-type content-type)))))

(deftest make-rpc-app-in-process
  (let* ((app (rpc-backend-http:make-rpc-app #'%echo :path "/rpc"))
         (res (funcall app (%env (rpc-protocol:encode-request "echo" "hi" :id 1))))
         (msg (rpc-protocol:decode-message (first (third res)))))
    (ok (= 200 (first res)))
    (ok (equal "hi" (gethash "result" msg)))))

(deftest live-http-rpc
  (with-live-http
    (let ((port (%free-port)))
      (http-server-protocol:with-server
          (s (rpc-backend-http:make-rpc-app #'%echo :path "/rpc")
             :host "127.0.0.1" :port port)
        (sleep 0.2)
        (let ((tx (rpc-backend-http:make-http-rpc-transport
                   :url (format nil "http://127.0.0.1:~a/rpc" port))))
          (ok (equal "hi" (rpc-protocol:rpc-call "echo" "hi" :transport tx :id 1)))
          (ok (= 3 (rpc-protocol:rpc-call "sum" #(1 2) :transport tx :id 2)))
          (ok (signals (rpc-protocol:rpc-call "nope" nil :transport tx :id 3)
                       'rpc-protocol:rpc-error))
          (ok (rpc-protocol:rpc-notify "echo" "n" :transport tx)))))))

(deftest make-rpc-stream-app-in-process
  (let* ((app (rpc-backend-http:make-rpc-stream-app #'%echo :path "/rpc"))
         (res (funcall app (%env (rpc-protocol:encode-request "tick" nil :id 1)))))
    (ok (= 200 (first res)))
    (ok (search "text/event-stream" (getf (second res) :content-type)))
    (let ((events (with-input-from-string (s (first (third res)))
                    (sse-protocol:collect-sse-events s))))
      (ok (= 3 (length events)))
      (ok (equal "a" (gethash "result"
                              (rpc-protocol:decode-message
                               (sse-protocol:sse-event-data (first events)))))))))

(deftest live-http-rpc-stream
  (with-live-http
    (let ((port (%free-port)))
      (http-server-protocol:with-server
          (s (rpc-backend-http:make-rpc-stream-app #'%echo :path "/rpc")
             :host "127.0.0.1" :port port)
        (sleep 0.2)
        (let* ((tx (rpc-backend-http:make-http-rpc-transport
                    :url (format nil "http://127.0.0.1:~a/rpc" port)))
               (stream (rpc-protocol:rpc-call-stream "tick" nil :transport tx :id 1)))
          (ok (typep stream 'rpc-backend-http:http-rpc-stream))
          (ok (equal '("a" "b" "c") (%recv-all stream)))
          (ok (equal "hi" (first (%recv-all
                                  (rpc-protocol:rpc-call-stream
                                   "echo" "hi" :transport tx :id 2)))))
          (ok (signals (rpc-protocol:rpc-call-stream "boom" nil :transport tx :id 3)
                       'rpc-protocol:rpc-error)))))))

(deftest rpc-call-stream-needs-http-backend
  (let ((http-protocol:*http-backend* nil)
        (tx (rpc-backend-http:make-http-rpc-transport
             :url "http://127.0.0.1/rpc")))
    (ok (signals (rpc-protocol:rpc-call-stream "echo" "hi" :transport tx)
                 'rpc-protocol:rpc-error))))

(deftest body-limits-in-process
  ;; #8: bodies go through http-server-protocol's reader.
  (dolist (make (list #'rpc-backend-http:make-rpc-app #'rpc-backend-http:make-rpc-stream-app))
    (let ((app (funcall make #'%echo :path "/rpc")))
      (let ((http-server-protocol:*max-request-body-bytes* 8))
        (ok (eql 413 (first (funcall app (%env (rpc-protocol:encode-request "echo" "hi" :id 1)))))
            "over the limit: 413"))
      (ok (eql 400 (first (funcall app (%env (coerce #(123 255 125) '(vector (unsigned-byte 8)))))))
          "bad UTF-8: 400"))))

;;; #11: a cross-site POST is refused before the handler runs.

(defvar *calls* 0)

(defun %counting (method params)
  (incf *calls*)
  (%echo method params))

(defparameter +delete-everything+
  "{\"jsonrpc\":\"2.0\",\"method\":\"echo\",\"params\":\"x\",\"id\":1}")

(deftest-parametrize cross-site-post-refused
    ((host origin content-type allowed-origins status)
     :ids ("text-plain" "form" "no-content-type" "foreign-origin" "rebinding" "no-host"
           "look-alike" "null-origin" "same-origin" "no-origin" "json-charset"
           "listed-origin" "unlisted-origin")
     ("127.0.0.1:8080" nil "text/plain" nil 415)
     ("127.0.0.1:8080" nil "application/x-www-form-urlencoded" nil 415)
     ("127.0.0.1:8080" nil nil nil 415)
     ("127.0.0.1:8080" "https://evil.example" "application/json" nil 403)
     ("evil.example:8080" "http://evil.example:8080" "application/json" nil 403)
     (nil nil "application/json" nil 403)
     ("127.0.0.1" "http://127.0.0.1.evil.example" "application/json" nil 403)
     ("127.0.0.1:8080" "null" "application/json" nil 403)
     ("127.0.0.1:8080" "http://127.0.0.1:8080" "application/json" nil 200)
     ("localhost:8080" nil "application/json" nil 200)
     ("localhost:8080" nil "application/json; charset=utf-8" nil 200)
     ("localhost:8080" "https://app.example" "application/json" '("https://app.example") 200)
     ("localhost:8080" "https://evil.example" "application/json" '("https://app.example") 403))
  (dolist (make (list #'rpc-backend-http:make-rpc-app #'rpc-backend-http:make-rpc-stream-app))
    (let* ((*calls* 0)
           (app (funcall make #'%counting :path "/rpc" :allowed-origins allowed-origins))
           (res (funcall app (%env +delete-everything+ :host host :origin origin
                                                       :content-type content-type))))
      (ok (eql status (first res)) (format nil "~a / ~a / ~a -> ~a" host origin content-type
                                           (first res)))
      (ok (eql (if (eql status 200) 1 0) *calls*) "the handler runs only when allowed"))))

(deftest allowed-hosts-option
  (let ((app (rpc-backend-http:make-rpc-app #'%echo :path "/rpc" :allowed-hosts '("rpc.example"))))
    (ok (eql 200 (first (funcall app (%env +delete-everything+ :host "rpc.example:8080")))))
    (ok (eql 403 (first (funcall app (%env +delete-everything+ :host "other.example:8080")))))))

;;; #12: bodies that are not a request object are answered, not signalled.

(defun %answer (res)
  (let ((body (first (third res))))
    (and (stringp body) (plusp (length body)) (rpc-protocol:decode-message body))))

(defun %code (msg)
  (and (hash-table-p msg) (hash-table-p (gethash "error" msg))
       (gethash "code" (gethash "error" msg))))

(deftest-parametrize malformed-bodies
    ((body code)
     :ids ("truncated" "scalar" "empty-batch" "string" "method-number" "id-object")
     ("{\"jsonrpc\"" rpc-protocol:+parse-error+)
     ("42" rpc-protocol:+invalid-request+)
     ("[]" rpc-protocol:+invalid-request+)
     ("\"echo\"" rpc-protocol:+invalid-request+)
     ("{\"jsonrpc\":\"2.0\",\"method\":42,\"id\":1}" rpc-protocol:+invalid-request+)
     ("{\"jsonrpc\":\"2.0\",\"method\":\"echo\",\"id\":{}}" rpc-protocol:+invalid-request+))
  (dolist (make (list #'rpc-backend-http:make-rpc-app #'rpc-backend-http:make-rpc-stream-app))
    (let ((res (handler-case (funcall (funcall make #'%echo :path "/rpc") (%env body))
                 (error (c) (list :escaped (princ-to-string c))))))
      (ok (and (integerp (first res)) (< (first res) 500))
          (format nil "~a: answered below 500, got ~s" body (first res)))
      (ok (eql code (and (integerp (first res)) (%code (%answer res))))))))

(deftest batch-answered-as-an-array
  (let* ((app (rpc-backend-http:make-rpc-app #'%echo :path "/rpc"))
         (res (funcall app (%env "[{\"jsonrpc\":\"2.0\",\"method\":\"echo\",\"params\":\"a\",\"id\":1},{\"jsonrpc\":\"2.0\",\"method\":\"echo\",\"params\":\"n\"},{\"jsonrpc\":\"2.0\",\"method\":\"sum\",\"params\":[1,2],\"id\":2},7]")))
         (answers (%answer res)))
    (ok (eql 200 (first res)))
    (ok (and (vectorp answers) (= 3 (length answers))) "no answer for the notification")
    (when (and (vectorp answers) (= 3 (length answers)))
      (ok (equal "a" (gethash "result" (aref answers 0))))
      (ok (eql 3 (gethash "result" (aref answers 1))))
      (ok (eql rpc-protocol:+invalid-request+ (%code (aref answers 2))))))
  (let ((res (funcall (rpc-backend-http:make-rpc-stream-app #'%echo :path "/rpc")
                      (%env "[{\"jsonrpc\":\"2.0\",\"method\":\"echo\",\"id\":1}]"))))
    (ok (eql 400 (first res)) "the stream app takes one request")
    (ok (eql rpc-protocol:+invalid-request+ (%code (%answer res))))))

(deftest notification-is-204
  (let ((res (funcall (rpc-backend-http:make-rpc-app #'%echo :path "/rpc")
                      (%env (rpc-protocol:encode-notification "echo" "n")))))
    (ok (eql 204 (first res)))))

(deftest internal-errors-hide-their-text
  (flet ((leaky (method params)
           (declare (ignore method params))
           (error "secret /etc/passwd detail")))
    (dolist (make (list #'rpc-backend-http:make-rpc-app #'rpc-backend-http:make-rpc-stream-app))
      (let* ((res (funcall (funcall make #'leaky :path "/rpc")
                           (%env (rpc-protocol:encode-request "x" nil :id 3))))
             (msg (%answer res)))
        (ok (eql rpc-protocol:+internal-error+ (%code msg)))
        (ok (not (search "passwd" (first (third res)))))))))

;;; #13: the client.

(defun %fixed-app (text)
  (lambda (env)
    (declare (ignore env))
    (list 200 '(:content-type "application/json") (list text))))

(deftest client-bad-response-shapes-are-rpc-errors
  (with-live-http
    (dolist (text '("{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":\"boom\"}"
                    "[{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":1}]"
                    "42"))
      (let ((port (%free-port)))
        (http-server-protocol:with-server (s (%fixed-app text) :host "127.0.0.1" :port port)
          (sleep 0.2)
          (let ((tx (rpc-backend-http:make-http-rpc-transport
                     :url (format nil "http://127.0.0.1:~a/rpc" port))))
            (ok (eq :rpc-error
                    (handler-case (progn (rpc-protocol:rpc-call "x" nil :transport tx :id 1) :none)
                      (rpc-protocol:rpc-error () :rpc-error)
                      (error (c) (type-of c))))
                (format nil "rpc-call on ~a" text))
            (ok (eq :rpc-error
                    (handler-case (progn (rpc-protocol:rpc-call-stream "x" nil :transport tx :id 1)
                                    :none)
                      (rpc-protocol:rpc-error () :rpc-error)
                      (error (c) (type-of c))))
                (format nil "rpc-call-stream on ~a" text))))))))

(defvar *go* nil "Set by the test to let the streaming server go on.")

(defun %slow-stream-app (env)
  "Sends one event, waits for *GO* (at most 5 s), then two more."
  (declare (ignore env))
  (lambda (responder)
    (let ((writer (funcall responder '(200 (:content-type "text/event-stream")))))
      (flet ((event (n)
               (funcall writer (sse-protocol:encode-sse-event
                                (sse-protocol:make-sse-event
                                 :data (rpc-protocol:encode-response n :id 1))))))
        (event 1)
        (loop repeat 50 until *go* do (sleep 0.1))
        (event 2)
        (event 3)
        (funcall writer nil :close t)))))

(deftest call-stream-delivers-events-as-they-come
  (with-live-http
    (let ((port (%free-port)))
      (setf *go* nil)
      (http-server-protocol:with-server (s #'%slow-stream-app :host "127.0.0.1" :port port)
        (sleep 0.2)
        (let* ((tx (rpc-backend-http:make-http-rpc-transport
                    :url (format nil "http://127.0.0.1:~a/rpc" port)))
               (start (get-internal-real-time))
               (stream (rpc-protocol:rpc-call-stream "tick" nil :transport tx :id 1))
               (first-event (rpc-protocol:rpc-recv stream))
               (seconds (/ (- (get-internal-real-time) start) internal-time-units-per-second)))
          (setf *go* t)
          (ok (eql 1 first-event))
          (ok (< seconds 3) (format nil "the first event before the server goes on (~,2f s)" seconds))
          (ok (equal '(2 3) (%recv-all stream))))))))

;;; rpc-protocol#10: :authenticate binds rpc-protocol:*rpc-principal*.

(defun %header-principal (env)
  "Test authenticator: the X-Test-Principal header, NIL without one."
  (gethash "x-test-principal" (getf env :headers)))

(defun %whoami (method params)
  (declare (ignore method params))
  (or rpc-protocol:*rpc-principal* "anonymous"))

(defun %env-as (principal body)
  (let ((env (%env body)))
    (when principal
      (setf (gethash "x-test-principal" (getf env :headers)) principal))
    env))

(defun %result (res)
  (gethash "result" (rpc-protocol:decode-message (first (third res)))))

(deftest authenticate-binds-principal-in-process
  (let ((app (rpc-backend-http:make-rpc-app #'%whoami :path "/rpc"
                                                      :authenticate #'%header-principal))
        (request (rpc-protocol:encode-request "whoami" nil :id 1)))
    (ok (equal "alice" (%result (funcall app (%env-as "alice" request)))))
    (ok (equal "anonymous" (%result (funcall app (%env-as nil request))))))
  (testing "without :authenticate every caller is anonymous, header or not"
    (let ((app (rpc-backend-http:make-rpc-app #'%whoami :path "/rpc"))
          (rpc-protocol:*rpc-principal* "server-thread-value"))
      (ok (equal "anonymous"
                 (%result (funcall app (%env-as "alice" (rpc-protocol:encode-request
                                                         "whoami" nil :id 1))))))))
  (testing "the stream app binds it too"
    (let* ((app (rpc-backend-http:make-rpc-stream-app #'%whoami :path "/rpc"
                                                                :authenticate #'%header-principal))
           (res (funcall app (%env-as "bob" (rpc-protocol:encode-request "whoami" nil :id 1))))
           (events (with-input-from-string (s (first (third res)))
                     (sse-protocol:collect-sse-events s))))
      (ok (equal "bob" (gethash "result" (rpc-protocol:decode-message
                                          (sse-protocol:sse-event-data (first events)))))))))

(defvar *arrived* nil)
(defvar *release* nil)

(defun %principal-across-a-meeting (method params)
  "Both callers' handlers are in flight together: each reads the principal, waits
for the test to let them go on (at most 5 s), and reads it again."
  (declare (ignore method params))
  (let ((before rpc-protocol:*rpc-principal*))
    (stack-concurrency:signal-semaphore *arrived*)
    (stack-concurrency:wait-on-semaphore *release* :timeout 5)
    (list (or before "anonymous") (or rpc-protocol:*rpc-principal* "anonymous"))))

(defun %call-as (url principal)
  (let ((http-protocol:*http-backend* (http-backend-dexador:make-dexador-backend)))
    (rpc-protocol:rpc-call "whoami" nil
                           :id 1
                           :transport (rpc-backend-http:make-http-rpc-transport
                                       :url url
                                       :headers (and principal
                                                     (list (cons "X-Test-Principal" principal)))))))

(deftest live-concurrent-callers-see-their-own-principal
  (http-server-backend-hunchentoot:use-hunchentoot-backend)
  ;; Global values: the handlers run in the server's threads.
  (setf *arrived* (stack-concurrency:make-semaphore)
        *release* (stack-concurrency:make-semaphore))
  (let* ((port (%free-port))
         (url (format nil "http://127.0.0.1:~a/rpc" port))
         ;; Through rpc-serve: its options reach this backend (rpc-protocol 0.3.0).
         (server (rpc-protocol:rpc-serve #'%principal-across-a-meeting
                                         :transport (rpc-backend-http:make-http-rpc-transport)
                                         :port port :path "/rpc"
                                         :authenticate #'%header-principal)))
    (unwind-protect
         (progn
           (sleep 0.2)
           (let ((callers (loop for who in '("alice" "bob" nil)
                                collect (let ((who who))
                                          (stack-concurrency:make-thread
                                           (lambda () (%call-as url who))
                                           :name "rpc-principal caller")))))
             (ok (loop repeat 3
                       always (stack-concurrency:wait-on-semaphore *arrived* :timeout 5))
                 "three handlers in flight at once")
             (stack-concurrency:signal-semaphore *release* :count 3)
             (let ((answers (mapcar (lambda (th)
                                      (coerce (stack-concurrency:join-thread th :timeout 10)
                                              'list))
                                    callers)))
               (ok (equal '("alice" "alice") (first answers)))
               (ok (equal '("bob" "bob") (second answers)))
               (ok (equal '("anonymous" "anonymous") (third answers))))))
      (stack-concurrency:signal-semaphore *release* :count 3)
      (http-server-protocol:stop server))))
