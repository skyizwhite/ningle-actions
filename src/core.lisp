(uiop:define-package #:ningle-actions/core
  (:use #:cl)
  (:import-from #:ningle
                #:app
                #:route
                #:*request*
                #:*response*)
  (:import-from #:lack/request
                #:request-method)
  (:import-from #:lack/response
                #:response-status)
  (:import-from #:lack/middleware/mount
                #:*lack-middleware-mount*)
  (:import-from #:lack/component
                #:to-app)
  (:import-from #:quri
                #:make-uri
                #:render-uri)
  (:import-from #:alexandria
                #:plist-alist)
  (:export #:defaction
           #:actions-app
           #:*actions-app*
           #:actions-middleware))
(in-package #:ningle-actions/core)

(defparameter +actions-prefix+ "/actions")

(defstruct (action (:constructor %make-action))
  slug
  name
  method
  handler)

(defparameter +id-length+ 6)

(defparameter +fnv-offset-basis+ 2166136261)

(defparameter +fnv-prime+ 16777619)

(defclass actions-app (app)
  ((registry :initform (make-hash-table :test 'equal)
             :reader app-registry)
   (name-index :initform (make-hash-table :test 'eq)
               :reader app-name-index))
  (:documentation "A ningle:app subclass that registers and dispatches actions."))

(defun find-action (app slug)
  (gethash slug (app-registry app)))

(defun fnv-1a (string)
  (let ((hash +fnv-offset-basis+))
    (flet ((mix (octet)
             (setf hash (ldb (byte 32 0) (* (logxor hash octet) +fnv-prime+)))))
      (loop :for char :across string
            :do (loop :for code := (char-code char) :then (ash code -8)
                      :do (mix (ldb (byte 8 0) code))
                      :until (zerop (ash code -8)))))
    hash))

(defun make-action-slug (name &optional (attempt 0))
  (let* ((package (symbol-package name))
         (key (format nil "~A:~A~@[#~D~]"
                      (if package (package-name package) "#")
                      (symbol-name name)
                      (when (plusp attempt) attempt))))
    (format nil "~(~A-~V,'0X~)"
            (symbol-name name)
            +id-length+
            (ldb (byte (* 4 +id-length+) 0) (fnv-1a key)))))

(defun allocate-action-slug (app name)
  (loop :for attempt :from 0
        :for slug := (make-action-slug name attempt)
        :unless (find-action app slug)
          :return slug))

(defun register-action (app name method handler)
  (let ((slug (or (gethash name (app-name-index app))
                  (setf (gethash name (app-name-index app)) (allocate-action-slug app name)))))
    (setf (gethash slug (app-registry app))
          (%make-action :slug slug :name name :method method :handler handler))
    slug))

(defun query-params-alist (plist)
  (mapcar (lambda (pair)
            (cons (string-downcase (symbol-name (car pair)))
                  (princ-to-string (cdr pair))))
          (plist-alist plist)))

(defun action-endpoint (slug &optional query)
  (let ((path (concatenate 'string +actions-prefix+ "/" slug)))
    (if query
        (render-uri (make-uri :path path :query (query-params-alist query)))
        path)))

(defun dispatch-action (app params)
  (let* ((slug (cdr (assoc :action_id params)))
         (action (and slug (find-action app slug))))
    (if (and action (eq (action-method action) (request-method *request*)))
        (funcall (action-handler action) params)
        (progn
          (setf (response-status *response*) 404)
          nil))))

(defun make-actions-app ()
  (let ((app (make-instance 'actions-app)))
    (setf (route app "/:action_id" :method '(:GET :POST :PUT :PATCH :DELETE))
          (lambda (params)
            (dispatch-action app params)))
    app))

(defvar *actions-app* (make-actions-app)
  "The actions app that defaction registers into. Mount it into your host app
with actions-middleware.")

(defun actions-middleware (&rest middlewares)
  "Return a Lack middleware that mounts *actions-app* under /actions, wrapped in
MIDDLEWARES. Each one is a function that takes an app and returns an app, and
the first one is the outermost. NIL entries are ignored. MIDDLEWARES run only
for requests to the actions, never for the rest of the host app:

  (lack:builder
   (actions-middleware *session* *auth*)
   *app*)"
  (let ((middlewares (remove nil middlewares)))
    (lambda (app)
      (funcall *lack-middleware-mount* app +actions-prefix+
               (reduce #'funcall middlewares
                       :initial-value (to-app *actions-app*)
                       :from-end t)))))

(defmacro defaction (name method (params) &body body)
  "Register an action on *actions-app* and define a function NAME that returns
its endpoint URL.

  NAME   : action name. A function of this name is defined that, when called,
           returns /actions/<name>-<id>. Keyword arguments passed to it are
           appended to the URL as query parameters, e.g.
           (NAME :category \"foo\" :page 2)
           => /actions/<name>-<id>?category=foo&page=2.
  METHOD : accepted HTTP method keyword (:get :post :put :patch :delete).
  PARAMS : variable name bound in the body to ningle's params (an alist).
  BODY   : action body. May reference PARAMS and ningle:*request* etc."
  (let ((id (gensym "ID")))
    (loop :for tail :on body
          :while (and (consp (car tail)) (eq 'declare (caar tail)))
          :collect (car tail) :into decls
          :finally (return
                     `(let ((,id (register-action *actions-app* ',name ,method
                                                  (lambda (,params)
                                                    ,@decls
                                                    (block ,name
                                                      ,@tail)))))
                        (defun ,name (&rest query)
                          (action-endpoint ,id query)))))))
