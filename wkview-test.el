;;; wkview-test.el --- ERT tests for wkview -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Filipe Regadas

;;; Commentary:

;; Unit tests for wkview.el covering Web Inspector, find-in-page, downloads,
;; cookie profiles, and user script / CSS / content-blocker configuration.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'wkview)

(defmacro wkview-test--with-mock-env (&rest body)
  "Run BODY with isolated wkview session state and mocked native calls."
  (declare (indent 0))
  `(let ((wkview--sessions (make-hash-table :test #'eql))
         (wkview--event-pending "")
         (wkview--content-config-applied nil)
         (wkview-inspectable t)
         (wkview-default-profile nil)
         (wkview-download-directory "~/Downloads")
         (wkview-user-scripts nil)
         (wkview-user-stylesheets nil)
         (wkview-content-block-rules nil)
         (next-sid 0)
         (created-profiles nil)
         (inspectable-calls nil)
         (loaded-urls nil)
         (created-buffers nil)
         (orig-generate-new-buffer (symbol-function 'generate-new-buffer)))
     (ignore next-sid created-profiles inspectable-calls loaded-urls created-buffers)
     (cl-letf (((symbol-function 'wkview--ensure-module) #'ignore)
               ((symbol-function 'wkview--sync-all) #'ignore)
               ((symbol-function 'wkview--create)
                (lambda (&optional profile)
                  (push profile created-profiles)
                  (cl-incf next-sid)))
               ((symbol-function 'wkview--destroy) #'ignore)
               ((symbol-function 'wkview--set-inspectable)
                (lambda (sid flag)
                  (push (cons sid flag) inspectable-calls)
                  t))
               ((symbol-function 'wkview--load-url)
                (lambda (sid url)
                  (push (cons sid url) loaded-urls)
                  t)))
       (unwind-protect
           (cl-letf (((symbol-function 'buffer-list)
                      (lambda (&optional _frame)
                        (cl-remove-if-not #'buffer-live-p created-buffers)))
                     ((symbol-function 'generate-new-buffer)
                      (lambda (name &optional inhibit-buffer-hooks)
                        (let ((b (funcall orig-generate-new-buffer
                                          name inhibit-buffer-hooks)))
                          (push b created-buffers)
                          b))))
             ,@body)
         (dolist (b created-buffers)
           (when (buffer-live-p b)
             (kill-buffer b)))))))

(defun wkview-test--capture-messages (fn)
  "Call FN and return list of formatted messages emitted via `message'."
  (let (msgs)
    (cl-letf (((symbol-function 'message)
               (lambda (fmt &rest args)
                 (when fmt
                   (push (apply #'format fmt args) msgs)))))
      (funcall fn))
    (nreverse msgs)))

;; --- Web Inspector ----------------------------------------------------------

(ert-deftest wkview-test-inspectable-applied-and-toggled ()
  (wkview-test--with-mock-env
    (let ((buf (wkview--open-buffer "https://example.com" t)))
      (should (equal inspectable-calls '((1 . t))))
      (with-current-buffer buf
        (should wkview--inspectable)
        (let ((msgs (wkview-test--capture-messages #'wkview-toggle-inspectable)))
          (should-not wkview--inspectable)
          (should (equal (car inspectable-calls) '(1 . nil)))
          (should (equal msgs '("wkview: Web Inspector disabled"))))
        (let ((msgs (wkview-test--capture-messages #'wkview-toggle-inspectable)))
          (should wkview--inspectable)
          (should (equal (car inspectable-calls) '(1 . t)))
          (should (equal msgs '("wkview: Web Inspector enabled"))))))))

(ert-deftest wkview-test-fixture-isolates-preexisting-buffers ()
  (let ((preexisting (generate-new-buffer "*wkview-preexisting*")))
    (unwind-protect
        (progn
          (with-current-buffer preexisting
            (wkview-mode)
            (setq wkview--session-id 999
                  wkview--profile nil))
          (wkview-test--with-mock-env
            (let ((fresh (wkview--open-buffer "https://isolated.test" nil nil)))
              (should-not (eq fresh preexisting))))
          (should (buffer-live-p preexisting)))
      (when (buffer-live-p preexisting)
        (with-current-buffer preexisting
          (setq wkview--session-id nil))
        (kill-buffer preexisting)))))

(ert-deftest wkview-test-inspectable-unsupported-macos ()
  (wkview-test--with-mock-env
    (cl-letf (((symbol-function 'wkview--set-inspectable)
               (lambda (_sid _flag) nil)))
      (let ((buf (wkview--open-buffer "https://example.com" t)))
        (with-current-buffer buf
          (should-not wkview--inspectable)
          (should-error (wkview-toggle-inspectable) :type 'user-error))))))

(ert-deftest wkview-test-open-buffer-cleans-up-on-create-error ()
  (wkview-test--with-mock-env
    (cl-letf (((symbol-function 'wkview--create)
               (lambda (&optional _profile)
                 (error "native create failed"))))
      (should-error (wkview--open-buffer "https://fail.example" t "work"))
      (should (= (length created-buffers) 1))
      (should-not (buffer-live-p (car created-buffers)))
      (should (null (buffer-list))))))

;; --- Find in page -----------------------------------------------------------

(ert-deftest wkview-test-find-commands-and-state ()
  (wkview-test--with-mock-env
    (let ((find-calls nil)
          (clear-calls nil)
          (buf (wkview--open-buffer "https://example.com" t)))
      (cl-letf (((symbol-function 'wkview--find)
                 (lambda (sid query back cs wrap)
                   (push (list sid query back cs wrap) find-calls)
                   t))
                ((symbol-function 'wkview--find-clear)
                 (lambda (sid)
                   (push sid clear-calls)
                   t)))
        (with-current-buffer buf
          (wkview-find "hello")
          (should (equal wkview--last-search "hello"))

          (wkview-find-next)

          (wkview-find-previous)

          (wkview-find "")
          (should-not wkview--last-search)

          (wkview-find "world")
          (wkview-find-clear)
          (should-not wkview--last-search)

          (should (equal (nreverse find-calls)
                         '((1 "hello" nil nil t)
                           (1 "hello" nil nil t)
                           (1 "hello" t nil t)
                           (1 "world" nil nil t))))
          (should (equal (nreverse clear-calls) '(1 1))))))))

(ert-deftest wkview-test-find-event-drain-messages ()
  (wkview-test--with-mock-env
    (let ((events '((find 1 t "present")
                    (find 1 nil "missing"))))
      (cl-letf (((symbol-function 'wkview--drain-events)
                 (lambda ()
                   (prog1 events (setq events nil)))))
        (let ((msgs (wkview-test--capture-messages
                     (lambda ()
                       (wkview--event-filter nil "find 1\n")))))
          (should (equal msgs '("wkview: no match for \"missing\""))))))))

(ert-deftest wkview-test-queued-events-drained-on-update-line ()
  (wkview-test--with-mock-env
    (let ((events '((download 1 finished "/tmp/stranded.pdf" nil)))
          (buf (wkview--open-buffer "https://example.com" t)))
      (cl-letf (((symbol-function 'featurep)
                 (lambda (feat &optional _sub) (eq feat 'wkview-module)))
                ((symbol-function 'wkview--info)
                 (lambda (_sid) '("https://example.com" "Example" nil 1.0)))
                ((symbol-function 'wkview--drain-events)
                 (lambda ()
                   (prog1 events (setq events nil)))))
        (let ((msgs (wkview-test--capture-messages
                     (lambda ()
                       (wkview--event-filter nil "update 1\n")))))
          (should (buffer-live-p buf))
          (should (equal msgs '("wkview: downloaded /tmp/stranded.pdf"))))))))

(ert-deftest wkview-test-event-filter-single-drain-per-chunk ()
  (wkview-test--with-mock-env
    (let ((drain-count 0)
          (events '((find 1 nil "needle")
                    (download 1 finished "/tmp/file.zip" nil)
                    (rules t nil)))
          (buf (wkview--open-buffer "https://example.com" t)))
      (cl-letf (((symbol-function 'featurep)
                 (lambda (feat &optional _sub) (eq feat 'wkview-module)))
                ((symbol-function 'wkview--info)
                 (lambda (_sid) '("https://example.com" "Example" nil 1.0)))
                ((symbol-function 'wkview--drain-events)
                 (lambda ()
                   (cl-incf drain-count)
                   (prog1 events (setq events nil)))))
        (let ((msgs (wkview-test--capture-messages
                     (lambda ()
                       (wkview--event-filter nil "find 1\ndownload 1\nrules 0\nupdate 1\n")))))
          (should (buffer-live-p buf))
          (should (= drain-count 1))
          (should (equal msgs
                         '("wkview: no match for \"needle\""
                           "wkview: downloaded /tmp/file.zip"
                           "wkview: content rules active"))))))))

;; --- Downloads --------------------------------------------------------------

(ert-deftest wkview-test-download-dir-sync ()
  (wkview-test--with-mock-env
    (let ((synced nil)
          (wkview-download-directory "~/tmp-downloads"))
      (cl-letf (((symbol-function 'featurep)
                 (lambda (feat &optional _sub) (eq feat 'wkview-module)))
                ((symbol-function 'wkview--set-download-dir)
                 (lambda (dir) (setq synced dir) t)))
        (wkview--sync-download-dir)
        (should (equal synced (expand-file-name "~/tmp-downloads")))
        ;; Watcher syncs live updates automatically.
        (setq wkview-download-directory "~/other-downloads")
        (should (equal synced (expand-file-name "~/other-downloads")))))))

(ert-deftest wkview-test-download-dir-watcher-let-unlet ()
  (wkview-test--with-mock-env
    (let ((calls nil))
      (cl-letf (((symbol-function 'featurep)
                 (lambda (feat &optional _sub) (eq feat 'wkview-module)))
                ((symbol-function 'wkview--set-download-dir)
                 (lambda (dir) (push dir calls) t)))
        (let ((outer wkview-download-directory))
          (let ((wkview-download-directory "/tmp/a"))
            (setq wkview-download-directory "/tmp/b"))
          (should (equal (nreverse calls)
                         (list (wkview--expand-local-file-name "/tmp/a")
                               (wkview--expand-local-file-name "/tmp/b")
                               (wkview--expand-local-file-name outer)))))))
    ;; Unwinding back to a pre-existing remote value must not error or block restore.
    (let ((calls nil))
      (cl-letf (((symbol-function 'featurep)
                 (lambda (feat &optional _sub) (eq feat 'wkview-module)))
                ((symbol-function 'wkview--set-download-dir)
                 (lambda (dir) (push dir calls) t)))
        (let ((orig wkview-download-directory))
          (unwind-protect
              (progn
                (remove-variable-watcher 'wkview-download-directory #'wkview--on-download-dir-change)
                (setq wkview-download-directory "/ssh:host:/tmp/dl")
                (add-variable-watcher 'wkview-download-directory #'wkview--on-download-dir-change)
                (let ((wkview-download-directory "/tmp/local"))
                  (should (equal wkview-download-directory "/tmp/local")))
                (should (equal wkview-download-directory "/ssh:host:/tmp/dl"))
                (should (equal (nreverse calls)
                               (list (wkview--expand-local-file-name "/tmp/local") nil))))
            (remove-variable-watcher 'wkview-download-directory #'wkview--on-download-dir-change)
            (setq wkview-download-directory orig)
            (add-variable-watcher 'wkview-download-directory #'wkview--on-download-dir-change)))))))

(ert-deftest wkview-test-tramp-inline-probe-and-explicit-remote-error ()
  (wkview-test--with-mock-env
    (let* ((handler-called nil)
           (spy-handler (lambda (op &rest args)
                          (setq handler-called (cons op args))
                          (error "file handler must not be called")))
           (file-name-handler-alist
            (cons (cons "\\`/https:" spy-handler) file-name-handler-alist)))
      (should (equal (wkview--resolve-user-scripts '("/https:/.test(location.href);"))
                     '(("/https:/.test(location.href);" document-end t))))
      (should-not handler-called)
      (should (equal (wkview--resolve-user-stylesheets '("/https:foo { color: red; }"))
                     '("/https:foo { color: red; }")))
      (should-not handler-called))
    (should-error (wkview--sync-download-dir-value "/ssh:host:/tmp/dl")
                  :type 'user-error)
    (should-error (wkview--read-file-string "/ssh:host:/tmp/dl")
                  :type 'user-error)
    ;; Remote paths with /../ or // must not canonicalize to a local file before file-remote-p.
    (let* ((tmp-dir (make-temp-file "wkview-remote-canon-" t))
           (rules-file (expand-file-name "rules.json" tmp-dir))
           (css-file (expand-file-name "style.css" tmp-dir))
           (js-file (expand-file-name "script.js" tmp-dir)))
      (unwind-protect
          (progn
            (with-temp-file rules-file (insert "[{\"trigger\":{\"url-filter\":\"x\"},\"action\":{\"type\":\"block\"}}]"))
            (with-temp-file css-file (insert "body { color: red; }"))
            (with-temp-file js-file (insert "console.log(1);"))
            (should-error (wkview--resolve-content-rules (concat "/ssh:host:/" rules-file))
                          :type 'user-error)
            (should-error (wkview--resolve-user-stylesheets (list (concat "/ssh:host:/" css-file)))
                          :type 'user-error)
            (should-error (wkview--resolve-user-scripts (list (concat "/ssh:host:/" js-file)))
                          :type 'user-error))
        (delete-directory tmp-dir t)))))

(ert-deftest wkview-test-tramp-default-dir-and-directory-collision ()
  (wkview-test--with-mock-env
    (let* ((tmp-dir (make-temp-file "wkview-dir-" t))
           (synced nil)
           (wkview-download-directory "relative-dl"))
      (unwind-protect
          (let ((default-directory "/ssh:fake-remote-host:/var/tmp/"))
            (cl-letf (((symbol-function 'featurep)
                       (lambda (feat &optional _sub) (eq feat 'wkview-module)))
                      ((symbol-function 'wkview--set-download-dir)
                       (lambda (dir) (setq synced dir) t)))
              (wkview--sync-download-dir)
              (should-not (file-remote-p synced))
              (should (equal synced
                             (let ((file-name-handler-alist nil))
                               (expand-file-name "relative-dl" "~/"))))
              ;; Inline JS/CSS must not touch TRAMP when default-directory is remote.
              (should (equal (wkview--resolve-user-scripts '("console.log(42);"))
                             '(("console.log(42);" document-end t))))
              (should (equal (wkview--resolve-user-stylesheets '("body { margin: 0; }"))
                             '("body { margin: 0; }")))
              ;; A directory path must not trigger insert-file-contents file-error.
              (should (equal (wkview--resolve-user-scripts (list tmp-dir))
                             (list (list tmp-dir 'document-end t))))
              (should (equal (wkview--resolve-user-stylesheets (list tmp-dir))
                             (list tmp-dir)))
              (should-error (wkview--read-file-string tmp-dir)
                            :type 'user-error)))
        (delete-directory tmp-dir t)))))

(ert-deftest wkview-test-download-event-drain-messages ()
  (wkview-test--with-mock-env
    (let ((events '((download 1 started "/tmp/report.pdf" nil)
                    (download 1 finished "/tmp/report.pdf" nil)
                    (download 1 failed "/tmp/broken.zip" "Network lost"))))
      (cl-letf (((symbol-function 'wkview--drain-events)
                 (lambda ()
                   (prog1 events (setq events nil)))))
        (let ((msgs (wkview-test--capture-messages
                     (lambda ()
                       (wkview--event-filter nil "download 1\n")))))
          (should (equal msgs
                         '("wkview: downloading report.pdf..."
                           "wkview: downloaded /tmp/report.pdf"
                           "wkview: download failed (broken.zip): Network lost"))))))))

;; --- Cookie profiles --------------------------------------------------------

(ert-deftest wkview-test-profile-reuse-and-mode-line ()
  (wkview-test--with-mock-env
    (let* ((buf-default (wkview--open-buffer "https://default.test" nil nil))
           (buf-inc (wkview--open-buffer "https://inc.test" nil 'ephemeral))
           (buf-work (wkview--open-buffer "https://work.test" nil "work"))
           (buf-ephem-str (wkview--open-buffer "https://ephem-str.test" nil "ephemeral")))
      ;; All four profiles must get distinct buffers.
      (should-not (eq buf-default buf-inc))
      (should-not (eq buf-default buf-work))
      (should-not (eq buf-inc buf-work))
      (should-not (eq buf-inc buf-ephem-str))

      ;; Mode-line tags match each profile.
      (should (equal (with-current-buffer buf-default (wkview--mode-line)) "WKView"))
      (should (equal (with-current-buffer buf-inc (wkview--mode-line)) "WKView[INC]"))
      (should (equal (with-current-buffer buf-work (wkview--mode-line)) "WKView[work]"))
      (should (equal (with-current-buffer buf-ephem-str (wkview--mode-line)) "WKView[ephemeral]"))

      ;; Reusing with matching profile reuses the exact buffer.
      (should (eq (wkview--open-buffer "https://default2.test" nil nil) buf-default))
      (should (eq (wkview--open-buffer "https://inc2.test" nil 'ephemeral) buf-inc))
      (should (eq (wkview--open-buffer "https://work2.test" nil "work") buf-work))
      (should (eq (wkview--open-buffer "https://ephem-str2.test" nil "ephemeral") buf-ephem-str))

      ;; Explicit buffer arg only reused when profile matches.
      (should (eq (wkview--open-buffer "https://work3.test" buf-work "work") buf-work))
      (let ((mismatch (wkview--open-buffer "https://mismatch.test" buf-work "personal")))
        (should-not (eq mismatch buf-work))
        (should (equal (buffer-local-value 'wkview--profile mismatch) "personal")))

      ;; Dead buffer fallback creates a fresh buffer.
      (kill-buffer buf-work)
      (let ((fresh (wkview--open-buffer "https://work4.test" buf-work "work")))
        (should (buffer-live-p fresh))
        (should-not (eq fresh buf-work))
        (should (equal (buffer-local-value 'wkview--profile fresh) "work")))

      ;; Exact sequence of native wkview--create calls.
      (should (equal (nreverse created-profiles)
                     '(nil ephemeral "work" "ephemeral" "personal" "work"))))))

(ert-deftest wkview-test-mutable-profile-string-copied ()
  (wkview-test--with-mock-env
    (let* ((prof (copy-sequence "work"))
           (buf (wkview--open-buffer "https://work.test" nil prof)))
      (aset prof 0 ?X)
      (should (equal (buffer-local-value 'wkview--profile buf) "work"))
      (should (eq (wkview--open-buffer "https://work2.test" nil "work") buf))
      (let ((other (wkview--open-buffer "https://xork.test" nil prof)))
        (should-not (eq other buf))
        (should (equal (buffer-local-value 'wkview--profile other) "Xork"))))))

(ert-deftest wkview-test-new-session-preserves-profile ()
  (wkview-test--with-mock-env
    (cl-letf (((symbol-function 'switch-to-buffer) #'identity))
      (let* ((inc1 (wkview-browse-url-ephemeral "https://inc1.test"))
             (inc2 (with-current-buffer inc1
                     (wkview-new-session "https://inc2.test")))
             (work1 (wkview-browse-url-profile "https://work1.test" "work"))
             (work2 (with-current-buffer work1
                      (wkview-new-session "https://work2.test")))
             (wkview-default-profile "default-prof")
             (outside (with-temp-buffer
                        (wkview-new-session "https://outside.test"))))
        (should-not (eq inc1 inc2))
        (should (eq (buffer-local-value 'wkview--profile inc2) 'ephemeral))
        (should-not (eq work1 work2))
        (should (equal (buffer-local-value 'wkview--profile work2) "work"))
        (should (equal (buffer-local-value 'wkview--profile outside) "default-prof"))
        (should (equal (nreverse created-profiles)
                       '(ephemeral ephemeral "work" "work" "default-prof")))))))

(ert-deftest wkview-test-browse-url-profile-commands ()
  (wkview-test--with-mock-env
    (cl-letf (((symbol-function 'switch-to-buffer) #'identity))
      (let ((b1 (wkview-browse-url-ephemeral "https://incognito.test"))
            (b2 (wkview-browse-url-profile "https://corp.test" "corp")))
        (should (eq (buffer-local-value 'wkview--profile b1) 'ephemeral))
        (should (equal (buffer-local-value 'wkview--profile b2) "corp"))
        (should-error (wkview-browse-url-profile "https://bad.test" "")
                      :type 'user-error)
        (should (equal (nreverse created-profiles) '(ephemeral "corp")))))))

;; --- User scripts, CSS, and content blocking --------------------------------

(ert-deftest wkview-test-resolve-user-scripts ()
  (let* ((tmp-dir (make-temp-file "wkview-test-" t))
         (js-file (expand-file-name "injected.js" tmp-dir)))
    (unwind-protect
        (progn
          (with-temp-file js-file
            (insert "console.log('from-file');"))
          (let ((resolved
                 (wkview--resolve-user-scripts
                  (list "console.log('inline');"
                        js-file
                        '(:source "window.x = 1;" :at document-start :all-frames t)
                        `(:file ,js-file :at document-end)))))
            (should (equal resolved
                           '(("console.log('inline');" document-end t)
                             ("console.log('from-file');" document-end t)
                             ("window.x = 1;" document-start nil)
                             ("console.log('from-file');" document-end t)))))
          (should-error (wkview--resolve-user-scripts '((:source "x" :at invalid)))
                        :type 'user-error)
          (should-error (wkview--resolve-user-scripts '((:at document-start)))
                        :type 'user-error))
      (delete-directory tmp-dir t))))

(ert-deftest wkview-test-resolve-user-stylesheets ()
  (let* ((tmp-dir (make-temp-file "wkview-test-" t))
         (css-file (expand-file-name "dark.css" tmp-dir)))
    (unwind-protect
        (progn
          (with-temp-file css-file
            (insert "body { background: #111; }"))
          (should (equal (wkview--resolve-user-stylesheets
                          (list "a { color: red; }" css-file))
                         '("a { color: red; }" "body { background: #111; }")))
          (should-error (wkview--resolve-user-stylesheets
                         (list (expand-file-name "missing.css" tmp-dir)))
                        :type 'user-error))
      (delete-directory tmp-dir t))))

(ert-deftest wkview-test-resolve-content-rules ()
  (let* ((tmp-dir (make-temp-file "wkview-test-" t))
         (f1 (expand-file-name "rules1.json" tmp-dir))
         (f2 (expand-file-name "rules2.json" tmp-dir))
         (fempty (expand-file-name "empty.json" tmp-dir)))
    (unwind-protect
        (progn
          (with-temp-file f1
            (insert "[{\"trigger\":{\"url-filter\":\"ads\\\\.\"},\"action\":{\"type\":\"block\"}}]"))
          (with-temp-file f2
            (insert "[{\"trigger\":{\"url-filter\":\"track\\\\.\"},\"action\":{\"type\":\"block\"}}]"))
          (with-temp-file fempty
            (insert " [ \n ] "))
          ;; Nil & empty (including empty JSON arrays)
          (should-not (wkview--resolve-content-rules nil))
          (should-not (wkview--resolve-content-rules ""))
          (should-not (wkview--resolve-content-rules "[]"))
          (should-not (wkview--resolve-content-rules "[  \n\t ]"))
          (should-not (wkview--resolve-content-rules fempty))
          (should-not (wkview--resolve-content-rules '()))
          (should-not (wkview--resolve-content-rules '([] "[]")))
          ;; Single raw JSON string
          (should (equal (wkview--resolve-content-rules "[{\"a\":1}]") "[{\"a\":1}]"))
          ;; Single file
          (should (string-prefix-p "[" (wkview--resolve-content-rules f1)))
          ;; Merged list of files + raw JSON + vector
          (let* ((merged-json
                  (wkview--resolve-content-rules
                   (list f1
                         f2
                         "[{\"trigger\":{\"url-filter\":\"raw\"},\"action\":{\"type\":\"block\"}}]"
                         [((trigger . ((url-filter . "vec")))
                           (action . ((type . "block"))))])))
                 (parsed (json-parse-string merged-json :array-type 'list :object-type 'alist)))
            (should (= (length parsed) 4)))
          ;; Invalid JSON in list signals user-error
          (should-error (wkview--resolve-content-rules '("[not-json"))
                        :type 'user-error))
      (delete-directory tmp-dir t))))

(ert-deftest wkview-test-content-rules-json-whitespace-in-elisp-mode ()
  (let* ((tmp-dir (make-temp-file "wkview-ws-" t))
         (f-nl (expand-file-name "nl.json" tmp-dir))
         (f-ff (expand-file-name "ff.json" tmp-dir)))
    (unwind-protect
        (progn
          (with-temp-file f-nl (insert "[\n]"))
          (with-temp-file f-ff (insert "[\f]"))
          (with-temp-buffer
            (emacs-lisp-mode)
            (should-not (wkview--resolve-content-rules "[\n]"))
            (should (equal (wkview--resolve-content-rules "[\f]") "[\f]"))
            (should-not (wkview--resolve-content-rules f-nl))
            (should (equal (wkview--resolve-content-rules f-ff) "[\f]"))))
      (delete-directory tmp-dir t))))

(ert-deftest wkview-test-failed-content-config-does-not-latch ()
  (wkview-test--with-mock-env
    (let ((pushed-rules 'unset)
          (wkview-user-scripts '("/nonexistent/wkview-missing-script.js")))
      (cl-letf (((symbol-function 'wkview--set-user-scripts) #'ignore)
                ((symbol-function 'wkview--set-user-stylesheets) #'ignore)
                ((symbol-function 'wkview--set-content-rules)
                 (lambda (r) (setq pushed-rules r) t)))
        (should-error (wkview-reload-content-config) :type 'user-error)
        (should-not wkview--content-config-applied)
        ;; Fixing config and retrying succeeds and sets the flag.
        (setq wkview-user-scripts '("window.__ok = true;"))
        (wkview-reload-content-config)
        (should wkview--content-config-applied)
        (should-not pushed-rules)))))

(ert-deftest wkview-test-reload-content-config-and-rules-events ()
  (wkview-test--with-mock-env
    (let ((pushed-scripts nil)
          (pushed-styles nil)
          (pushed-rules 'unset)
          (wkview-user-scripts '("console.log(1);"))
          (wkview-user-stylesheets '("body { color: black; }"))
          (wkview-content-block-rules "[{\"trigger\":{\"url-filter\":\".*\"},\"action\":{\"type\":\"block\"}}]"))
      (cl-letf (((symbol-function 'wkview--set-user-scripts)
                 (lambda (s) (setq pushed-scripts s) t))
                ((symbol-function 'wkview--set-user-stylesheets)
                 (lambda (c) (setq pushed-styles c) t))
                ((symbol-function 'wkview--set-content-rules)
                 (lambda (r) (setq pushed-rules r) t)))
        (let ((msgs (wkview-test--capture-messages
                     (lambda ()
                       (call-interactively #'wkview-reload-content-config)))))
          (should (equal msgs
                         '("wkview: reloaded content config (1 script(s), 1 stylesheet(s), rules compiling...)"))))
        (should (equal pushed-scripts '(("console.log(1);" document-end t))))
        (should (equal pushed-styles '("body { color: black; }")))
        (should (equal pushed-rules wkview-content-block-rules)))
      ;; Rules compile success and error event drains
      (let ((events '((rules t nil)
                      (rules nil "Invalid JSON rule"))))
        (cl-letf (((symbol-function 'wkview--drain-events)
                   (lambda () (prog1 events (setq events nil)))))
          (let ((msgs (wkview-test--capture-messages
                       (lambda ()
                         (wkview--event-filter nil "rules 0\n")))))
            (should (equal msgs
                           '("wkview: content rules active"
                             "wkview: content rules error: Invalid JSON rule")))))))))

(provide 'wkview-test)
;;; wkview-test.el ends here
