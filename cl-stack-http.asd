(defsystem "cl-stack-http"
  :version "0.4.4"
  :description "requests/httpx-like HTTP client over http-protocol (JSON/sexp, pathlib FS, selectable backends)"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ((:version "http-protocol" "0.17.0")
               "cl-stack-pathlib"
               (:version "json-protocol" "0.22.0")
               "sexp-protocol"
               "alexandria"
               "encoding-protocol"
               "crypto-protocol"
               "secrets-protocol"
               "crypto-backend-ironclad"
               "mime-protocol"
               ;; Default backends load as dependencies, not at request time (#38):
               ;; the :auto order can pick them inside a consumer's test-op.
               (:version "http-backend-dexador" "0.2.12")
               "http-backend-async"
               "event-backend-libuv"
               (:feature :win32 "http-backend-winhttp")
               ;; http-protocol reads the Windows proxy settings through it (#52).
               "process-backend-uiop"
               "quri")
  :properties
  (:cl-repo
   (:ci (;; http-backend-dexador comes through :depends-on: an
         ;; :with entry for it pulls dexador's (:version "uiop" "3.1.1") as a
         ;; package and fails with 403 (egao1980/cl-repository#171).
         :with ("http-backend-async" "event-backend-libuv")
         :load-before-test ("cl-stack-ssl" "http-protocol" "cl-stack-pathlib"
                            "http-backend-dexador" "http-backend-async"
                            "event-backend-libuv"))))
  :serial t
  :pathname "src"
  :components ((:file "package")
               (:file "backend")
               (:file "codecs")
               (:file "mime")
               (:file "path-io")
               (:file "auth")
               (:file "auth-protocol")
               (:file "hooks")
               (:file "response")
               (:file "facade")
               (:file "session"))
  :in-order-to ((test-op (test-op "cl-stack-http/tests"))))

(defsystem "cl-stack-http/tests"
  :depends-on ("cl-stack-http" (:version "rove-fixtures" "0.1.2")
               "process-protocol"
               "usocket" "bordeaux-threads" (:version "rove" "0.15.1"))
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "facade-surface-test")
               (:file "codecs-test")
               (:file "path-io-test")
               (:file "backend-test")
               (:file "session-test")
               (:file "hooks-test")
               (:file "stats-test")
               (:file "response-test")
               (:file "auth-test")
               (:file "dx-test")
               (:file "auto-async-edge-test")
               (:file "proxy-test")
               (:file "credentials-test"))
  :perform (test-op (o c)
                    (unless (symbol-call :rove :run c)
                      (error "tests failed for ~A" (component-name c)))))
