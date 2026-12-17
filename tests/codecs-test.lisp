(in-package #:cl-stack-http/tests)

(deftest json-roundtrip
  (install-default-codecs)
  (let* ((data (alexandria:alist-hash-table
                '(("a" . 1) ("b" . "x") ("z" . :null)) :test #'equal))
         (wire (encode-json data))
         (back (decode-json wire)))
    (ok (search "\"a\"" wire))
    (ok (= 1 (gethash "a" back)))
    (ok (string= "x" (gethash "b" back)))
    (ok (eq :null (gethash "z" back)))))

(deftest json-via-http-protocol-serdes
  (install-default-codecs)
  (multiple-value-bind (octets ct len)
      (encode-http-data '(("ok" . t)) :json nil)
    (declare (ignore len))
    (ok (search "application/json" ct :test #'char-equal))
    (let ((val (decode-http-data octets :json ct)))
      (ok (gethash "ok" val)))))

(deftest sexp-roundtrip
  (let* ((data '(:foo 1 :bar ("a" "b")))
         (wire (encode-sexp data))
         (back (decode-sexp wire)))
    (ok (equal data back)))
  (multiple-value-bind (octets ct len)
      (encode-http-data '(1 2 3) :sexp nil)
    (declare (ignore len))
    (ok (search "x-lisp" ct :test #'char-equal))
    (ok (equal '(1 2 3) (decode-http-data octets :sexp ct)))))

;;; cl-stack-http#40: response text never interns and the reader is bounded.

(deftest-parametrize sexp-decode-refuses-unsafe-input
    ((body name package)
     ("(zzqx-sexp-sym-40 1)" "ZZQX-SEXP-SYM-40" :cl-user)
     ("(1 cl-stack-http::zzqx-internal-new-40)" "ZZQX-INTERNAL-NEW-40" :cl-stack-http)
     ("(:zzqx-keyword-new-40 1)" "ZZQX-KEYWORD-NEW-40" :keyword)
     ("#200000000*1" nil nil)
     ("#.(error \"boom\")" nil nil))
  (ok (signals (decode-sexp body) 'serdes-protocol:serdes-decode-error))
  (when name
    (ok (null (find-symbol name package))
        (format nil "~A::~A not interned" package name))))

(deftest sexp-decode-reads-data
  (ok (equal '(1 "a" (2.5d0 :foo) t nil) (decode-sexp "(1 \"a\" (2.5d0 :foo) t nil)")))
  (ok (equal '(1 2) (decode-sexp (%octets "(1 2)")))))

(deftest charset-interns-nothing
  (let ((name "ZZQX-CHARSET-40"))
    (ok (null (charset-from-content-type "text/plain; charset=zzqx-charset-40")))
    (ok (null (find-symbol name :keyword)))
    (ok (eq :utf-8 (charset-from-content-type "text/plain; charset=\"UTF-8\"")))
    (ok (eq :iso-8859-1 (charset-from-content-type "text/html;charset=latin1")))))
