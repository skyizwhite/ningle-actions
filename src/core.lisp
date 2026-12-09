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
           #:actions-middleware))
(in-package #:ningle-actions/core)

(defstruct (action (:constructor %make-action))
  slug
  name
  method
  handler)

(defparameter +id-length+ 6)

(defparameter +fnv-offset-basis+ 2166136261)

(defparameter +fnv-prime+ 16777619)

(defclass actions-app (app)
  ((key :initarg :key
        :initform nil
        :reader app-key)
   (registry :initform (make-hash-table :test 'equal)
             :reader app-registry)
   (name-index :initform (make-hash-table :test 'eq)
               :reader app-name-index)
   (mounted-p :initform nil
              :accessor app-mounted-p)
   (warned-p :initform nil
             :accessor app-warned-p))
  (:documentation "A ningle:app subclass that registers and dispatches actions.
There is one per key: the default app is served under /actions, and the app
for a keyword KEY under /KEY-actions."))

(defvar *actions-apps* (make-hash-table :test 'eq))

(defun check-actions-key (key)
  (unless (or (null key)
              (and (keywordp key)
                   (plusp (length (symbol-name key)))
                   (every (lambda (c)
                            (or (char<= #\a c #\z)
                                (char<= #\0 c #\9)
                                (char= c #\-)))
                          (string-downcase (symbol-name key)))))
    (error "Invalid actions key ~S: use a keyword made of letters, digits, and hyphens."
           key))
  (and key (intern (string-upcase (symbol-name key)) :keyword)))

(defun actions-app-prefix (app)
  (let ((key (app-key app)))
    (if key
        (format nil "/~(~A~)-actions" (symbol-name key))
        "/actions")))

(define-condition unmounted-actions-app (style-warning)
  ((app :initarg :app :reader unmounted-actions-app-app))
  (:report (lambda (condition stream)
             (let ((key (app-key (unmounted-actions-app-app condition))))
               (format stream "The actions app at ~A is not mounted, so its ~
                               action URLs return 404. Add ~
                               (actions-middleware~@[ ~S~]) to your Lack builder."
                       (actions-app-prefix (unmounted-actions-app-app condition))
                       key)))))

(defun warn-if-unmounted (app)
  (unless (or (app-mounted-p app) (app-warned-p app))
    (setf (app-warned-p app) t)
    (warn 'unmounted-actions-app :app app)))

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

(defun unregister-action (app name)
  (let ((slug (gethash name (app-name-index app))))
    (when slug
      (remhash slug (app-registry app))
      (remhash name (app-name-index app)))))

(defun register-action (app name method handler)
  (loop :for other :being :the :hash-values :of *actions-apps*
        :unless (eq other app)
          :do (unregister-action other name))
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

(defun action-endpoint (app slug &optional query)
  (warn-if-unmounted app)
  (let ((path (concatenate 'string (actions-app-prefix app) "/" slug)))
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

(defun make-actions-app (&optional key)
  (let ((app (make-instance 'actions-app :key key)))
    (setf (route app "/:action_id" :method '(:GET :POST :PUT :PATCH :DELETE))
          (lambda (params)
            (dispatch-action app params)))
    app))

(defun ensure-actions-app (key)
  (let ((key (check-actions-key key)))
    (or (gethash key *actions-apps*)
        (setf (gethash key *actions-apps*) (make-actions-app key)))))

(defun actions-middleware (&rest args)
  "Return a Lack middleware that mounts an actions app, wrapped in the
middlewares that follow.

If the first argument is a keyword KEY, the app for KEY is mounted at
/KEY-actions; otherwise the default app is mounted at /actions. Each middleware
is a function that takes an app and returns an app, and the first one is the
outermost. NIL entries are ignored. The middlewares run only for requests to
that actions app, never for the rest of the host app:

  (lack:builder
   (actions-middleware :admin *require-admin*)
   (actions-middleware *session*)
   *app*)"
  (let* ((key (when (keywordp (first args)) (pop args)))
         (actions-app (ensure-actions-app key))
         (middlewares (remove nil args)))
    (lambda (app)
      (setf (app-mounted-p actions-app) t)
      (funcall *lack-middleware-mount* app (actions-app-prefix actions-app)
               (reduce #'funcall middlewares
                       :initial-value (to-app actions-app)
                       :from-end t)))))

(defparameter +action-methods+ '(:get :post :put :patch :delete))

(defun parse-method-spec (spec)
  (destructuring-bind (method &optional key) (if (listp spec) spec (list spec))
    (unless (member method +action-methods+)
      (error "Invalid action method spec ~S: use one of ~{~S~^ ~}, or (METHOD KEY)."
             spec +action-methods+))
    (values method (check-actions-key key))))

(defmacro defaction (name method-spec (params) &body body)
  "Register an action and define a function NAME that returns its endpoint URL.

  NAME        : action name. A function of this name is defined that, when
                called, returns the action's URL. Keyword arguments passed to
                it are appended as query parameters, e.g.
                (NAME :category \"foo\" :page 2)
                => /actions/<name>-<id>?category=foo&page=2.
  METHOD-SPEC : accepted HTTP method keyword (:get :post :put :patch :delete),
                or (METHOD KEY) to register into the actions app for KEY,
                served under /KEY-actions and mounted with
                (actions-middleware KEY ...).
  PARAMS      : variable name bound in the body to ningle's params (an alist).
  BODY        : action body. May reference PARAMS and ningle:*request* etc."
  (multiple-value-bind (method key) (parse-method-spec method-spec)
    (let ((app (gensym "APP"))
          (id (gensym "ID")))
      (loop :for tail :on body
            :while (and (consp (car tail)) (eq 'declare (caar tail)))
            :collect (car tail) :into decls
            :finally (return
                       `(let* ((,app (ensure-actions-app ,key))
                               (,id (register-action ,app ',name ,method
                                                     (lambda (,params)
                                                       ,@decls
                                                       (block ,name
                                                         ,@tail)))))
                          (defun ,name (&rest query)
                            (action-endpoint ,app ,id query))))))))
