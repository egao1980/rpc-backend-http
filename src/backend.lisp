(in-package #:rpc-backend-http)

(defclass http-rpc-transport (rpc-protocol:rpc-transport)
  ((url :initarg :url :initform nil :accessor transport-url)
   (next-id :initform 0 :accessor transport-next-id)
   (headers :initarg :headers :initform nil :accessor transport-headers
            :documentation "Extra request headers (alist). Precedence over defaults.")))

(defun make-http-rpc-transport (&key url headers)
  (make-instance 'http-rpc-transport :url url :headers headers))

(defun use-http-rpc-transport (&key url headers)
  (setf rpc-protocol:*rpc-transport*
        (make-http-rpc-transport :url url :headers headers)))

(defun %request-headers (transport &key (accept "application/json"))
  "Defaults after extras. :ACCEPT wins over a transport-headers Accept."
  (let ((extras (remove "accept" (transport-headers transport)
                        :key #'car :test #'string-equal)))
    (append extras
            `(("content-type" . "application/json")
              ("accept" . ,accept)))))

(defun %ensure-http-backend ()
  (unless http-protocol:*http-backend*
    (error 'rpc-protocol:rpc-error
           :message "*http-backend* is nil — bind an http-protocol backend"
           :code rpc-protocol:+internal-error+)))

(defgeneric http-rpc-request-url (transport method)
  (:documentation "URL for METHOD on TRANSPORT. Default is TRANSPORT-URL.")
  (:method ((transport http-rpc-transport) method)
    (declare (ignore method))
    (or (transport-url transport)
        (error 'rpc-protocol:rpc-error
               :message "http RPC transport has no :url"
               :code rpc-protocol:+internal-error+))))

(defgeneric http-rpc-encode-body (transport method params &key id notify)
  (:documentation "Serialize the POST body. Default is JSON-RPC 2.0.")
  (:method ((transport http-rpc-transport) method params &key id notify)
    (if notify
        (rpc-protocol:encode-notification method params)
        (rpc-protocol:encode-request method params :id (or id 1)))))

(defgeneric http-rpc-decode-event (transport event)
  (:documentation "Decode one SSE event's data. Default is a JSON-RPC result
(RPC-PROTOCOL-JSON:RESPONSE-RESULT: RPC-ERROR for any bad shape).")
  (:method ((transport http-rpc-transport) event)
    (rpc-protocol-json:response-result (sse-protocol:sse-event-data event))))

(defun slurp-env-body (env)
  "Deprecated: HTTP-SERVER-PROTOCOL:REQUEST-BODY-TEXT, which this calls."
  (http-server-protocol:request-body-text env))

(defun %body-string (response)
  (let ((b (http-protocol:response-body response)))
    (if (or (stringp b) (vectorp b) (streamp b))
        (encoding-protocol:decode b :encoding :utf-8)
        "")))

(defun %call-handler (handler msg)
  "Run HANDLER on the checked request or notification MSG. → the wire answer, or
NIL for a notification. A handler's condition: RPC-PROTOCOL-JSON:ENCODE-CONDITION-RESPONSE
(no internal text unless RPC-PROTOCOL-JSON:*EXPOSE-INTERNAL-ERRORS*)."
  (multiple-value-bind (id has-id) (gethash "id" msg)
    (handler-case
        (let ((result (funcall handler (gethash "method" msg) (gethash "params" msg))))
          (and has-id (rpc-protocol:encode-response result :id id)))
      (error (c)
        (and has-id (rpc-protocol-json:encode-condition-response c :id id))))))

(defun %json-response (status wire)
  (list status '(:content-type "application/json; charset=utf-8") (list wire)))

(defun %dispatch (handler body)
  "The Clack response to the JSON-RPC BODY: one answer, a batch as an array,
204 when there is nothing to answer, 400 for a body that is not a request."
  (multiple-value-bind (kind value) (rpc-protocol-json:classify-request body)
    (ecase kind
      (:error (%json-response 400 value))
      ((:request :notification)
       (let ((answer (%call-handler handler value)))
         (if answer (%json-response 200 answer) '(204 () ()))))
      (:batch
       (let ((answers (loop for (item-kind item) in value
                            for answer = (if (eq item-kind :error)
                                             item
                                             (%call-handler handler item))
                            when answer collect answer)))
         (if answers
             (%json-response 200 (format nil "[~{~a~^,~}]" answers))
             '(204 () ())))))))

(defun %json-content-type-p (env)
  "True when ENV's Content-Type is application/json (parameters allowed)."
  (let ((value (getf env :content-type)))
    (and (stringp value)
         (let ((type (handler-case (mime-protocol:parse-media-type value)
                       (mime-protocol:mime-parse-error () nil))))
           (and type
                (string-equal "application" (mime-protocol:media-type-type type))
                (string-equal "json" (mime-protocol:media-type-subtype type)))))))

(defun %guarded-app (inner path allowed-hosts allowed-origins)
  "INNER (env body → response) behind the checks every app makes, in order: path
(404), POST (405), Host / Origin (403, MIDDLEWARE-CORS:WRAP-ORIGIN-GUARD),
Content-Type application/json (415), the body (HTTP-SERVER-PROTOCOL:REQUEST-BODY-TEXT:
413, 400, 415)."
  (let ((guarded (middleware-cors:wrap-origin-guard
                  (lambda (env)
                    (block app
                      (unless (%json-content-type-p env)
                        (return-from app
                          '(415 (:content-type "text/plain") ("Content-Type must be application/json"))))
                      (let ((body (handler-case (http-server-protocol:request-body-text env)
                                    (http-server-protocol:request-body-error (c)
                                      (return-from app
                                        (http-server-protocol:request-body-error-response c))))))
                        (funcall inner env body))))
                  :allowed-hosts allowed-hosts :allowed-origins allowed-origins)))
    (lambda (env)
      (cond ((and path (not (string= (or (getf env :path-info) "/") path)))
             '(404 (:content-type "text/plain") ("not found")))
            ((not (eq (getf env :request-method) :post))
             '(405 (:content-type "text/plain" :allow "POST") ("POST only")))
            (t (funcall guarded env))))))

(defun %authenticated (authenticate env)
  "The principal AUTHENTICATE (a function of the Clack ENV → principal or NIL)
finds for ENV; NIL without one."
  (and authenticate (funcall authenticate env)))

(defun make-rpc-app (handler &key (path nil) allowed-hosts allowed-origins authenticate)
  "Clack app: POST application/json JSON-RPC → JSON response.
   Refused before HANDLER runs: another PATH (404), not POST (405), a Host or
   Origin that does not name the server (403; ALLOWED-HOSTS, ALLOWED-ORIGINS as
   MIDDLEWARE-CORS:WRAP-ORIGIN-GUARD), a Content-Type other than application/json
   (415), a body error (HTTP-SERVER-PROTOCOL:REQUEST-BODY-TEXT: 413, 400, 415).
   The body: RPC-PROTOCOL-JSON:CLASSIFY-REQUEST; -32700 / -32600 answer 400, a
   batch answers an array, a notification (or a batch of them) 204. A handler's
   condition other than RPC-ERROR answers -32603 \"internal error\".
   AUTHENTICATE (0.3.0): a function of the Clack env → principal or NIL, called
   once per request after those checks; HANDLER runs with
   RPC-PROTOCOL:*RPC-PRINCIPAL* bound to its value (NIL without AUTHENTICATE:
   anonymous). NIL is served, not refused: put a gate in front to refuse."
  (%guarded-app (lambda (env body)
                  (let ((rpc-protocol:*rpc-principal* (%authenticated authenticate env)))
                    (%dispatch handler body)))
                path allowed-hosts allowed-origins))

(defun make-rpc-stream-app (handler &key (path nil) allowed-hosts allowed-origins authenticate)
  "Clack app: POST JSON-RPC → text/event-stream of JSON-RPC results.
   HANDLER may return a list of results (one SSE event each). Same checks as
   MAKE-RPC-APP; one request per POST (a batch is -32600, 400). A notification
   answers 204; a handler's condition answers a JSON error response.
   AUTHENTICATE and RPC-PROTOCOL:*RPC-PRINCIPAL* as in MAKE-RPC-APP."
  (%guarded-app
   (lambda (env body)
     (let ((rpc-protocol:*rpc-principal* (%authenticated authenticate env)))
       (multiple-value-bind (kind msg) (rpc-protocol-json:classify-request body :batch nil)
         (ecase kind
           (:error (%json-response 400 msg))
           (:notification
            (%call-handler handler msg)
            '(204 () ()))
           (:request
            (let ((id (gethash "id" msg)))
              (handler-case
                  (let* ((result (funcall handler (gethash "method" msg) (gethash "params" msg)))
                         (events (if (and result (listp result)) result (list result))))
                    (list 200
                          '(:content-type "text/event-stream; charset=utf-8"
                            :cache-control "no-cache")
                          (list (apply #'concatenate 'string
                                       (mapcar (lambda (ev)
                                                 (sse-protocol:encode-sse-event
                                                  (sse-protocol:make-sse-event
                                                   :data (rpc-protocol:encode-response ev :id id))))
                                               events)))))
                (error (c)
                  (%json-response 200 (rpc-protocol-json:encode-condition-response c :id id))))))))))
   path allowed-hosts allowed-origins))

(defun %ensure-http-server ()
  (or http-server-protocol:*http-server-backend*
      (progn
        (asdf:load-system "http-server-backend-hunchentoot")
        (funcall (find-symbol "USE-HUNCHENTOOT-BACKEND"
                              :http-server-backend-hunchentoot)))))

(defmethod rpc-protocol:backend-rpc-call
    ((transport http-rpc-transport) method params &key timeout id)
  (%ensure-http-backend)
  (let* ((id (or id (incf (transport-next-id transport))))
         (res (apply #'http:post (http-rpc-request-url transport method)
                     :content (http-rpc-encode-body transport method params :id id)
                     :headers (%request-headers transport)
                     (when timeout (list :timeout timeout)))))
    (unless (<= 200 (http-protocol:response-status res) 299)
      (error 'rpc-protocol:rpc-error
             :message (format nil "HTTP ~a" (http-protocol:response-status res))
             :code rpc-protocol:+internal-error+))
    (rpc-protocol-json:response-result (%body-string res))))

(defmethod rpc-protocol:backend-rpc-notify
    ((transport http-rpc-transport) method params)
  (%ensure-http-backend)
  (http:post (http-rpc-request-url transport method)
             :content (http-rpc-encode-body transport method params :notify t)
             :headers (%request-headers transport))
  t)

(defclass http-rpc-stream (rpc-protocol:rpc-stream)
  ((queue :initarg :queue :initform nil :accessor http-rpc-stream-queue)
   (reader :initarg :reader :initform nil :accessor %http-rpc-stream-reader
           :documentation "SSE-PROTOCOL:SSE-READER on the open response, or NIL.")
   (close-fn :initarg :close-fn :initform nil :accessor http-rpc-stream-close-fn)))

(defun %close-http-response (response)
  (ignore-errors
    (http-protocol:release-response-connection response :abort t)))

(defun %event-stream-p (response)
  (let ((ctype (http-protocol:response-header response "content-type")))
    (and (stringp ctype)
         (search "text/event-stream" ctype :test #'char-equal))))

(defmethod rpc-protocol:backend-rpc-call-stream
    ((transport http-rpc-transport) method params &key timeout id metadata)
  "An event stream stays open: each RPC-RECV reads the next event (0.2.0, #13),
   RPC-CLOSE or the end of the stream releases the response. A JSON answer is one
   result; the response is released whatever its shape."
  (declare (ignore metadata))
  (%ensure-http-backend)
  (let* ((id (or id (incf (transport-next-id transport))))
         (res (apply #'http:post (http-rpc-request-url transport method)
                     :content (http-rpc-encode-body transport method params :id id)
                     :headers (%request-headers transport
                                                :accept "text/event-stream")
                     :want-stream t
                     :accept-encoding nil
                     :decompress nil
                     (when timeout (list :timeout timeout))))
         (status (http-protocol:response-status res)))
    (unless (<= 200 status 299)
      (%close-http-response res)
      (error 'rpc-protocol:rpc-error
             :message (format nil "HTTP ~a" status)
             :code rpc-protocol:+internal-error+))
    (if (%event-stream-p res)
        (make-instance 'http-rpc-stream
                       :transport transport
                       :method method
                       :mode :call-stream
                       :reader (sse-protocol:make-sse-reader (http-protocol:body-stream res))
                       :close-fn (lambda () (%close-http-response res)))
        (let ((result (unwind-protect
                           (rpc-protocol-json:response-result (%body-string res))
                        (%close-http-response res))))
          (make-instance 'http-rpc-stream
                         :transport transport
                         :method method
                         :mode :call-stream
                         :queue (list result))))))

(defmethod rpc-protocol:backend-rpc-recv ((stream http-rpc-stream) &key timeout)
  "The next result: queued, else the next event read from the open response
(HTTP-RPC-DECODE-EVENT); :EOF at the end, which releases the response."
  (declare (ignore timeout))
  (let ((q (http-rpc-stream-queue stream))
        (reader (%http-rpc-stream-reader stream)))
    (cond
      (q
       (setf (http-rpc-stream-queue stream) (rest q))
       (first q))
      (reader
       (let ((event (sse-protocol:read-sse-event reader)))
         (cond (event
                (http-rpc-decode-event (rpc-protocol:rpc-stream-transport stream) event))
               (t
                (setf (%http-rpc-stream-reader stream) nil)
                (let ((fn (http-rpc-stream-close-fn stream)))
                  (when fn
                    (setf (http-rpc-stream-close-fn stream) nil)
                    (funcall fn)))
                :eof))))
      (t :eof))))

(defmethod rpc-protocol:backend-rpc-close ((stream http-rpc-stream) &key)
  (setf (%http-rpc-stream-reader stream) nil)
  (let ((fn (http-rpc-stream-close-fn stream)))
    (when fn
      (setf (http-rpc-stream-close-fn stream) nil)
      (funcall fn)))
  (call-next-method))

(defmethod rpc-protocol:backend-rpc-serve
    ((transport http-rpc-transport) handler &key (host "127.0.0.1") (port 8080)
                                              (path "/") allowed-hosts allowed-origins
                                              authenticate)
  "Serve MAKE-RPC-APP (all its checks, AUTHENTICATE included) on HOST:PORT."
  (%ensure-http-server)
  (http-server-protocol:serve (make-rpc-app handler :path path
                                                    :allowed-hosts allowed-hosts
                                                    :allowed-origins allowed-origins
                                                    :authenticate authenticate)
                              :host host :port port))

(use-http-rpc-transport)
