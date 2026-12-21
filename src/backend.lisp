(in-package #:cl-stack-http)

;;; Platform-selectable http-protocol backends.
;;; The default backends and event-backend-libuv are dependencies of cl-stack-http
;;; (#38); only the explicit LOAD-HTTP-BACKEND runs ASDF at request time.

(defvar *preferred-backend* :auto
  "Default backend keyword for ENSURE-HTTP-BACKEND.
   :auto | :dexador | :async | :winhttp | an HTTP-BACKEND instance.")

(defparameter *backend-systems*
  '((:dexador . "http-backend-dexador")
    (:async . "http-backend-async")
    (:winhttp . "http-backend-winhttp"))
  "Keyword → ASDF system name.")

(defun %backend-system (name)
  (or (cdr (assoc name *backend-systems*))
      (error 'http-protocol-error
             :message (format nil "unknown backend keyword ~S" name))))

(defun %ensure-system-loaded (system)
  "ASDF-load SYSTEM unless it is already loaded. Only the explicit
   LOAD-HTTP-BACKEND calls this: ENSURE-HTTP-BACKEND uses the default
   backends declared as dependencies of cl-stack-http (#38), so a request
   never runs ASDF itself (inside a test-op it would be a recursive OPERATE)."
  (unless (asdf:component-loaded-p system)
    (asdf:load-system system))
  system)

(defun load-http-backend (name)
  "ASDF-load the system for NAME (:dexador|:async|:winhttp) unless it is
   already loaded. Returns NAME. The backends ENSURE-HTTP-BACKEND can pick are
   dependencies of cl-stack-http; this explicit call is the only place the
   facade may run ASDF at request time."
  (%ensure-system-loaded (%backend-system name))
  name)

(defun %soft-symbol (name package)
  "Symbol NAME in PACKAGE, or NIL when PACKAGE is not loaded."
  (let ((p (find-package package)))
    (and p (find-symbol name p))))

(defun %wire-async-event-context ()
  "Give http-backend-async an event backend, so (with-backend (:async) (get …))
   needs no manual wiring (#27). A blocking SEND takes the bound
   event-protocol:*event-backend* + *event-loop*, or else makes a fresh loop
   from http-backend-async:*event-backend-maker*; nothing set the maker, so it
   signalled \"No event loop\".

   event-backend-libuv is a dependency of cl-stack-http (#38), loaded with it.
   When unset, sets event-protocol:*event-backend* to a libuv backend and the
   maker to a thunk returning the bound event-protocol:*event-backend* (libuv
   when nothing is bound). A caller's own *event-backend* or maker is never
   replaced. Returns true when a blocking SEND can find an event backend."
  (let* ((maker (%soft-symbol "*EVENT-BACKEND-MAKER*" :http-backend-async))
         (eb (%soft-symbol "*EVENT-BACKEND*" :event-protocol))
         (el (%soft-symbol "*EVENT-LOOP*" :event-protocol))
         (make-libuv (%soft-symbol "MAKE-LIBUV-BACKEND" :event-backend-libuv))
         (libuv-p (and make-libuv (fboundp make-libuv))))
    (when (and libuv-p eb (null (symbol-value eb)))
      (setf (symbol-value eb) (funcall make-libuv)))
    (when (and maker eb (null (symbol-value maker))
               (or libuv-p (symbol-value eb)))
      (setf (symbol-value maker)
            (lambda ()
              (or (symbol-value eb)
                  (and libuv-p (funcall make-libuv))
                  (error 'http-protocol-error
                         :message "http-backend-async: no event backend (install event-backend-libuv or bind event-protocol:*event-backend*)")))))
    (and maker
         (or (symbol-value maker)
             (and eb el (symbol-value eb) (symbol-value el)))
         t)))

(defun %try-make-backend (name &key auto)
  "Construct the backend for NAME when its system is loaded, or NIL when
   unavailable / unsupported. The :auto backends load as dependencies of
   cl-stack-http (#38), not at request time. AUTO (the :auto order): :async
   counts as available only when it can find an event backend
   (%WIRE-ASYNC-EVENT-CONTEXT); an explicit :async is made either way, for a
   caller who binds its own event loop."
  (if (not (asdf:component-loaded-p (%backend-system name)))
      nil
      (handler-case
          (ecase name
            (:dexador
             (funcall (find-symbol "MAKE-DEXADOR-BACKEND" :http-backend-dexador)))
            (:async
             (when (or (%wire-async-event-context) (not auto))
               (funcall (find-symbol "MAKE-ASYNC-BACKEND" :http-backend-async))))
            (:winhttp
             (funcall (find-symbol "MAKE-WINHTTP-BACKEND" :http-backend-winhttp))))
        (error (e)
          (when (typep e 'unsupported-operation)
            (return-from %try-make-backend nil))
          ;; Missing optional event backend / platform stub — treat as unavailable.
          (warn "cl-stack-http: backend ~S unavailable: ~A" name e)
          nil))))

(defun %auto-backend-order (&optional async)
  "Platform preference for :auto (README backend table); ENSURE-HTTP-BACKEND
   takes the first one available, and skips async when it has no event
   backend. Windows: winhttp → async → dexador.

   Elsewhere async → dexador for blocking and ASYNC calls alike (#32).
   Blocking calls went dexador first while libuv loops on several threads
   corrupted event-backend-libuv's handle tables (event-backend-libuv#31,
   fixed). ASYNC and this one function stay for the logic-family migration
   (#31)."
  #+win32 (progn async '(:winhttp :async :dexador))
  #-win32 (progn async '(:async :dexador)))

(defun %ensure-http-backend (prefer async)
  "ENSURE-HTTP-BACKEND with the :auto order for blocking calls, or with ASYNC
   true the order for -ASYNC calls (see %AUTO-BACKEND-ORDER)."
  (cond
   ((http-backend-p prefer) prefer)
   ((null prefer)
    (or *http-backend* (%ensure-http-backend :auto async)))
   ((eq prefer :auto)
    (or (loop for name in (%auto-backend-order async)
              for b = (%try-make-backend name :auto t)
              when b return b)
        (error 'http-protocol-error
               :message "no http backend available (tried auto order)")))
   ((keywordp prefer)
    (or (%try-make-backend prefer)
        (error 'http-protocol-error
               :message (format nil "backend ~S unavailable" prefer))))
   (t (error 'http-protocol-error
             :message (format nil "invalid backend prefer ~S" prefer)))))

(defun %default-preference ()
  "What a call with no :BACKEND or :PREFERRED uses: a bound *HTTP-BACKEND*
   (http-protocol's own default), else *PREFERRED-BACKEND* (#33). An
   explicit :PREFERRED, :BACKEND or WITH-BACKEND still wins over it."
  (or *http-backend* *preferred-backend*))

(defun ensure-http-backend (&optional (prefer (%default-preference)))
  "Return an HTTP-BACKEND for blocking calls from the backends loaded as
   dependencies. PREFER defaults to a bound *HTTP-BACKEND*, else
   *PREFERRED-BACKEND*.

   PREFER — :auto (platform order, see %AUTO-BACKEND-ORDER: async first
   off Windows), :dexador, :async, :winhttp, an HTTP-BACKEND instance, or
   NIL → *HTTP-BACKEND* then :auto. REQUEST-ASYNC resolves :auto async first.
   :async (explicit, or chosen by :auto) also wires an event backend, so
   blocking calls need no event loop."
  (%ensure-http-backend prefer nil))

(defmacro with-backend ((&optional (prefer '*preferred-backend*)) &body body)
  "Bind *HTTP-BACKEND* (and keep *PREFERRED-BACKEND*) around BODY."
  (let ((b (gensym "BACKEND")))
    `(let* ((,b (ensure-http-backend ,prefer))
            (*http-backend* ,b)
            (*preferred-backend*
             (if (keywordp ,prefer) ,prefer *preferred-backend*)))
       ,@body)))
