;;;; Loopback tests from the 2026-12-17 review (cl-stack#892): Digest signs
;;;; the request target (#39), server text interns nothing (#40), DOWNLOAD
;;;; honours :RAISE-FOR-STATUS and auth and never leaves a partial file (#41),
;;;; netrc credentials stay on their host (#42). No outside network.

(in-package #:cl-stack-http/tests)

(defun %crlf-join (lines)
  (format nil "~{~A~C~C~}"
          (loop for line in lines collect line collect #\Return collect #\Newline)))

(defun %raw-response (status &key headers (body "") content-length)
  "An HTTP/1.1 response with Connection: close. CONTENT-LENGTH overrides the
   real body length (a short body)."
  (concatenate 'string
               (%crlf-join (append (list (format nil "HTTP/1.1 ~D X" status)
                                         (format nil "Content-Length: ~D"
                                                 (or content-length (length body)))
                                         "Connection: close")
                                   headers
                                   (list "")))
               body))

(defun %head-line (head)
  "The request line of HEAD."
  (subseq head 0 (or (search (string #\Return) head) (length head))))

(defun %head-target (head)
  "The request target on the request line of HEAD."
  (let* ((line (%head-line head))
         (a (1+ (position #\Space line)))
         (b (position #\Space line :start a)))
    (subseq line a b)))

(defun %head-header (head name)
  "Value of header NAME in HEAD, or NIL."
  (let ((prefix (format nil "~C~C~A:" #\Return #\Newline name)))
    (let ((pos (search prefix head :test #'char-equal)))
      (when pos
        (let* ((start (+ pos (length prefix)))
               (end (search (string #\Return) head :start2 start)))
          (string-trim " " (subseq head start end)))))))

(defun %scripted-origin (responder)
  "Loopback origin on 127.0.0.1. Each request head is recorded and answered
   with (FUNCALL RESPONDER head port), a raw response string, after which
   the connection closes. → (values port heads-fn stop-fn)."
  (let* ((server (usocket:socket-listen "127.0.0.1" 0
                                        :reuse-address t :backlog 64
                                        :element-type '(unsigned-byte 8)))
         (port (usocket:get-local-port server))
         (stopping (list nil))
         (heads (list nil))
         (lock (bt:make-lock "cl-stack-http scripted origin")))
    (labels ((serve (client)
               (handler-case
                   (unwind-protect
                        (let* ((stream (usocket:socket-stream client))
                               (head (%read-request-head stream)))
                          (when head
                            (bt:with-lock-held (lock) (push head (car heads)))
                            (write-sequence (%octets (funcall responder head port)) stream)
                            (finish-output stream)))
                     (ignore-errors (usocket:socket-close client)))
                 (error () nil)))
             (accept-loop ()
               (handler-case
                   (loop (let ((client (usocket:socket-accept server)))
                           (when (car stopping)
                             (ignore-errors (usocket:socket-close client))
                             (return))
                           (bt:make-thread (lambda () (serve client))
                                           :name "cl-stack-http scripted conn")))
                 (error () nil))))
      (let ((acceptor (bt:make-thread #'accept-loop
                                      :name "cl-stack-http scripted origin")))
        (values port
                (lambda () (bt:with-lock-held (lock) (reverse (car heads))))
                (lambda ()
                  (setf (car stopping) t)
                  (when (bt:thread-alive-p acceptor)
                    (ignore-errors
                     (usocket:socket-close (usocket:socket-connect "127.0.0.1" port))))
                  (ignore-errors (bt:join-thread acceptor))
                  (ignore-errors (usocket:socket-close server))))))))

(defmacro with-scripted-origin ((port heads) responder &body body)
  (let ((stop (gensym "STOP")))
    `(multiple-value-bind (,port ,heads ,stop) (%scripted-origin ,responder)
       (declare (ignorable ,heads))
       (unwind-protect (progn ,@body) (funcall ,stop)))))

(defun %credential-test-backends ()
  "dexador, and async when its stack is installed."
  (remove nil (list :dexador (and (%async-stack-installed-p) :async))))

;;; --- #39: Digest signs the request target -------------------------------

(defparameter +digest-challenge+
  "WWW-Authenticate: Digest realm=\"r\", nonce=\"n0\", qop=\"auth\", algorithm=SHA-256")

(defun %digest-responder (head port)
  "401 Digest until the request carries Authorization, then 200 ok."
  (declare (ignore port))
  (if (%head-header head "authorization")
      (%raw-response 200 :body "ok")
      (%raw-response 401 :headers (list +digest-challenge+) :body "no")))

(defun %digest-param (header name)
  "Value of NAME=\"v\" or NAME=v in a Digest Authorization HEADER."
  (let* ((key (format nil "~A=" name))
         (pos (loop for start = 0 then (1+ p)
                    for p = (search key header :start2 start)
                    while p
                    when (or (zerop p) (member (char header (1- p)) '(#\Space #\,)))
                      return p)))
    (when pos
      (let ((start (+ pos (length key))))
        (if (char= #\" (char header start))
            (subseq header (1+ start) (position #\" header :start (1+ start)))
            (subseq header start (or (position #\, header :start start)
                                     (length header))))))))

(deftest digest-uri-is-the-request-target
  (dolist (backend (%credential-test-backends))
    (with-scripted-origin (port heads) #'%digest-responder
      (let* ((res (get (format nil "http://127.0.0.1:~D/a/b?x=1&y=2" port)
                       :params '(("z" . "3"))
                       :auth (digest-auth "u" "p w")
                       :preferred backend :trust-env nil :timeout 5))
             (retry (second (funcall heads)))
             (auth (and retry (%head-header retry "authorization"))))
        (testing (format nil "~(~A~): uri= on a query and :params" backend)
          (ok (= 200 (response-status res)))
          (ok auth "the retry carries Authorization")
          (ok (equal "/a/b?x=1&y=2&z=3" (%head-target retry))
              (format nil "request target ~S" (and retry (%head-target retry))))
          (ok (equal (%head-target retry) (%digest-param auth "uri"))
              (format nil "uri= ~S" (%digest-param auth "uri"))))
        (testing (format nil "~(~A~): the response covers the query" backend)
          (let ((expected (compute-digest-authorization
                           "u" "p w" :get (%head-target retry)
                           (list :realm "r" :nonce "n0" :qop "auth"
                                 :algorithm "SHA-256")
                           :nc (%digest-param auth "nc")
                           :cnonce (%digest-param auth "cnonce"))))
            (ok (equal (%digest-param expected "response")
                       (%digest-param auth "response")))))))))

(deftest digest-challenge-interns-nothing
  (let ((name "ZZQX-CL-STACK-HTTP-DIGEST-PARAM-39"))
    (ok (null (find-symbol name :keyword)))
    (with-scripted-origin (port heads)
        (lambda (head port)
          (declare (ignore port))
          (if (%head-header head "authorization")
              (%raw-response 200 :body "ok")
              (%raw-response 401 :headers (list (format nil "~A, ~(~A~)=1"
                                                        +digest-challenge+ name)))))
      (let ((res (get (format nil "http://127.0.0.1:~D/" port)
                      :auth (digest-auth "u" "p")
                      :preferred :dexador :trust-env nil :timeout 5)))
        (ok (= 200 (response-status res)))
        (ok (null (find-symbol name :keyword)) "no keyword for an unknown parameter")))))

(deftest digest-auth-prints-no-password
  (let ((auth (digest-auth "u" "hunter2-39")))
    (ok (digest-auth-p auth))
    (ok (null (search "hunter2-39" (prin1-to-string auth))))))

;;; --- #41: DOWNLOAD ---------------------------------------------------------

(defun %directory-files (dir)
  (mapcar #'file-namestring (uiop:directory-files dir)))

(defmacro with-download-directory ((dir) &body body)
  `(path:with-temp-directory (,dir :filesystem (path:local-filesystem))
     (let ((,dir (uiop:ensure-directory-pathname (path:path-pathname ,dir))))
       ,@body)))

(deftest download-raise-for-status-leaves-no-file
  (dolist (backend (%credential-test-backends))
    (testing (format nil "~(~A~): 404 with :raise-for-status t" backend)
      (with-download-directory (dir)
        (with-scripted-origin (port heads)
            (lambda (head port)
              (declare (ignore head port))
              (%raw-response 404 :body "not here"))
          (let ((dest (merge-pathnames "out.bin" dir)))
            (ok (signals (download (format nil "http://127.0.0.1:~D/missing" port) dest
                                   :raise-for-status t :preferred backend
                                   :trust-env nil :timeout 5)
                         'http-status-error))
            (ok (null (%directory-files dir))
                (format nil "files left: ~S" (%directory-files dir)))))))
    (testing (format nil "~(~A~): 404 without :raise-for-status still saves" backend)
      (with-download-directory (dir)
        (with-scripted-origin (port heads)
            (lambda (head port)
              (declare (ignore head port))
              (%raw-response 404 :body "not here"))
          (let ((dest (merge-pathnames "out.bin" dir)))
            (multiple-value-bind (path res)
                (download (format nil "http://127.0.0.1:~D/missing" port) dest
                          :preferred backend :trust-env nil :timeout 5)
              (declare (ignore path))
              (ok (= 404 (response-status res)))
              (ok (equal '("out.bin") (%directory-files dir))))))))))

(deftest download-ok-writes-the-file
  (dolist (backend (%credential-test-backends))
    (testing (format nil "~(~A~): 200 body lands under the final name only" backend)
      (with-download-directory (dir)
        (with-scripted-origin (port heads)
            (lambda (head port)
              (declare (ignore head port))
              (%raw-response 200 :body "payload"))
          (let ((dest (merge-pathnames "out.bin" dir)))
            (download (format nil "http://127.0.0.1:~D/f" port) dest
                      :raise-for-status t :preferred backend
                      :trust-env nil :timeout 5)
            (ok (equal '("out.bin") (%directory-files dir)))
            (ok (equal "payload" (uiop:read-file-string dest)))
            (let ((nested (merge-pathnames "a/b/out.bin" dir)))
              (download (format nil "http://127.0.0.1:~D/f" port) nested
                        :preferred backend :trust-env nil :timeout 5)
              (ok (equal "payload" (uiop:read-file-string nested))
                  "create-parents makes a/b/"))))))))

(deftest download-short-body-leaves-no-file
  (dolist (backend (remove :dexador (%credential-test-backends)))
    ;; dexador reports no short body yet (http-backend-dexador#58).
    (testing (format nil "~(~A~): connection closed mid-body" backend)
      (with-download-directory (dir)
        (with-scripted-origin (port heads)
            (lambda (head port)
              (declare (ignore head port))
              (%raw-response 200 :body (make-string (* 4 *http-stream-buffer-size*)
                                                    :initial-element #\x)
                                 :content-length (* 8 *http-stream-buffer-size*)))
          (let ((dest (merge-pathnames "out.bin" dir)))
            (ok (signals (download (format nil "http://127.0.0.1:~D/f" port) dest
                                   :preferred backend :trust-env nil :timeout 5)
                         'error))
            (ok (null (%directory-files dir))
                (format nil "files left: ~S" (%directory-files dir)))))))))

(deftest download-runs-digest-auth
  (dolist (backend (%credential-test-backends))
    (testing (format nil "~(~A~): download answers a Digest challenge" backend)
      (with-download-directory (dir)
        (with-scripted-origin (port heads) #'%digest-responder
          (let ((dest (merge-pathnames "out.bin" dir)))
            (multiple-value-bind (path res)
                (download (format nil "http://127.0.0.1:~D/f?q=1" port) dest
                          :auth (digest-auth "u" "p") :raise-for-status t
                          :preferred backend :trust-env nil :timeout 5)
              (declare (ignore path))
              (ok (= 200 (response-status res)))
              (ok (equal "ok" (uiop:read-file-string dest))))))))))

;;; --- #42: netrc credentials stay on their host ------------------------------

(defun %call-with-netrc (text thunk)
  "THUNK with HOME pointing at a temporary directory whose .netrc holds TEXT."
  (let ((saved (uiop:getenv "HOME")))
    (uiop:with-temporary-file (:pathname marker :prefix "netrc-home-")
      (let ((home (uiop:ensure-directory-pathname
                   (format nil "~A.d" (namestring marker)))))
        (ensure-directories-exist home)
        (with-open-file (out (merge-pathnames ".netrc" home) :direction :output
                                                             :if-exists :supersede)
          (write-string text out))
        (unwind-protect
             (progn (setf (uiop:getenv "HOME") (namestring home))
                    (funcall thunk))
          (setf (uiop:getenv "HOME") (or saved ""))
          (uiop:delete-directory-tree home :validate t :if-does-not-exist :ignore))))))

(deftest netrc-credentials-not-sent-to-another-host
  #+(or windows win32) (skip "HOME does not name the netrc directory on Windows")
  #-(or windows win32)
  (dolist (backend (%credential-test-backends))
    (with-scripted-origin (other-port other-heads)
        (lambda (head port)
          (declare (ignore head port))
          (%raw-response 200 :body "other"))
      (with-scripted-origin (port heads)
          (lambda (head port)
            (declare (ignore head port))
            (%raw-response 302 :headers (list (format nil "Location: http://localhost:~D/landed"
                                                      other-port))))
        (%call-with-netrc
         "machine 127.0.0.1 login bob password pa#ss-42
"
         (lambda ()
           (%call-with-proxy-environment
            nil
            (lambda ()
              (let ((res (get (format nil "http://127.0.0.1:~D/start" port)
                              :preferred backend :trust-env t :timeout 5)))
                (testing (format nil "~(~A~): netrc for 127.0.0.1, redirect to localhost"
                                 backend)
                  (ok (= 200 (response-status res)))
                  (ok (equal (format nil "Basic ~A"
                                     (encoding-protocol:encode
                                      (%octets "bob:pa#ss-42") :encoding :base64))
                             (%head-header (first (funcall heads)) "authorization"))
                      "the netrc host gets the whole password")
                  (ok (null (%head-header (first (funcall other-heads)) "authorization"))
                      (format nil "the other host saw ~S"
                              (first (funcall other-heads))))))))))))))
