(uiop:define-package #:ningle-actions-test/integration
  (:use #:cl #:rove)
  (:import-from #:ningle-actions
                #:defaction
                #:actions-middleware)
  (:import-from #:ningle-actions/core
                #:*actions-apps*)
  (:import-from #:lack
                #:builder))
(in-package #:ningle-actions-test/integration)

(defun %env (method path &optional query-string)
  (list :request-method method
        :path-info path
        :query-string query-string
        :headers (make-hash-table :test 'equal)
        :server-name "localhost"
        :server-port 80
        :url-scheme "http"))

(defmacro with-mounted ((call-var) &body body)
  (let ((app (gensym "APP")))
    `(let* ((,app (builder (actions-middleware)
                           (lambda (env) (declare (ignore env)) '(404 () ("MAIN-404")))))
            (,call-var (lambda (method path &optional query)
                         (funcall ,app (%env method path query)))))
       (declare (ignorable ,call-var))
       ,@body)))

(deftest integration-normal
  (testing "the action body runs for the right URL/method and its return value becomes the response"
    (let ((*actions-apps* (make-hash-table :test 'eq)))
      (defaction greet :post (params)
        (format nil "hello ~A" (cdr (assoc "name" params :test #'string=))))
      (with-mounted (call)
        (let ((res (funcall call :post (greet) "name=bob")))
          (ok (eql 200 (first res)))
          (ok (equal '("hello bob") (third res))))))))

(deftest integration-not-found
  (testing "an unknown action_id returns 404"
    (let ((*actions-apps* (make-hash-table :test 'eq)))
      (with-mounted (call)
        (let ((res (funcall call :post "/actions/does-not-exist")))
          (ok (eql 404 (first res))))))))

(deftest integration-method-mismatch
  (testing "a method mismatch returns 404"
    (let ((*actions-apps* (make-hash-table :test 'eq)))
      (defaction only-post :post (params) (declare (ignore params)) "ok")
      (with-mounted (call)
        (let ((res (funcall call :get (only-post))))
          (ok (eql 404 (first res))))))))

(deftest integration-passthrough
  (testing "a path not matching the prefix falls through to the main app"
    (let ((*actions-apps* (make-hash-table :test 'eq)))
      (with-mounted (call)
        (let ((res (funcall call :get "/somewhere-else")))
          (ok (eql 404 (first res)))
          (ok (equal '("MAIN-404") (third res))))))))

(defun %tagging-middleware (tag)
  (lambda (app)
    (lambda (env)
      (destructuring-bind (status headers body) (funcall app env)
        (list status headers (append body (list tag)))))))

(defun %build (middleware)
  (builder middleware
           (lambda (env) (declare (ignore env)) '(200 () ("MAIN")))))

(deftest integration-actions-middleware-wraps-actions
  (testing "middlewares passed to actions-middleware wrap the actions, first one outermost"
    (let ((*actions-apps* (make-hash-table :test 'eq)))
      (defaction hello :get (params) (declare (ignore params)) "hello")
      (let* ((app (%build (actions-middleware (%tagging-middleware "outer")
                                              nil
                                              (%tagging-middleware "inner"))))
             (res (funcall app (%env :get (hello)))))
        (ok (eql 200 (first res)))
        (ok (equal '("hello" "inner" "outer") (third res)))))))

(deftest integration-actions-middleware-skips-host-app
  (testing "middlewares passed to actions-middleware don't run for the host app"
    (let* ((*actions-apps* (make-hash-table :test 'eq))
           (app (%build (actions-middleware (%tagging-middleware "tag"))))
           (res (funcall app (%env :get "/somewhere-else"))))
      (ok (equal '("MAIN") (third res))))))

(deftest integration-actions-middleware-sees-stripped-path
  (testing "middlewares inside the mount see the path with the prefix stripped"
    (let* ((*actions-apps* (make-hash-table :test 'eq))
           (seen nil)
           (app (%build (actions-middleware
                         (lambda (next)
                           (lambda (env)
                             (setf seen (getf env :path-info))
                             (funcall next env)))))))
      (funcall app (%env :post "/actions/whatever"))
      (ok (equal "/whatever" seen)))))

(deftest integration-keyed-apps
  (testing "a keyed app is served under /<key>-actions with its own middlewares"
    (let ((*actions-apps* (make-hash-table :test 'eq)))
      (let ((app (builder (actions-middleware :admin (%tagging-middleware "admin"))
                          (actions-middleware (%tagging-middleware "public"))
                          (lambda (env) (declare (ignore env)) '(200 () ("MAIN"))))))
        (defaction ban :post (params) (declare (ignore params)) "banned")
        (defaction ban-admin (:post :admin) (params) (declare (ignore params)) "banned!")
        (testing "the default app only runs its own middlewares"
          (ok (equal '("banned" "public") (third (funcall app (%env :post (ban)))))))
        (testing "the keyed app only runs its own middlewares"
          (ok (equal '("banned!" "admin") (third (funcall app (%env :post (ban-admin)))))))
        (testing "a keyed action isn't reachable under the default prefix"
          (let ((slug (subseq (ban-admin) (length "/admin-actions/"))))
            (ok (eql 404 (first (funcall app (%env :post (concatenate 'string "/actions/" slug))))))))
        (testing "a default action isn't reachable under the keyed prefix"
          (let ((slug (subseq (ban) (length "/actions/"))))
            (ok (eql 404 (first (funcall app (%env :post (concatenate 'string "/admin-actions/" slug))))))))
        (testing "other paths still reach the host app"
          (ok (equal '("MAIN") (third (funcall app (%env :get "/admin"))))))))))
