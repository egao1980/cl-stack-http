(in-package #:cl-stack-http)

;;; Default JSON via json-protocol (jzon backend) + S-expression codecs
;;; for http-protocol serdes.

(defun encode-json (data)
  "Serialize DATA to a UTF-8 JSON string (stack-json / jzon)."
  (stack-json:encode data))

(defun decode-json (octets-or-string)
  "Parse JSON octets/string → Lisp (objects as hash-tables; null → :null)."
  (stack-json:decode octets-or-string))

(defun encode-sexp (data)
  "Serialize DATA with PRINT — readable, *READ-EVAL*-safe decode."
  (with-standard-io-syntax
    (let ((*print-case* :downcase)
          (*print-pretty* nil)
          (*print-circle* t)
          (*print-readably* t)
          (*package* (find-package :cl-user)))
      (prin1-to-string data))))

(defun %existing-keyword (name keywordp)
  "SEXP-PROTOCOL :UNKNOWN-SYMBOL handler: a keyword token reads as that
   keyword when it already exists; anything else is refused."
  (or (and keywordp (find-symbol name :keyword))
      (error 'sexp-protocol:sexp-unsafe-syntax :reason :unknown-symbol)))

(defun decode-sexp (octets-or-string &key symbols (unknown-symbol #'%existing-keyword)
                                       (max-depth 1000))
  "Read one datum from UTF-8 octets / a string with SEXP-PROTOCOL:SAFE-READ-SEXP:
   nothing is interned or evaluated, and size and depth are bounded. Numbers,
   strings, characters, lists, vectors, T and NIL read as usual. A keyword
   reads as itself when it exists already; other symbols need SYMBOLS (an
   allowlist) or UNKNOWN-SYMBOL (:string, :error or a function, as
   SAFE-READ-SEXP takes it). Anything refused signals
   SERDES-PROTOCOL:SERDES-DECODE-ERROR (SEXP-PROTOCOL:SEXP-UNSAFE-SYNTAX for
   unsafe syntax)."
  (sexp-protocol:safe-read-sexp octets-or-string
                                :symbols symbols
                                :unknown-symbol unknown-symbol
                                :max-depth max-depth))

(defmethod encode-http-data (data (type (eql :sexp)) content-type)
  (let* ((octets (encoding-protocol:encode (encode-sexp data)))
         (ct (or content-type "application/x-lisp; charset=utf-8")))
    (values octets ct (length octets))))

(defun %body-octets (body)
  (cond
    ((null body) #())
    ((typep body '(vector (unsigned-byte 8))) body)
    ((stringp body) (encoding-protocol:encode body))
    ((streamp body) (slurp-octets body))
    ((http-file-p body) (%body-octets (http-file-content body)))
    (t (error 'http-protocol-error
              :message (format nil "cannot decode body of type ~S" (type-of body))))))

(defmethod decode-http-data (body (type (eql :sexp)) content-type &key headers)
  (declare (ignore content-type headers))
  (decode-sexp (%body-octets body)))

(defun install-default-codecs (&key (json t) (sexp t))
  "Install JSON/sexp hooks into http-protocol dynamic registries.
   Safe to call multiple times. Returns T."
  (when json
    (setf *json-encoder* #'encode-json
          *json-decoder* #'decode-json)
    (setf *data-serializers* (acons :json #'encode-json
                                    (remove :json *data-serializers* :key #'car))
          *data-deserializers* (acons :json #'decode-json
                                      (remove :json *data-deserializers* :key #'car)))
    ;; Keep json-protocol's http hooks in sync when present.
    (ignore-errors (stack-json:install-http-json-hooks)))
  (when sexp
    (setf *data-serializers* (acons :sexp #'encode-sexp
                                    (remove :sexp *data-serializers* :key #'car))
          *data-deserializers* (acons :sexp #'decode-sexp
                                      (remove :sexp *data-deserializers* :key #'car))))
  t)

(defmacro with-default-codecs ((&key (json t) (sexp t)) &body body)
  "Bind JSON/sexp codecs dynamically around BODY (does not mutate globals)."
  `(let ((*json-encoder* (if ,json #'encode-json *json-encoder*))
         (*json-decoder* (if ,json #'decode-json *json-decoder*))
         (*data-serializers*
          (append (when ,json (list (cons :json #'encode-json)))
                  (when ,sexp (list (cons :sexp #'encode-sexp)))
                  *data-serializers*))
         (*data-deserializers*
          (append (when ,json (list (cons :json #'decode-json)))
                  (when ,sexp (list (cons :sexp #'decode-sexp)))
                  *data-deserializers*)))
     ,@body))

;; Install on load so :data-type :json / :sexp work out of the box.
(install-default-codecs)
