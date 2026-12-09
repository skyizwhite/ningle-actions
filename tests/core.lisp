(uiop:define-package #:ningle-actions-test/core
  (:use #:cl #:rove)
  (:import-from #:ningle-actions
                #:actions-app
                #:actions-middleware
                #:defaction)
  (:import-from #:ningle-actions/core
                #:*actions-apps*
                #:make-actions-app
                #:ensure-actions-app
                #:actions-app-prefix
                #:app-name-index
                #:unmounted-actions-app
                #:register-action
                #:allocate-action-slug
                #:make-action-slug
                #:fnv-1a
                #:find-action
                #:app-registry
                #:action-endpoint
                #:action-method
                #:action-handler))
(in-package #:ningle-actions-test/core)

(defmacro with-stubbed-fn ((name fn) &body body)
  (let ((orig (gensym "ORIG")))
    `(let ((,orig (fdefinition ',name)))
       (setf (fdefinition ',name) ,fn)
       (unwind-protect (progn ,@body)
         (setf (fdefinition ',name) ,orig)))))

(defmacro with-actions-apps (() &body body)
  `(let ((*actions-apps* (make-hash-table :test 'eq)))
     (handler-bind ((unmounted-actions-app #'muffle-warning))
       ,@body)))

(defun default-app ()
  (ensure-actions-app nil))

(deftest make-actions-app
  (testing "returns a fresh actions-app"
    (let ((app (make-actions-app)))
      (ok (typep app 'actions-app)))))

(deftest register-and-find
  (testing "a registered action can be looked up by action_id"
    (let* ((app (make-actions-app))
           (id (register-action app 'foo :post (lambda (params)
                                                 (declare (ignore params))
                                                 "ok"))))
      (ok (stringp id))
      (let ((action (find-action app id)))
        (ok action)
        (ok (eq :post (action-method action)))
        (ok (string= "ok" (funcall (action-handler action) nil))))))
  (testing "an unknown id returns nil"
    (let ((app (make-actions-app)))
      (ok (null (find-action app "no-such-id"))))))

(deftest action-id-reuse
  (testing "re-registering the same name reuses the action_id"
    (let* ((app (make-actions-app))
           (id1 (register-action app 'bar :post (lambda (p) (declare (ignore p)) "v1")))
           (id2 (register-action app 'bar :post (lambda (p) (declare (ignore p)) "v2"))))
      (ok (string= id1 id2))
      (testing "the handler is replaced"
        (ok (string= "v2" (funcall (action-handler (find-action app id2)) nil)))))))

(deftest action-slug-reuse-skips-allocation
  (testing "redefining the same name reuses its slug without allocating a new one"
    (let ((app (make-actions-app))
          (calls 0))
      (with-stubbed-fn (make-action-slug
                        (lambda (name &optional (attempt 0))
                          (declare (ignore attempt))
                          (incf calls)
                          (concatenate 'string (string-downcase (symbol-name name)) "-aaaaaa")))
        (register-action app 'baz :post (lambda (p) (declare (ignore p)) "v1"))
        (register-action app 'baz :post (lambda (p) (declare (ignore p)) "v2")))
      (ok (eql 1 calls)))))

(deftest make-action-slug-is-derived-from-the-name
  (testing "the slug is <downcased name>-<6 hex chars>"
    (let ((slug (make-action-slug 'foo)))
      (ok (eql 0 (search "foo-" slug)))
      (ok (eql (length "foo-") (- (length slug) 6)))
      (ok (every (lambda (c) (digit-char-p c 16)) (subseq slug (length "foo-"))))))
  (testing "the same name always yields the same slug (stable across deploys)"
    (ok (string= (make-action-slug 'foo) (make-action-slug 'foo))))
  (testing "different names yield different slugs"
    (ok (string/= (make-action-slug 'foo) (make-action-slug 'bar))))
  (testing "same name in different packages yields different ids"
    (let ((a (make-action-slug (intern "SHARED" (or (find-package "NINGLE-ACTIONS-TEST/PKG-A")
                                                    (make-package "NINGLE-ACTIONS-TEST/PKG-A"
                                                                  :use nil)))))
          (b (make-action-slug (intern "SHARED" (or (find-package "NINGLE-ACTIONS-TEST/PKG-B")
                                                    (make-package "NINGLE-ACTIONS-TEST/PKG-B"
                                                                  :use nil))))))
      (ok (eql 0 (search "shared-" a)))
      (ok (eql 0 (search "shared-" b)))
      (ok (string/= a b))))
  (testing "a later attempt re-derives a different id for the same name"
    (ok (string/= (make-action-slug 'foo 0) (make-action-slug 'foo 1)))
    (testing "attempt 0 is the plain derived slug"
      (ok (string= (make-action-slug 'foo) (make-action-slug 'foo 0))))))

(deftest fnv-1a-hash
  (testing "matches the published 32-bit FNV-1a test vectors"
    (ok (eql 2166136261 (fnv-1a "")))
    (ok (eql 3826002220 (fnv-1a "a")))
    (ok (eql 3214735720 (fnv-1a "foobar"))))
  (testing "stays within 32 bits for a long input"
    (ok (< (fnv-1a (make-string 1000 :initial-element #\x)) (expt 2 32))))
  (testing "hashes characters outside Latin-1 deterministically"
    (ok (eql (fnv-1a "アクション") (fnv-1a "アクション")))
    (ok (/= (fnv-1a "アクション") (fnv-1a "アクシヨン")))))

(deftest allocate-action-slug-retries-on-collision
  (testing "a generated slug already taken in the registry is skipped"
    (let ((app (make-actions-app))
          (candidates (list "foo-aaaaaa" "foo-bbbbbb")))
      (setf (gethash "foo-aaaaaa" (app-registry app)) :taken)
      (let ((slug (with-stubbed-fn (make-action-slug
                                    (lambda (name &optional (attempt 0))
                                      (declare (ignore name attempt))
                                      (pop candidates)))
                    (allocate-action-slug app 'foo))))
        (ok (string= "foo-bbbbbb" slug))
        (testing "all colliding candidates were consumed before returning"
          (ok (null candidates)))))))

(deftest register-action-allocates-distinct-slug-on-collision
  (testing "a new name whose first random slug collides gets a distinct one"
    (let ((app (make-actions-app))
          (candidates (list "foo-aaaaaa" "foo-aaaaaa" "foo-bbbbbb")))
      (with-stubbed-fn (make-action-slug
                        (lambda (name &optional (attempt 0))
                          (declare (ignore name attempt))
                          (pop candidates)))
        (let ((slug-a (register-action app 'a :get (lambda (p) (declare (ignore p)) "a")))
              (slug-b (register-action app 'b :get (lambda (p) (declare (ignore p)) "b"))))
          (ok (string= "foo-aaaaaa" slug-a))
          (ok (string= "foo-bbbbbb" slug-b))
          (testing "neither action overwrote the other"
            (ok (string= "a" (funcall (action-handler (find-action app slug-a)) nil)))
            (ok (string= "b" (funcall (action-handler (find-action app slug-b)) nil)))))))))

(deftest action-endpoint-format
  (with-actions-apps ()
    (testing "returns the /actions/<id> form for the default app"
      (ok (string= "/actions/abc123" (action-endpoint (default-app) "abc123"))))
    (testing "an empty query is treated as no query"
      (ok (string= "/actions/abc123" (action-endpoint (default-app) "abc123" nil))))
    (testing "returns the /<key>-actions/<id> form for a keyed app"
      (ok (string= "/admin-actions/abc123"
                   (action-endpoint (ensure-actions-app :admin) "abc123"))))))

(deftest action-endpoint-query
  (with-actions-apps ()
    (testing "a single keyword/value becomes ?key=value"
      (ok (string= "/actions/abc123?category=foo"
                   (action-endpoint (default-app) "abc123" '(:category "foo")))))
    (testing "multiple pairs are joined with & in argument order"
      (ok (string= "/actions/abc123?category=foo&page=2"
                   (action-endpoint (default-app) "abc123" '(:category "foo" :page 2)))))
    (testing "non-string values are coerced to their printed representation"
      (ok (string= "/actions/abc123?page=2"
                   (action-endpoint (default-app) "abc123" '(:page 2)))))
    (testing "keys and values are URL-encoded"
      (ok (string= "/actions/abc123?q=a%20b%26c"
                   (action-endpoint (default-app) "abc123" '(:q "a b&c")))))))

(deftest ensure-actions-app-per-key
  (with-actions-apps ()
    (testing "the same key always yields the same app"
      (ok (eq (ensure-actions-app :admin) (ensure-actions-app :admin)))
      (ok (eq (default-app) (default-app))))
    (testing "different keys yield different apps"
      (ok (not (eq (ensure-actions-app :admin) (default-app)))))
    (testing "the prefix is /actions for the default app and /<key>-actions otherwise"
      (ok (string= "/actions" (actions-app-prefix (default-app))))
      (ok (string= "/admin-actions" (actions-app-prefix (ensure-actions-app :admin))))
      (ok (string= "/my-api2-actions" (actions-app-prefix (ensure-actions-app :my-api2)))))
    (testing "a key that isn't a URL-safe keyword is rejected"
      (ok (signals (ensure-actions-app "admin")))
      (ok (signals (ensure-actions-app :|a/b|)))
      (ok (signals (ensure-actions-app :|a b|)))
      (ok (signals (ensure-actions-app :|あ|))))))

(deftest unmounted-app-warns-once
  (let ((*actions-apps* (make-hash-table :test 'eq)))
    (testing "building a URL for an unmounted app warns"
      (ok (signals (action-endpoint (ensure-actions-app :admin) "x")
                   'unmounted-actions-app)))
    (testing "the warning is signaled only once per app"
      (let ((count 0))
        (handler-bind ((unmounted-actions-app (lambda (c)
                                                (incf count)
                                                (muffle-warning c))))
          (action-endpoint (ensure-actions-app :admin) "x"))
        (ok (eql 0 count))))
    (testing "an app mounted with actions-middleware doesn't warn"
      (let ((count 0))
        (funcall (actions-middleware :mounted)
                 (lambda (env) (declare (ignore env)) '(200 () (""))))
        (handler-bind ((unmounted-actions-app (lambda (c)
                                                (incf count)
                                                (muffle-warning c))))
          (action-endpoint (ensure-actions-app :mounted) "x"))
        (ok (eql 0 count))))))

(deftest defaction-defines-endpoint-function
  (testing "a function named NAME returns /actions/<id>"
    (with-actions-apps ()
      (defaction act-a :post (params)
        (declare (ignore params))
        "A")
      (ok (stringp (act-a)))
      (ok (eql 0 (search "/actions/" (act-a)))))))

(deftest defaction-registers-handler
  (testing "defaction registers the handler in the registry"
    (with-actions-apps ()
      (defaction act-b :put (params)
        (declare (ignore params))
        "B")
      (let* ((id (subseq (act-b) (length "/actions/")))
             (action (find-action (default-app) id)))
        (ok action)
        (ok (eq :put (action-method action)))
        (ok (string= "B" (funcall (action-handler action) nil)))))))

(deftest defaction-redefinition-keeps-url
  (testing "redefining the same action keeps the URL"
    (with-actions-apps ()
      (defaction act-c :post (params) (declare (ignore params)) "v1")
      (let ((url1 (act-c)))
        (defaction act-c :post (params) (declare (ignore params)) "v2")
        (ok (string= url1 (act-c)))))))

(deftest defaction-endpoint-function-query
  (testing "the endpoint function appends keyword args as query parameters"
    (with-actions-apps ()
      (defaction list-items :get (params) (declare (ignore params)) "ok")
      (testing "no args keeps the bare /actions/<id> (backward compatible)"
        (ok (null (position #\? (list-items)))))
      (let ((base (list-items)))
        (testing "a single keyword arg yields ?key=value"
          (ok (string= (concatenate 'string base "?category=foo")
                       (list-items :category "foo"))))
        (testing "multiple keyword args are joined in order"
          (ok (string= (concatenate 'string base "?category=foo&page=2")
                       (list-items :category "foo" :page 2))))))))

(deftest defaction-block-allows-early-return
  (testing "the body is wrapped in a BLOCK named NAME, so return-from exits early"
    (with-actions-apps ()
      (defaction act-e :post (params)
        (when (assoc "stop" params :test #'string=)
          (return-from act-e "early"))
        "late")
      (let* ((id (subseq (act-e) (length "/actions/")))
             (action (find-action (default-app) id))
             (handler (action-handler action)))
        (testing "return-from short-circuits the rest of the body"
          (ok (string= "early"
                       (funcall handler (list (cons "stop" "1"))))))
        (testing "without the early return the body runs to the end"
          (ok (string= "late" (funcall handler nil))))))))

(deftest defaction-expansion-wraps-body-in-block
  (testing "the body is wrapped in (block NAME ...) with no leading declarations"
    (ok (expands
         '(defaction act :get (params) "ok")
         '(let* ((#0=#:app (ensure-actions-app nil))
                 (#1=#:id (register-action #0# 'act :get
                          (lambda (params)
                            (block act
                              "ok")))))
           (defun act (&rest ningle-actions/core::query)
             (action-endpoint #0# #1# ningle-actions/core::query)))))))

(deftest defaction-expansion-hoists-declarations
  (testing "leading declarations stay at the lambda head, outside the block"
    (testing "a single declaration is hoisted before the block"
      (ok (expands
           '(defaction act :get (params)
             (declare (ignore params))
             "ok")
           '(let* ((#0=#:app (ensure-actions-app nil))
                 (#1=#:id (register-action #0# 'act :get
                            (lambda (params)
                              (declare (ignore params))
                              (block act
                                "ok")))))
             (defun act (&rest ningle-actions/core::query)
               (action-endpoint #0# #1# ningle-actions/core::query))))))
    (testing "multiple leading declarations are all hoisted, in order"
      (ok (expands
           '(defaction act :get (params)
             (declare (ignore params))
             (declare (optimize (speed 1)))
             "ok")
           '(let* ((#3=#:app (ensure-actions-app nil))
                   (#2=#:id (register-action #3# 'act :get
                            (lambda (params)
                              (declare (ignore params))
                              (declare (optimize (speed 1)))
                              (block act
                                "ok")))))
             (defun act (&rest ningle-actions/core::query)
               (action-endpoint #3# #2# ningle-actions/core::query))))))))

(deftest defaction-with-key
  (with-actions-apps ()
    (defaction act-k (:post :admin) (params)
      (declare (ignore params))
      "K")
    (testing "the URL is under /<key>-actions"
      (ok (eql 0 (search "/admin-actions/act-k-" (act-k)))))
    (testing "the action is registered in the keyed app, not the default one"
      (let ((id (subseq (act-k) (length "/admin-actions/"))))
        (ok (find-action (ensure-actions-app :admin) id))
        (ok (null (find-action (default-app) id)))))))

(deftest defaction-rejects-invalid-key
  (testing "an invalid key is rejected at macroexpansion time"
    (ok (signals (macroexpand-1 '(defaction act (:post "admin") (params) "x"))))
    (ok (signals (macroexpand-1 '(defaction act (:post :|a/b|) (params) "x"))))))

(deftest defaction-rejects-invalid-method
  (testing "a method outside :get :post :put :patch :delete is rejected at macroexpansion time"
    (ok (signals (macroexpand-1 '(defaction act :head (params) "x"))))
    (ok (signals (macroexpand-1 '(defaction act ':post (params) "x")))))
  (testing "a (KEY METHOD) spec in the wrong order is rejected"
    (ok (signals (macroexpand-1 '(defaction act (:admin :post) (params) "x"))))))

(deftest keys-differing-only-in-case-share-an-app
  (with-actions-apps ()
    (testing "keys are normalized so each prefix has exactly one app"
      (ok (eq (ensure-actions-app :admin) (ensure-actions-app :|admin|)))
      (ok (eq (ensure-actions-app :admin) (ensure-actions-app :|Admin|))))
    (testing "defaction with a differently cased key registers into the same app"
      (defaction act-case (:post :|Admin|) (params) (declare (ignore params)) "ok")
      (let ((id (subseq (act-case) (length "/admin-actions/"))))
        (ok (find-action (ensure-actions-app :admin) id))))))

(deftest defaction-moving-to-another-key-unregisters
  (testing "redefining an action under another key removes it from the old app"
    (with-actions-apps ()
      (defaction act-m :post (params) (declare (ignore params)) "v1")
      (let ((old-id (subseq (act-m) (length "/actions/"))))
        (defaction act-m (:post :admin) (params) (declare (ignore params)) "v2")
        (ok (null (find-action (default-app) old-id)))
        (ok (null (gethash 'act-m (app-name-index (default-app)))))
        (ok (eql 0 (search "/admin-actions/" (act-m))))
        (testing "and moving it back registers it in the default app again"
          (defaction act-m :post (params) (declare (ignore params)) "v3")
          (ok (find-action (default-app) old-id))
          (ok (null (gethash 'act-m (app-name-index (ensure-actions-app :admin))))))))))

(deftest defaction-passes-params
  (testing "the handler receives ningle's params (alist)"
    (with-actions-apps ()
      (defaction act-d :post (params)
        (cdr (assoc "name" params :test #'string=)))
      (let* ((id (subseq (act-d) (length "/actions/")))
             (action (find-action (default-app) id)))
        (ok (string= "alice"
                     (funcall (action-handler action)
                              (list (cons "name" "alice")))))))))
