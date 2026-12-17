(in-package #:asdf-native/tests)

(defparameter *fixture-dir*
  (asdf:system-relative-pathname "asdf-native" "tests/fixture/"))

(defun fixture-system ()
  (or (asdf:find-system "asdf-native-fixture" nil)
      (progn (asdf:load-asd (merge-pathnames "asdf-native-fixture.asd" *fixture-dir*))
             (asdf:find-system "asdf-native-fixture"))))

(defun lib (name) (asdf:find-component (fixture-system) name))

(defmacro with-env ((var value) &body body)
  (let ((old (gensym)))
    `(let ((,old (uiop:getenv ,var)))
       (setf (uiop:getenv ,var) ,value)
       (unwind-protect (progn ,@body)
         (setf (uiop:getenv ,var) (or ,old ""))))))

(deftest component-type
  (ok (typep (lib "andemo") 'an:native-library) ":native-library resolves through ASDF")
  (ok (null (asdf:input-files (asdf:make-operation 'asdf:compile-op) (lib "andemo")))
      "no input files"))

(deftest file-names
  (let ((names (an:default-file-names "foo-cl")))
    (ok (equal names
               #+darwin '("libfoo-cl.dylib") #+windows '("foo-cl.dll" "libfoo-cl.dll")
               #-(or darwin windows) '("libfoo-cl.so"))))
  (ok (equal (an:native-library-names (lib "renamed"))
             #+darwin '("librenamed.1.dylib" "librenamed.dylib")
             #+windows '("renamed-1.dll")
             #-(or darwin windows) '("librenamed.so.1" "librenamed.so"))
      "per-OS plist, :unix covering darwin and linux when no exact key"))

(deftest-parametrize file-name-variants
    ((os versions expected)
     (:darwin  nil        '("libfoo.dylib"))
     (:linux   nil        '("libfoo.so"))
     (:windows nil        '("foo.dll" "libfoo.dll"))
     (:darwin  '("3")     '("libfoo.3.dylib" "libfoo.dylib"))
     (:linux   '("3")     '("libfoo.so.3" "libfoo.so"))
     (:unix    '("3")     '("libfoo.so.3" "libfoo.so"))
     (:windows '("3")     '("foo-3.dll" "libfoo-3.dll" "foo.dll" "libfoo.dll"))
     (:linux   '("1" "0") '("libfoo.so.1" "libfoo.so.0" "libfoo.so")))
  (ok (equal (an:file-name-variants "foo" :versions versions :os os) expected)))

(deftest-parametrize partial-override
    ((os expected)
     (:darwin  '("libverdemo.2.dylib" "libverdemo.dylib"))
     (:linux   '("libverdemo.so.2" "libverdemo.so"))
     (:windows '("verdemo-2-x64.dll")))
  (ok (equal (an:native-library-names (lib "verdemo") :os os) expected)
      ":names for one OS leaves the others generated"))

(deftest env-names
  (ok (string= (an:native-library-env (lib "andemo")) "ANDEMO_NATIVE"))
  (ok (string= (an:native-library-env (lib "absent-lib")) "ABSENT_LIB_NATIVE"))
  (ok (string= (an:native-library-env (lib "renamed")) "RENAMED_DIR") "explicit :env"))

(deftest search-order
  (let ((root (asdf:system-source-directory (fixture-system))))
    (with-env ("ANDEMO_NATIVE" "/tmp/andemo-override")
      (ok (equal (mapcar #'namestring (an:search-directories (lib "andemo")))
                 (list "/tmp/andemo-override/"
                       (namestring (merge-pathnames "native/" root))
                       (namestring (merge-pathnames (format nil "lib/~A/" (an:host-pair)) root))))
          "env, native/, lib/<os>-<arch>/"))
    (with-env ("ANDEMO_NATIVE" "")
      (ok (= 2 (length (an:search-directories (lib "andemo")))) "empty env is ignored"))))

(deftest-parametrize directory-templates
    ((template expected)
     ("lib/{pair}/" (format nil "lib/~A/" (an:host-pair)))
     ("{os}-{arch}" (an:host-pair))
     ("plain/" "plain/")
     ("" ""))
  (ok (equal (an:expand-directory-template template) expected)))

(deftest directory-template-env
  (with-env ("FLAVORDEMO" "cuda")
    (ok (equal (an:expand-directory-template "lib/{pair}-{env:FLAVORDEMO}/")
               (format nil "lib/~A-cuda/" (an:host-pair)))))
  (with-env ("FLAVORDEMO" "")
    (ok (null (an:expand-directory-template "lib/{pair}-{env:FLAVORDEMO}/"))
        "unset variable → directory skipped"))
  (ok (signals (an:expand-directory-template "{nope}") 'error) "unknown key")
  (ok (signals (an:expand-directory-template "{pair") 'error) "unclosed brace"))

(deftest extra-directories
  (let* ((root (asdf:system-source-directory (fixture-system)))
         (pair (an:host-pair))
         (tail (list (namestring (merge-pathnames "native/" root))
                     (namestring (merge-pathnames (format nil "lib/~A/" pair) root))
                     (format nil "/opt/pkgmgr/~A/" (subseq pair 0 (position #\- pair))))))
    (with-env ("FLAVORED_NATIVE" "")
      (with-env ("FLAVORDEMO" "cuda")
        (ok (equal (mapcar #'namestring (an:search-directories (lib "flavored")))
                   (list* (namestring (merge-pathnames (format nil "lib/~A-cuda/" pair) root))
                          (namestring root)
                          (format nil "/opt/flavored/~A/" (substitute #\/ #\- pair))
                          tail))
              "flavor dir, root, absolute dir, the defaults, then the fallback"))
      (with-env ("FLAVORDEMO" "")
        (ok (equal (mapcar #'namestring (an:search-directories (lib "flavored")))
                   (list* (namestring root)
                          (format nil "/opt/flavored/~A/" (substitute #\/ #\- pair))
                          tail))
            "no flavor → its directory is skipped")))))

(deftest optional-missing
  (let ((c (lib "optional-lib")))
    (ok (signals (an:load-native-library c) 'an:native-library-missing) "warns")
    (ok (null (handler-bind ((warning #'muffle-warning)) (an:load-native-library c)))
        "returns NIL, does not signal an error")
    (ok (null (an:native-library-loaded-path c)))
    (ok (null (an:library-loaded-path "asdf-native-fixture" "optional-lib")))
    (ok (null (an:library-loaded-path "asdf-native-fixture" "no-such-component")))))

(deftest optional-with-system-fallback
  (let ((c (lib "optional-system-lib")))
    (let ((w (handler-case (an:load-native-library c)
               (an:native-library-missing (e) e))))
      (ok (typep w 'an:native-library-missing) "system search failed too → warning, not error")
      (ok (some (lambda (p) (search "(system search)" p)) (an:native-library-not-found-tried w))
          "the system search is listed as tried"))))

(deftest wildcard-characters-in-directories
  "#9: env and template values are native names, not CL namestrings."
  (let* ((base (uiop:ensure-directory-pathname
                (merge-pathnames (format nil "asdf-native-glob-~(~36R~)/" (random (expt 36 8)))
                                 (uiop:temporary-directory))))
         ;; `*' and `?' are not allowed in Windows file names.
         (dir (uiop:parse-native-namestring
               (concatenate 'string (uiop:native-namestring base) "lib[1]")
               :ensure-directory t))
         (c (lib "optional-lib"))
         (file (merge-pathnames (first (an:native-library-names c)) dir)))
    (ensure-directories-exist dir)
    (with-open-file (out file :direction :output :element-type '(unsigned-byte 8))
      (write-byte 0 out))
    (unwind-protect
         (progn
           (with-env ("OPTIONAL_LIB_NATIVE" (uiop:native-namestring dir))
             (ok (equal (truename file) (an:find-native-library c))
                 "found through the env override"))
           (with-env ("FLAVORED_NATIVE" "")
             (with-env ("FLAVORDEMO" "c[1]*?")
               (let ((first-dir (first (an:search-directories (lib "flavored")))))
                 (ok (not (wild-pathname-p first-dir)) "template value is not a wildcard")
                 (ok (equal (car (last (pathname-directory first-dir)))
                            (format nil "~A-c[1]*?" (an:host-pair)))
                     "template value kept as written")))))
      (uiop:delete-directory-tree base :validate t :if-does-not-exist :ignore))))

(deftest optional-found-but-unloadable
  ;; A file with the library's name that the dynamic linker refuses, as a CUDA
  ;; build is refused on a host without libcuda.
  (let* ((dir (uiop:ensure-directory-pathname
               (merge-pathnames (format nil "asdf-native-bad-~(~36R~)/" (random (expt 36 8)))
                                (uiop:temporary-directory))))
         (c (lib "optional-lib"))
         (file (merge-pathnames (first (an:native-library-names c)) dir)))
    (ensure-directories-exist dir)
    (with-open-file (out file :direction :output :element-type '(unsigned-byte 8))
      (write-sequence (make-array 64 :element-type '(unsigned-byte 8) :initial-element 7) out))
    (unwind-protect
        (with-env ("OPTIONAL_LIB_NATIVE" (uiop:native-namestring dir))
          (let ((w (handler-case (an:load-native-library c)
                     (an:native-library-unloadable (e) e))))
            (ok (typep w 'an:native-library-unloadable) "a warning, not an error")
            (ok (typep w 'an:native-library-missing) "callers muffling missing libraries still do")
            (ok (equal (truename file) (an:native-library-unloadable-path w)))
            (ok (typep (an:native-library-unloadable-cause w) 'cffi:load-foreign-library-error)))
          (ok (null (handler-bind ((warning #'muffle-warning)) (an:load-native-library c)))
              "returns NIL")
          (ok (null (an:native-library-loaded-path c))))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(defun call-with-bad-library (component fn)
  "FN gets a fresh directory holding a file named like COMPONENT that the
dynamic linker refuses, exposed through COMPONENT's env override."
  (let* ((dir (uiop:ensure-directory-pathname
               (merge-pathnames (format nil "asdf-native-bad-~(~36R~)/" (random (expt 36 8)))
                                (uiop:temporary-directory))))
         (file (merge-pathnames (first (an:native-library-names component)) dir)))
    (ensure-directories-exist dir)
    (with-open-file (out file :direction :output :element-type '(unsigned-byte 8))
      (write-sequence (make-array 64 :element-type '(unsigned-byte 8) :initial-element 7) out))
    (unwind-protect
         (with-env ((an:native-library-env component) (uiop:native-namestring dir))
           (funcall fn (truename dir)))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(defun dir-count (dir)
  (count dir cffi:*foreign-library-directories* :test #'equal))

(deftest failed-load-keeps-foreign-library-directories
  ;; Issue #7: a refused library must not leave its directory behind.
  (testing "optional, new directory"
    (let ((cffi:*foreign-library-directories* '()))
      (call-with-bad-library
       (lib "optional-lib")
       (lambda (dir)
         (ok (null (handler-bind ((warning #'muffle-warning))
                     (an:load-native-library (lib "optional-lib")))))
         (ok (zerop (dir-count dir)) "directory not retained")
         (ok (null cffi:*foreign-library-directories*) "list unchanged")))))
  (testing "required, new directory"
    (let ((cffi:*foreign-library-directories* '()))
      (call-with-bad-library
       (lib "absent-lib")
       (lambda (dir)
         (ok (signals (an:load-native-library (lib "absent-lib"))
                      'cffi:load-foreign-library-error))
         (ok (zerop (dir-count dir)) "directory not retained")))))
  (testing "directory registered before"
    (dolist (name '("optional-lib" "absent-lib"))
      (call-with-bad-library
       (lib name)
       (lambda (dir)
         (let ((cffi:*foreign-library-directories* (list dir)))
           (handler-case (handler-bind ((warning #'muffle-warning))
                           (an:load-native-library (lib name)))
             (cffi:load-foreign-library-error () nil))
           (ok (equal (list dir) cffi:*foreign-library-directories*)
               (format nil "~A: earlier directory kept, once" name))))))))

(deftest not-found
  (let ((c (lib "absent-lib")))
    (ok (null (an:find-native-library c)))
    (ok (signals (an:load-native-library c) 'an:native-library-not-found))
    (let ((condition (handler-case (an:load-native-library c)
                       (an:native-library-not-found (e) e))))
      (ok (= (* 2 (length (an:native-library-names c)))
             (length (an:native-library-not-found-tried condition)))
          "every name in both directories tried")
      (ok (search "ABSENT_LIB_NATIVE" (princ-to-string condition)) "report names the override"))
    (ok (null (handler-bind ((an:native-library-not-found
                               (lambda (e) (declare (ignore e)) (invoke-restart 'continue))))
                (an:load-native-library c)))
        "CONTINUE skips")))

(defun compiler ()
  (find-if (lambda (cc) (ignore-errors (uiop:run-program (list cc "--version")) t))
           '("cc" "gcc" "clang")))

(deftest load-real-library
  (let ((cc (compiler)))
    (if (null cc)
        (skip "no C compiler on PATH")
        (let* ((dir (uiop:ensure-directory-pathname
                     (merge-pathnames (format nil "asdf-native-~36R/" (random (expt 36 8)))
                                      (uiop:temporary-directory))))
               (name (first (an:default-file-names "andemo")))
               (out (merge-pathnames name dir)))
          (ensure-directories-exist dir)
          (uiop:run-program (list cc "-shared" "-fPIC" "-o" (uiop:native-namestring out)
                                  (uiop:native-namestring (merge-pathnames "andemo.c" *fixture-dir*)))
                            :error-output :string)
          ;; The same object under verdemo's versioned name only.
          (uiop:copy-file out (merge-pathnames (first (an:native-library-names (lib "verdemo"))) dir))
          (unwind-protect
               (with-env ("ANDEMO_NATIVE" (uiop:native-namestring dir))
                 (let ((c (lib "andemo")))
                   (ok (equal (an:find-native-library c) (truename out)) "found through the env dir")
                   (an:load-native-library c)
                   (ok (equal (an:native-library-loaded-path c) (truename out)) "loaded by absolute path")
                   (ok (member (truename dir) cffi:*foreign-library-directories* :test #'equal)
                       "directory pushed for its dependencies")
                   (ok (= 43 (cffi:foreign-funcall "andemo_answer" :int 1 :int)) "symbol callable")
                   (ok (equal (an:library-loaded-path "asdf-native-fixture" "andemo") (truename out))
                       "library-loaded-path")
                   (ok (asdf:operation-done-p (asdf:make-operation 'asdf:load-op) c) "done once loaded")
                   ;; A fresh component (a reloaded .asd) must not reopen it.
                   (let ((fresh (make-instance 'an:native-library :name "andemo"
                                                                  :parent (fixture-system))))
                     (let ((before #+sbcl (length sb-alien::*shared-objects*) #-sbcl 0))
                       (an:load-native-library fresh)
                       (ok (= before #+sbcl (length sb-alien::*shared-objects*) #-sbcl 0)
                           "same path is not reopened")
                       (ok (= 43 (cffi:foreign-funcall "andemo_answer" :int 1 :int))
                           "still callable"))))
                 (with-env ("VERDEMO_NATIVE" (uiop:native-namestring dir))
                   (let ((v (lib "verdemo")))
                     (ok (equal (file-namestring (an:find-native-library v))
                                (first (an:native-library-names v)))
                         "versioned variant found"))))
            ;; Windows keeps a loaded DLL locked; leave the temp dir there.
            (handler-case (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)
              (file-error () nil)))))))

;;; Issue #5: in a :SERIAL T system the library's LOAD-OP runs in every fresh
;;; image, and must not make the cached fasls after it look stale. Each run
;;; below is a separate SBCL process on a copy of tests/fixture/serial/.

(defun child-source-registry (extra-dir)
  "Every directory of a system the test image has, plus EXTRA-DIR."
  (let ((dirs '()))
    (dolist (name (asdf:registered-systems))
      (let* ((s (asdf:find-system name nil))
             (file (and s (not (member (asdf:primary-system-name s) '("asdf" "uiop")
                                       :test #'string=))
                        (asdf:system-source-file s))))
        (when file
          (pushnew (namestring (uiop:pathname-directory-pathname file)) dirs :test #'string=))))
    `(:source-registry (:directory ,(namestring extra-dir))
                       ,@(mapcar (lambda (d) `(:directory ,d)) dirs)
                       :ignore-inherited-configuration)))

(defun run-child (dir)
  "Load asdf-native-serial from DIR in a fresh SBCL. → the names of the
fixture's files it compiled, and what ANSWER returned."
  (let ((script (merge-pathnames "child.lisp" dir)))
    ;; Text, not printed forms: this package does not exist in the child.
    (with-open-file (out script :direction :output :if-exists :supersede)
      (let ((*package* (find-package '#:keyword)))
        (format out "(require \"asdf\")
(asdf:initialize-source-registry '~S)
(asdf:initialize-output-translations '(:output-translations (~S t) :inherit-configuration))
(asdf:load-system \"asdf-native\")
(defmethod asdf:perform :after ((o asdf:compile-op) (c asdf:cl-source-file))
  (when (string= (asdf:primary-system-name c) \"asdf-native-serial\")
    (format t \"~~&COMPILED ~~A~~%\" (asdf:component-name c))))
(asdf:load-system \"asdf-native-serial\")
(format t \"~~&ANSWER ~~A~~%\" (funcall (find-symbol \"ANSWER\" \"ASDF-NATIVE-SERIAL\") 1))
"
                (child-source-registry dir) (namestring dir))))
    (multiple-value-bind (output error-output status)
        (uiop:run-program (list #+sbcl (uiop:native-namestring sb-ext:*runtime-pathname*)
                                #+sbcl "--core" #+sbcl (uiop:native-namestring sb-ext:*core-pathname*)
                                "--non-interactive" "--no-sysinit" "--no-userinit"
                                "--load" (uiop:native-namestring script))
                          :output :string :error-output :string :ignore-error-status t)
      (unless (zerop status)
        (error "Child image failed (~A):~%~A~%~A" status output error-output))
      (let ((compiled '()) (answer nil))
        (dolist (line (uiop:split-string output :separator '(#\Newline)))
          (let ((line (string-right-trim '(#\Return) line)))
            (cond ((uiop:string-prefix-p "COMPILED " line)
                   (push (subseq line 9) compiled))
                  ((uiop:string-prefix-p "ANSWER " line)
                   (setf answer (parse-integer line :start 7))))))
        (values (sort compiled #'string<) answer)))))

(defun build-andemo (cc dir)
  (let ((out (merge-pathnames (first (an:default-file-names "andemo")) dir)))
    (ensure-directories-exist out)
    (uiop:run-program (list cc "-shared" "-fPIC" "-o" (uiop:native-namestring out)
                            (uiop:native-namestring (merge-pathnames "andemo.c" *fixture-dir*)))
                      :error-output :string)
    out))

(deftest serial-fasls-survive-fresh-images
  (let ((cc (compiler)))
    (cond
      ((null cc) (skip "no C compiler on PATH"))
      #-sbcl (t (skip "child images are spawned on SBCL only"))
      (t
       (let ((dir (uiop:ensure-directory-pathname
                   (merge-pathnames (format nil "asdf-native-serial-~(~36R~)/" (random (expt 36 8)))
                                    (uiop:temporary-directory)))))
         (ensure-directories-exist dir)
         (dolist (f (uiop:directory-files (merge-pathnames "serial/" *fixture-dir*)))
           (uiop:copy-file f (merge-pathnames (file-namestring f) dir)))
         (build-andemo cc (merge-pathnames "native/" dir))
         (unwind-protect
              (progn
                (multiple-value-bind (compiled answer) (run-child dir)
                  (ok (equal compiled '("after" "before" "last")) "first image compiles all")
                  (ok (eql answer 43) "and calls the library"))
                (multiple-value-bind (compiled answer) (run-child dir)
                  (ok (null compiled) "second image compiles nothing")
                  (ok (eql answer 43) "but still loads the library"))
                ;; A newer library: the files after it recompile, the one before does not.
                (sleep 1.5)
                (build-andemo cc (merge-pathnames "native/" dir))
                (multiple-value-bind (compiled answer) (run-child dir)
                  (ok (equal compiled '("after" "last")) "a changed library recompiles what follows it")
                  (ok (eql answer 43)))
                (ok (null (run-child dir)) "then nothing again"))
           (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))))
