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
         (created-buffers nil))
     (ignore next-sid created-profiles inspectable-calls loaded-urls)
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
           (progn ,@body)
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
      (push buf created-buffers)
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

(ert-deftest wkview-test-inspectable-unsupported-macos ()
  (wkview-test--with-mock-env
    (let ((buf (wkview--open-buffer "https://example.com" t)))
      (push buf created-buffers)
      (cl-letf (((symbol-function 'wkview--set-inspectable)
                 (lambda (_sid _flag) nil)))
        (with-current-buffer buf
          (should-error (wkview-toggle-inspectable) :type 'user-error))))))

;; --- Find in page -----------------------------------------------------------

(ert-deftest wkview-test-find-commands-and-state ()
  (wkview-test--with-mock-env
    (let ((find-calls nil)
          (clear-calls nil)
          (buf (wkview--open-buffer "https://example.com" t)))
      (push buf created-buffers)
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
          (should (equal (car find-calls) '(1 "hello" nil nil t)))

          (wkview-find-next)
          (should (equal (car find-calls) '(1 "hello" nil nil t)))

          (wkview-find-previous)
          (should (equal (car find-calls) '(1 "hello" t nil t)))

          (wkview-find "")
          (should-not wkview--last-search)
          (should (equal clear-calls '(1)))

          (wkview-find "world")
          (wkview-find-clear)
          (should-not wkview--last-search)
          (should (equal clear-calls '(1 1))))))))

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
        (should (equal synced (expand-file-name "~/tmp-downloads")))))))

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
      (setq created-buffers (list buf-default buf-inc buf-work buf-ephem-str))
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
        (push mismatch created-buffers)
        (should-not (eq mismatch buf-work))
        (should (equal (buffer-local-value 'wkview--profile mismatch) "personal")))

      ;; Dead buffer fallback creates a fresh buffer.
      (kill-buffer buf-work)
      (let ((fresh (wkview--open-buffer "https://work4.test" buf-work "work")))
        (push fresh created-buffers)
        (should (buffer-live-p fresh))
        (should-not (eq fresh buf-work))
        (should (equal (buffer-local-value 'wkview--profile fresh) "work"))))))

(ert-deftest wkview-test-browse-url-profile-commands ()
  (wkview-test--with-mock-env
    (cl-letf (((symbol-function 'switch-to-buffer) #'identity))
      (let ((b1 (wkview-browse-url-ephemeral "https://incognito.test"))
            (b2 (wkview-browse-url-profile "https://corp.test" "corp")))
        (setq created-buffers (list b1 b2))
        (should (eq (buffer-local-value 'wkview--profile b1) 'ephemeral))
        (should (equal (buffer-local-value 'wkview--profile b2) "corp"))
        (should-error (wkview-browse-url-profile "https://bad.test" "")
                      :type 'user-error)))))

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
         (f2 (expand-file-name "rules2.json" tmp-dir)))
    (unwind-protect
        (progn
          (with-temp-file f1
            (insert "[{\"trigger\":{\"url-filter\":\"ads\\\\.\"},\"action\":{\"type\":\"block\"}}]"))
          (with-temp-file f2
            (insert "[{\"trigger\":{\"url-filter\":\"track\\\\.\"},\"action\":{\"type\":\"block\"}}]"))
          ;; Nil & empty
          (should-not (wkview--resolve-content-rules nil))
          (should-not (wkview--resolve-content-rules ""))
          (should-not (wkview--resolve-content-rules '()))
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

(ert-deftest wkview-test-reload-content-config-and-rules-error ()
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
        (wkview-reload-content-config)
        (should (equal pushed-scripts '(("console.log(1);" document-end t))))
        (should (equal pushed-styles '("body { color: black; }")))
        (should (equal pushed-rules wkview-content-block-rules)))
      ;; Rules compile error event drain
      (let ((events '((rules "Invalid JSON rule"))))
        (cl-letf (((symbol-function 'wkview--drain-events)
                   (lambda () (prog1 events (setq events nil)))))
          (let ((msgs (wkview-test--capture-messages
                       (lambda ()
                         (wkview--event-filter nil "rules 0\n")))))
            (should (equal msgs '("wkview: content rules error: Invalid JSON rule")))))))))

(provide 'wkview-test)
;;; wkview-test.el ends here
