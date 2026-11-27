;;; wkview.el --- Native macOS WKWebView buffers for Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Filipe Regadas

;; Author: Filipe Regadas <oss@regadas.email>
;; Version: 0.1.0
;; Package-Requires: ((emacs "28.1"))
;; Keywords: hypermedia, tools, macos
;; URL: https://github.com/regadas/wkview.el

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Native macOS WKWebView dynamic module for Emacs NS: one WKWebView per
;; Emacs buffer, positioned directly from `window-inside-pixel-edges' so
;; splits, resizes, popups, and workspace switches stay cleanly aligned.
;; Requires graphical macOS NS Emacs 28+ built with dynamic modules (no
;; `--with-xwidgets' required).

;;; Code:

(require 'browse-url)
(require 'cl-lib)
(require 'subr-x)

(defgroup wkview nil
  "Native macOS WKWebView buffers."
  :group 'external
  :prefix "wkview-")

(defcustom wkview-scroll-step 120
  "Pixels to scroll per `wkview-scroll-down' / `wkview-scroll-up' call."
  :type 'integer)

(defcustom wkview-auto-compile t
  "When non-nil, compile `wkview-module.dylib' automatically if missing or stale."
  :type 'boolean)

(defcustom wkview-inspectable t
  "When non-nil, allow Safari Web Inspector to attach to WKWebView sessions.
Requires macOS 13.3+."
  :type 'boolean)

(defcustom wkview-download-directory "~/Downloads"
  "Directory where WebKit downloads are saved."
  :type 'directory)

(defcustom wkview-default-profile nil
  "Default cookie/storage profile for new WebKit sessions.
Value may be nil (default persistent store), the symbol `ephemeral'
(incognito, non-persistent), or a non-empty string naming a persistent
profile (requires macOS 14.0+)."
  :type '(choice (const :tag "Default" nil)
                 (const :tag "Ephemeral (incognito)" ephemeral)
                 (string :tag "Named profile")))

(defcustom wkview-user-scripts nil
  "User scripts injected into every WebKit session.
Each element is either a string (path to a readable JS file or inline
JavaScript) or a plist with keys `:source', `:file', `:at'
\(`document-start' or `document-end', default `document-end'), and
`:all-frames' (non-nil to inject into subframes as well).
Call `wkview-reload-content-config' after changing this variable."
  :type '(repeat (choice string (plist :key-type symbol :value-type sexp))))

(defcustom wkview-user-stylesheets nil
  "Custom CSS stylesheets injected into every WebKit session.
Each element is either a `.css' file path or a raw CSS string.
Call `wkview-reload-content-config' after changing this variable."
  :type '(repeat string))

(defcustom wkview-content-block-rules nil
  "WebKit Content Blocker JSON rules applied to every WebKit session.
May be nil, a JSON file path, a raw JSON array string, a vector of rule
alists, or a list of such sources merged into one JSON rule array.
Call `wkview-reload-content-config' after changing this variable."
  :type '(choice (const :tag "None" nil)
                 string
                 (repeat sexp)))

(defvar wkview--module-dir
  (file-name-directory (or load-file-name buffer-file-name default-directory))
  "Directory containing `wkview-module.dylib'.")

(defvar wkview--sessions (make-hash-table :test #'eql)
  "Map of session ID -> buffer.")

(defvar wkview--frame-ids (make-hash-table :test #'eq :weakness 'key)
  "Weak map of Emacs NS frame -> macOS NSWindow windowNumber.")

(defvar wkview--bind-counter 0)
(defvar wkview--event-proc nil)
(defvar wkview--event-pending "")
(defvar wkview--defer-event-drain nil)
(defvar wkview--event-drain-needed nil)
(defvar wkview--syncing nil)
(defvar wkview--hooks-installed nil)
(defvar wkview--content-config-applied nil)

(defvar-local wkview--session-id nil)
(defvar-local wkview--window nil)
(defvar-local wkview--url "")
(defvar-local wkview--title "")
(defvar-local wkview--loading nil)
(defvar-local wkview--zoom 1.0)
(defvar-local wkview--focused nil)
(defvar-local wkview--inspectable nil)
(defvar-local wkview--last-search nil)
(defvar-local wkview--profile nil)

(declare-function wkview--set-notify-process "wkview-module")
(declare-function wkview--bind-frame "wkview-module")
(declare-function wkview--create "wkview-module")
(declare-function wkview--destroy "wkview-module")
(declare-function wkview--load-url "wkview-module")
(declare-function wkview--place "wkview-module")
(declare-function wkview--hide "wkview-module")
(declare-function wkview--focus "wkview-module")
(declare-function wkview--blur "wkview-module")
(declare-function wkview--focused-p "wkview-module")
(declare-function wkview--reload "wkview-module")
(declare-function wkview--back "wkview-module")
(declare-function wkview--forward "wkview-module")
(declare-function wkview--set-zoom "wkview-module")
(declare-function wkview--eval-js "wkview-module")
(declare-function wkview--set-inspectable "wkview-module")
(declare-function wkview--find "wkview-module")
(declare-function wkview--find-clear "wkview-module")
(declare-function wkview--set-download-dir "wkview-module")
(declare-function wkview--set-user-scripts "wkview-module")
(declare-function wkview--set-user-stylesheets "wkview-module")
(declare-function wkview--set-content-rules "wkview-module")
(declare-function wkview--drain-events "wkview-module")
(declare-function wkview--info "wkview-module")
(declare-function evil-set-initial-state "evil")
(declare-function evil-define-key* "evil")

(defun wkview--find-emacs-include ()
  "Return a directory containing `emacs-module.h', or nil."
  (cl-find-if
   (lambda (dir)
     (and dir (file-exists-p (expand-file-name "emacs-module.h" dir))))
   (list (expand-file-name "../../../include" data-directory)
         (expand-file-name "../Resources/include" invocation-directory)
         (expand-file-name "../include" invocation-directory)
         "/opt/homebrew/include"
         "/usr/local/include")))

;;;###autoload
(defun wkview-compile-module ()
  "Compile the native `wkview-module.dylib' dynamic module."
  (interactive)
  (unless (executable-find "make")
    (user-error "Cannot compile wkview module: `make' not found in PATH"))
  (let* ((default-directory wkview--module-dir)
         (include-dir (wkview--find-emacs-include))
         (buf (get-buffer-create "*wkview-compile*"))
         (args (append (list "-B")
                       (when include-dir
                         (list (format "EMACS_INCLUDE=%s" include-dir))))))
    (unless include-dir
      (user-error "Cannot find `emacs-module.h'; run `make EMACS_INCLUDE=/path/to/include' in %s"
                  wkview--module-dir))
    (with-current-buffer buf
      (erase-buffer))
    (message "wkview: compiling native module...")
    (let ((status (apply #'call-process "make" nil buf nil args)))
      (if (zerop status)
          (progn
            (kill-buffer buf)
            (message "wkview: compiled wkview-module.dylib"))
        (pop-to-buffer buf)
        (user-error "wkview: failed to compile module (exit %s); see *wkview-compile*"
                    status)))))

(defun wkview--expand-local-file-name (path)
  "Expand PATH as a local file name without TRAMP or remote `default-directory'."
  (let* ((base (if (and default-directory (file-remote-p default-directory))
                   (let ((file-name-handler-alist nil))
                     (expand-file-name "~/"))
                 default-directory))
         (file-name-handler-alist nil)
         (default-directory (or base (expand-file-name "~/"))))
    (expand-file-name path)))

(defun wkview--sync-download-dir-value (dir)
  "Push DIR to the native module if loaded."
  (when (and (stringp dir) (file-remote-p dir))
    (user-error "wkview: download directory must be local: %s" dir))
  (when (and (featurep 'wkview-module)
             (fboundp 'wkview--set-download-dir))
    (wkview--set-download-dir
     (when (and (stringp dir)
                (not (string-empty-p dir)))
       (wkview--expand-local-file-name dir)))))

(defun wkview--sync-download-dir ()
  "Push `wkview-download-directory' to the native module."
  (wkview--sync-download-dir-value wkview-download-directory))

(defun wkview--on-download-dir-change (_symbol newval operation where)
  "Sync `wkview-download-directory' to the native module when set."
  (when (and (memq operation '(set let unlet)) (null where))
    (if (and (eq operation 'unlet)
             (stringp newval)
             (file-remote-p newval))
        (wkview--sync-download-dir-value nil)
      (wkview--sync-download-dir-value newval))))

(add-variable-watcher 'wkview-download-directory #'wkview--on-download-dir-change)

(defun wkview--read-file-string (path)
  "Read UTF-8 contents of regular file at PATH or signal `user-error'."
  (when (file-remote-p path)
    (user-error "wkview: file must be local: %s" path))
  (let ((expanded (wkview--expand-local-file-name path))
        (file-name-handler-alist nil))
    (unless (and (file-regular-p expanded) (file-readable-p expanded))
      (user-error "wkview: cannot read file %s" expanded))
    (with-temp-buffer
      (insert-file-contents expanded)
      (buffer-string))))

(defun wkview--resolve-user-scripts (scripts)
  "Normalize SCRIPTS into native `(source injection-time main-frame-only)' tuples."
  (mapcar
   (lambda (item)
     (cond
      ((stringp item)
       (let* ((single-line (not (string-match-p "\n" item)))
              (expanded (and single-line (wkview--expand-local-file-name item)))
              (readable (and single-line
                             (let ((file-name-handler-alist nil))
                               (and (file-regular-p expanded)
                                    (file-readable-p expanded)))))
              (source (cond
                       (readable
                        (wkview--read-file-string item))
                       ((and single-line (string-match-p "\\.js\\'" item))
                        (wkview--read-file-string item))
                       (t item))))
         (list source 'document-end t)))
      ((and (listp item) (keywordp (car item)))
       (let* ((file (plist-get item :file))
              (src (plist-get item :source))
              (at (or (plist-get item :at) 'document-end))
              (all-frames (plist-get item :all-frames))
              (source (cond
                       (file (wkview--read-file-string file))
                       ((stringp src) src)
                       (t (user-error "wkview: user script plist needs :source or :file")))))
         (unless (memq at '(document-start document-end))
           (user-error "wkview: invalid script :at value %S" at))
         (list source at (not all-frames))))
      (t
       (user-error "wkview: invalid user script entry %S" item))))
   scripts))

(defun wkview--resolve-user-stylesheets (sheets)
  "Normalize SHEETS into a list of raw CSS strings."
  (mapcar
   (lambda (item)
     (unless (stringp item)
       (user-error "wkview: invalid stylesheet entry %S" item))
     (let* ((single-line (not (string-match-p "\n" item)))
            (expanded (and single-line (wkview--expand-local-file-name item)))
            (readable (and single-line
                           (let ((file-name-handler-alist nil))
                             (and (file-regular-p expanded)
                                  (file-readable-p expanded))))))
       (cond
        ((and single-line (string-match-p "\\.css\\'" item))
         (wkview--read-file-string item))
        (readable
         (wkview--read-file-string item))
        (t item))))
   sheets))

(defun wkview--parse-rule-array (item)
  "Parse one content-blocker rule source ITEM into a list of rule objects."
  (cond
   ((null item) nil)
   ((vectorp item) (append item nil))
   ((stringp item)
    (let ((trimmed (string-trim item)))
      (if (string-empty-p trimmed)
          nil
        (let* ((raw (if (string-prefix-p "[" trimmed)
                        trimmed
                      (wkview--read-file-string trimmed)))
               (parsed (condition-case err
                           (json-parse-string raw
                                              :object-type 'alist
                                              :array-type 'array
                                              :null-object :null
                                              :false-object :false)
                         (error
                          (user-error "wkview: invalid content-block JSON: %s"
                                      (error-message-string err))))))
          (unless (vectorp parsed)
            (user-error "wkview: content-block rules must be a JSON array"))
          (append parsed nil)))))
   (t
    (user-error "wkview: invalid content-block rules entry %S" item))))

(defun wkview--resolve-content-rules (rules)
  "Resolve RULES into a single JSON array string, or nil."
  (cond
   ((null rules) nil)
   ((stringp rules)
    (let ((trimmed (string-trim rules)))
      (cond
       ((or (string-empty-p trimmed)
            (string-match-p "\\`\\[[ \t\r\n]*\\]\\'" trimmed))
        nil)
       ((string-prefix-p "[" trimmed) trimmed)
       (t
        (let ((content (string-trim (wkview--read-file-string trimmed))))
          (unless (or (string-empty-p content)
                      (string-match-p "\\`\\[[ \t\r\n]*\\]\\'" content))
            content))))))
   ((vectorp rules)
    (when (> (length rules) 0)
      (json-serialize rules :null-object :null :false-object :false)))
   ((listp rules)
    (let ((merged (cl-mapcan #'wkview--parse-rule-array rules)))
      (when merged
        (json-serialize (vconcat merged)
                        :null-object :null
                        :false-object :false))))
   (t
    (user-error "wkview: invalid `wkview-content-block-rules' value %S" rules))))

(defun wkview--apply-content-config ()
  "Push user scripts, stylesheets, and content rules to the native module."
  (let ((scripts (wkview--resolve-user-scripts wkview-user-scripts))
        (styles (wkview--resolve-user-stylesheets wkview-user-stylesheets))
        (rules (wkview--resolve-content-rules wkview-content-block-rules)))
    (wkview--set-user-scripts scripts)
    (wkview--set-user-stylesheets styles)
    (wkview--set-content-rules rules)
    (setq wkview--content-config-applied t)
    (list (length scripts) (length styles) (and rules t))))

;;;###autoload
(defun wkview-reload-content-config ()
  "Reload user scripts, custom stylesheets, and content blocking rules."
  (interactive)
  (let ((wkview--content-config-applied t))
    (wkview--ensure-module))
  (pcase-let ((`(,nscripts ,nstyles ,has-rules) (wkview--apply-content-config)))
    (when (called-interactively-p 'interactive)
      (message "wkview: reloaded content config (%d script(s), %d stylesheet(s), rules %s)"
               nscripts nstyles (if has-rules "compiling..." "cleared")))))

(defun wkview--ensure-module ()
  "Load `wkview-module.dylib' and initialize event notifications."
  (unless (featurep 'wkview-module)
    (unless (and (eq system-type 'darwin) (featurep 'ns))
      (user-error "wkview requires graphical macOS NS Emacs"))
    (unless (functionp 'module-load)
      (user-error "Emacs was not built with dynamic module support"))
    (let ((dylib (expand-file-name "wkview-module.dylib" wkview--module-dir))
          (src (expand-file-name "wkview-module.m" wkview--module-dir)))
      (when (and wkview-auto-compile
                 (or (not (file-exists-p dylib))
                     (and (file-exists-p src)
                          (file-newer-than-file-p src dylib))))
        (wkview-compile-module))
      (unless (file-exists-p dylib)
        (user-error "Missing %s; run `M-x wkview-compile-module' or `make' in %s"
                    dylib wkview--module-dir))
      (module-load dylib)))
  (wkview--ensure-event-pipe)
  (wkview--install-hooks)
  (wkview--sync-download-dir)
  (when (and (not wkview--content-config-applied)
             (or wkview-user-scripts
                 wkview-user-stylesheets
                 wkview-content-block-rules))
    (wkview--apply-content-config)))

(defun wkview--ensure-event-pipe ()
  "Ensure the pipe process for native WebKit -> Emacs notifications is live."
  (unless (process-live-p wkview--event-proc)
    (setq wkview--event-pending ""
          wkview--event-proc
          (make-pipe-process
           :name "wkview-events"
           :noquery t
           :coding 'utf-8-unix
           :filter #'wkview--event-filter))
    (wkview--set-notify-process wkview--event-proc)))

(defun wkview--install-hooks ()
  "Install global layout hooks once."
  (unless wkview--hooks-installed
    (add-hook 'window-configuration-change-hook #'wkview--sync-all)
    (add-hook 'window-size-change-functions #'wkview--on-size-change)
    (add-hook 'window-state-change-functions #'wkview--on-size-change)
    (add-hook 'window-selection-change-functions #'wkview--on-selection-change)
    (add-hook 'delete-frame-functions #'wkview--on-delete-frame)
    (setq wkview--hooks-installed t)))

(defun wkview--frame-window-number (frame)
  "Return macOS windowNumber for graphical NS FRAME, caching per frame."
  (when (and (frame-live-p frame)
             (eq (framep frame) 'ns)
             (not (frame-parent frame)))
    (or (gethash frame wkview--frame-ids)
        (let ((orig-title (frame-parameter frame 'title))
              (token (format "__wkview_bind_%d__" (cl-incf wkview--bind-counter))))
          (unwind-protect
              (progn
                (set-frame-parameter frame 'title token)
                (when-let ((win-num (wkview--bind-frame token)))
                  (puthash frame win-num wkview--frame-ids)
                  win-num))
            (when (frame-live-p frame)
              (set-frame-parameter frame 'title orig-title)))))))

(defun wkview--buffer-window (buffer)
  "Pick the single best visible NS window displaying BUFFER, or nil.
Keeps the view in its current window while that window still displays
BUFFER, avoiding flicker on splits."
  (let* ((cur (buffer-local-value 'wkview--window buffer))
         (sel (selected-window))
         (ns-win-p (lambda (w)
                     (and (window-live-p w)
                          (eq (window-buffer w) buffer)
                          (let ((f (window-frame w)))
                            (and (eq (framep f) 'ns)
                                 (not (frame-parent f))
                                 (frame-visible-p f)))))))
    (cond
     ((funcall ns-win-p cur) cur)
     ((funcall ns-win-p sel) sel)
     (t (cl-find-if ns-win-p (get-buffer-window-list buffer 'no-minibuf 'visible))))))

(defun wkview--sync-all (&rest _args)
  "Synchronize all live WebKit views with their current Emacs window geometry."
  (when (and (featurep 'wkview-module)
             (not wkview--syncing)
             (> (hash-table-count wkview--sessions) 0))
    (let ((wkview--syncing t)
          (sel-buf (and (window-live-p (selected-window))
                        (window-buffer (selected-window))))
          stale)
      (maphash
       (lambda (sid buf)
         (if (not (buffer-live-p buf))
             (push sid stale)
           (let ((win (wkview--buffer-window buf)))
             (with-current-buffer buf
               (setq wkview--window win))
             (if win
                 (pcase-let* ((`(,left ,top ,right ,bottom) (window-inside-pixel-edges win))
                              (w (- right left))
                              (h (- bottom top))
                              (win-num (wkview--frame-window-number (window-frame win))))
                   (if (and win-num (> w 0) (> h 0))
                       (wkview--place sid win-num left top w h)
                     (wkview--hide sid)))
               (wkview--hide sid)))
           ;; If Emacs selected another buffer, release WebKit keyboard focus.
           (when (and (not (eq buf sel-buf))
                      (wkview--focused-p sid))
             (wkview--blur sid)
             (with-current-buffer buf
               (setq wkview--focused nil)))))
       wkview--sessions)
      (dolist (sid stale)
        (remhash sid wkview--sessions)
        (wkview--destroy sid)))))

(defun wkview--on-size-change (_frame)
  (wkview--sync-all))

(defun wkview--on-selection-change (_frame)
  (wkview--sync-all))

(defun wkview--on-delete-frame (frame)
  (remhash frame wkview--frame-ids)
  (wkview--sync-all))

(defun wkview--update-buffer-state (buf sid)
  "Refresh URL, title, loading state, and buffer name for BUF/SID."
  (when (buffer-live-p buf)
    (pcase-let ((`(,url ,title ,loading ,zoom) (wkview--info sid)))
      (with-current-buffer buf
        (setq wkview--url (or url "")
              wkview--title (or title "")
              wkview--loading loading
              wkview--zoom (or zoom 1.0))
        (let* ((label (if (string-empty-p wkview--title)
                          (if (string-empty-p wkview--url) "blank" wkview--url)
                        wkview--title))
               (short (truncate-string-to-width label 50 nil nil "…"))
               (target (format "*wkview: %s*" short)))
          (unless (equal (buffer-name buf) target)
            (rename-buffer target t)))
        (force-mode-line-update)))))

(defun wkview--handle-queued-event (event)
  "Dispatch one structured EVENT returned by `wkview--drain-events'."
  (pcase event
    (`(find ,_sid ,found ,query)
     (unless found
       (message "wkview: no match for %S" query)))
    (`(download ,_sid ,state ,path ,err)
     (let ((name (if (and (stringp path) (not (string-empty-p path)))
                     (file-name-nondirectory path)
                   "download")))
       (pcase state
         ('started
          (message "wkview: downloading %s..." name))
         ('finished
          (message "wkview: downloaded %s" (or path name)))
         ('failed
          (message "wkview: download failed (%s): %s"
                   name (or err "unknown error"))))))
    (`(rules ,ok ,err)
     (if ok
         (message "wkview: content rules active")
       (message "wkview: content rules error: %s" (or err "unknown error"))))))

(defun wkview--drain-pending-events ()
  "Drain and dispatch all queued native events."
  (when (fboundp 'wkview--drain-events)
    (dolist (event (wkview--drain-events))
      (wkview--handle-queued-event event))))

(defun wkview--handle-event-line (line)
  "Handle one event LINE from the native WebKit pipe."
  (when (string-match "\\`\\([a-z]+\\) \\([0-9]+\\)\\'" line)
    (let* ((kind (match-string 1 line))
           (sid (string-to-number (match-string 2 line)))
           (buf (gethash sid wkview--sessions)))
      (if (member kind '("find" "download" "rules"))
          (if wkview--defer-event-drain
              (setq wkview--event-drain-needed t)
            (wkview--drain-pending-events))
        (when (buffer-live-p buf)
          (pcase kind
            ("update"
             (wkview--update-buffer-state buf sid))
            ("select"
             (when-let ((win (and (not (minibuffer-window-active-p (selected-window)))
                                  (wkview--buffer-window buf))))
               (unless (eq win (selected-window))
                 (select-window win)))
             (with-current-buffer buf
               (setq wkview--focused t)
               (force-mode-line-update)))
            ("blur"
             (with-current-buffer buf
               (setq wkview--focused nil)
               (force-mode-line-update)))))))))

(defun wkview--event-filter (_proc chunk)
  "Accumulate lines from the native notification pipe and dispatch them."
  (setq wkview--event-pending (concat wkview--event-pending chunk))
  (let* ((lines (split-string wkview--event-pending "\n"))
         (complete (butlast lines))
         (wkview--defer-event-drain t)
         (wkview--event-drain-needed nil))
    (setq wkview--event-pending (car (last lines)))
    (dolist (line complete)
      (unless (string-empty-p line)
        (wkview--handle-event-line line)))
    (when (and (or wkview--event-drain-needed
                   (and complete (featurep 'wkview-module)))
               (fboundp 'wkview--drain-events))
      (wkview--drain-pending-events))))

(defun wkview--on-kill-buffer ()
  "Destroy the native WKWebView session when its Emacs buffer is killed."
  (when-let ((sid wkview--session-id))
    (setq wkview--session-id nil)
    (remhash sid wkview--sessions)
    (when (featurep 'wkview-module)
      (wkview--destroy sid))))

(defun wkview--mode-line ()
  "Compact mode-line status string."
  (concat "WKView"
          (cond
           ((eq wkview--profile 'ephemeral) "[INC]")
           ((and (stringp wkview--profile)
                 (not (string-empty-p wkview--profile)))
            (format "[%s]" wkview--profile))
           (t ""))
          (if wkview--focused "[WEB]" "")
          (if wkview--loading "..." "")))

(defun wkview--require-session ()
  "Return the current buffer's live session ID or signal `user-error'."
  (or wkview--session-id
      (user-error "Not in a live wkview buffer")))

(defun wkview--normalize-url (url)
  "Ensure URL has a scheme; prepend https:// for bare hosts."
  (let ((trimmed (string-trim url)))
    (if (string-match-p "\\`[A-Za-z][A-Za-z0-9+.-]*:" trimmed)
        trimmed
      (concat "https://" trimmed))))

;; --- Interactive commands ---------------------------------------------------

(defun wkview-focus ()
  "Focus the WebKit view so keyboard input goes to the page.
Press ESC, C-g, or C-` to return keyboard focus to Emacs."
  (interactive)
  (let ((sid (wkview--require-session)))
    (when (eq (window-buffer (selected-window)) (current-buffer))
      (setq wkview--window (selected-window)))
    (wkview--sync-all)
    (when (wkview--focus sid)
      (setq wkview--focused t)
      (force-mode-line-update))))

(defun wkview-blur ()
  "Return keyboard focus from WebKit back to Emacs."
  (interactive)
  (when-let ((sid wkview--session-id))
    (wkview--blur sid)
    (setq wkview--focused nil)
    (force-mode-line-update)))

(defun wkview-reload ()
  "Reload the current WebKit page."
  (interactive)
  (wkview--reload (wkview--require-session)))

(defun wkview-back ()
  "Navigate back in WebKit history."
  (interactive)
  (wkview--back (wkview--require-session)))

(defun wkview-forward ()
  "Navigate forward in WebKit history."
  (interactive)
  (wkview--forward (wkview--require-session)))

(defun wkview-scroll-down (&optional pixels)
  "Scroll WebKit page down by PIXELS (default `wkview-scroll-step')."
  (interactive)
  (wkview--eval-js (wkview--require-session)
                   (format "window.scrollBy(0, %d);" (or pixels wkview-scroll-step))))

(defun wkview-scroll-up (&optional pixels)
  "Scroll WebKit page up by PIXELS (default `wkview-scroll-step')."
  (interactive)
  (wkview--eval-js (wkview--require-session)
                   (format "window.scrollBy(0, %d);" (- (or pixels wkview-scroll-step)))))

(defun wkview-scroll-half-down ()
  "Scroll WebKit page down by half a viewport."
  (interactive)
  (wkview--eval-js (wkview--require-session)
                   "window.scrollBy(0, Math.round(window.innerHeight * 0.5));"))

(defun wkview-scroll-half-up ()
  "Scroll WebKit page up by half a viewport."
  (interactive)
  (wkview--eval-js (wkview--require-session)
                   "window.scrollBy(0, -Math.round(window.innerHeight * 0.5));"))

(defun wkview-scroll-top ()
  "Scroll WebKit page to the top."
  (interactive)
  (wkview--eval-js (wkview--require-session) "window.scrollTo(0, 0);"))

(defun wkview-scroll-bottom ()
  "Scroll WebKit page to the bottom."
  (interactive)
  (wkview--eval-js (wkview--require-session)
                   "window.scrollTo(0, document.documentElement.scrollHeight);"))

(defun wkview-zoom-in ()
  "Increase page zoom by 10%."
  (interactive)
  (let* ((sid (wkview--require-session))
         (z (wkview--set-zoom sid (+ (or wkview--zoom 1.0) 0.1))))
    (setq wkview--zoom z)
    (message "Zoom: %d%%" (round (* 100 z)))))

(defun wkview-zoom-out ()
  "Decrease page zoom by 10%."
  (interactive)
  (let* ((sid (wkview--require-session))
         (z (wkview--set-zoom sid (- (or wkview--zoom 1.0) 0.1))))
    (setq wkview--zoom z)
    (message "Zoom: %d%%" (round (* 100 z)))))

(defun wkview-zoom-reset ()
  "Reset page zoom to 100%."
  (interactive)
  (let* ((sid (wkview--require-session))
         (z (wkview--set-zoom sid 1.0)))
    (setq wkview--zoom z)
    (message "Zoom: 100%%")))

(defun wkview-toggle-inspectable ()
  "Toggle Safari Web Inspector support for the current WebKit buffer."
  (interactive)
  (let* ((sid (wkview--require-session))
         (next (not wkview--inspectable)))
    (if (wkview--set-inspectable sid next)
        (progn
          (setq wkview--inspectable next)
          (message "wkview: Web Inspector %s" (if next "enabled" "disabled")))
      (user-error "wkview: Web Inspector requires macOS 13.3+"))))

(defun wkview-find (query)
  "Search for QUERY in the current WebKit page.
Empty input clears the active search highlight."
  (interactive
   (list (read-string "Find in page: " wkview--last-search)))
  (let ((sid (wkview--require-session)))
    (if (string-empty-p query)
        (wkview-find-clear)
      (setq wkview--last-search query)
      (wkview--find sid query nil nil t))))

(defun wkview-find-next ()
  "Jump to the next match for `wkview--last-search'."
  (interactive)
  (let ((sid (wkview--require-session)))
    (if (and wkview--last-search (not (string-empty-p wkview--last-search)))
        (wkview--find sid wkview--last-search nil nil t)
      (call-interactively #'wkview-find))))

(defun wkview-find-previous ()
  "Jump to the previous match for `wkview--last-search'."
  (interactive)
  (let ((sid (wkview--require-session)))
    (if (and wkview--last-search (not (string-empty-p wkview--last-search)))
        (wkview--find sid wkview--last-search t nil t)
      (call-interactively #'wkview-find))))

(defun wkview-find-clear ()
  "Clear the current find-in-page highlight and search state."
  (interactive)
  (let ((sid (wkview--require-session)))
    (setq wkview--last-search nil)
    (wkview--find-clear sid)))

(defun wkview-copy-url ()
  "Copy current WebKit URL to the kill ring."
  (interactive)
  (let* ((sid (wkview--require-session))
         (url (car (wkview--info sid))))
    (if (and url (not (string-empty-p url)))
        (progn
          (kill-new url)
          (message "Copied: %s" url))
      (user-error "No URL loaded"))))

;;;###autoload
(defun wkview-browse-url-external (url &optional _new-window)
  "Open URL in the external macOS browser."
  (interactive
   (progn
     (require 'browse-url)
     (browse-url-interactive-arg "External URL: ")))
  (browse-url-default-macosx-browser url))

(defun wkview-open-external ()
  "Open the current WebKit URL in the external browser."
  (interactive)
  (let* ((sid (wkview--require-session))
         (url (car (wkview--info sid))))
    (if (and url (not (string-empty-p url)))
        (wkview-browse-url-external url)
      (user-error "No URL loaded"))))

(defun wkview-goto-url (url)
  "Navigate the current WebKit buffer to URL."
  (interactive
   (let* ((sid (wkview--require-session))
          (cur (car (wkview--info sid))))
     (list (read-string "URL: " cur))))
  (let ((sid (wkview--require-session))
        (norm (wkview--normalize-url url)))
    (setq wkview--url norm)
    (wkview--load-url sid norm)))

(defvar wkview-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "i") #'wkview-focus)
    (define-key map (kbd "RET") #'wkview-focus)
    (define-key map (kbd "C-`") #'wkview-blur)
    (define-key map (kbd "r") #'wkview-reload)
    (define-key map (kbd "g") #'wkview-goto-url)
    (define-key map (kbd "t") #'wkview-new-session)
    (define-key map (kbd "H") #'wkview-back)
    (define-key map (kbd "L") #'wkview-forward)
    (define-key map (kbd "[") #'wkview-back)
    (define-key map (kbd "]") #'wkview-forward)
    (define-key map (kbd "j") #'wkview-scroll-down)
    (define-key map (kbd "k") #'wkview-scroll-up)
    (define-key map (kbd "n") #'wkview-scroll-down)
    (define-key map (kbd "p") #'wkview-scroll-up)
    (define-key map (kbd "C-d") #'wkview-scroll-half-down)
    (define-key map (kbd "C-u") #'wkview-scroll-half-up)
    (define-key map (kbd "<") #'wkview-scroll-top)
    (define-key map (kbd ">") #'wkview-scroll-bottom)
    (define-key map (kbd "+") #'wkview-zoom-in)
    (define-key map (kbd "=") #'wkview-zoom-in)
    (define-key map (kbd "-") #'wkview-zoom-out)
    (define-key map (kbd "0") #'wkview-zoom-reset)
    (define-key map (kbd "y") #'wkview-copy-url)
    (define-key map (kbd "w") #'wkview-copy-url)
    (define-key map (kbd "o") #'wkview-open-external)
    (define-key map (kbd "/") #'wkview-find)
    (define-key map (kbd "C-s") #'wkview-find-next)
    (define-key map (kbd "C-r") #'wkview-find-previous)
    map)
  "Keymap for `wkview-mode'.")

(define-derived-mode wkview-mode special-mode "WKView"
  "Major mode hosting a native macOS WKWebView."
  (setq-local mode-name '(:eval (wkview--mode-line)))
  (setq-local cursor-type nil)
  (setq-local truncate-lines t)
  (setq-local show-trailing-whitespace nil)
  (when (bound-and-true-p display-line-numbers-mode)
    (display-line-numbers-mode -1))
  (add-hook 'kill-buffer-hook #'wkview--on-kill-buffer nil t)
  (add-hook 'change-major-mode-hook #'wkview--on-kill-buffer nil t))

(with-eval-after-load 'evil
  (evil-set-initial-state 'wkview-mode 'normal)
  (evil-define-key* 'normal wkview-mode-map
    (kbd "i") #'wkview-focus
    (kbd "RET") #'wkview-focus
    (kbd "C-`") #'wkview-blur
    (kbd "r") #'wkview-reload
    (kbd "g r") #'wkview-reload
    (kbd "g o") #'wkview-goto-url
    (kbd "O") #'wkview-goto-url
    (kbd "t") #'wkview-new-session
    (kbd "g g") #'wkview-scroll-top
    (kbd "G") #'wkview-scroll-bottom
    (kbd "j") #'wkview-scroll-down
    (kbd "k") #'wkview-scroll-up
    (kbd "C-d") #'wkview-scroll-half-down
    (kbd "C-u") #'wkview-scroll-half-up
    (kbd "H") #'wkview-back
    (kbd "L") #'wkview-forward
    (kbd "[") #'wkview-back
    (kbd "]") #'wkview-forward
    (kbd "+") #'wkview-zoom-in
    (kbd "=") #'wkview-zoom-in
    (kbd "-") #'wkview-zoom-out
    (kbd "0") #'wkview-zoom-reset
    (kbd "y") #'wkview-copy-url
    (kbd "o") #'wkview-open-external
    (kbd "/") #'wkview-find
    (kbd "n") #'wkview-find-next
    (kbd "N") #'wkview-find-previous
    (kbd "q") #'quit-window))

(defun wkview--live-buffer-p (buf)
  "Return non-nil if BUF is a live `wkview-mode' buffer with a session."
  (and (buffer-live-p buf)
       (with-current-buffer buf
         (and (derived-mode-p 'wkview-mode)
              wkview--session-id))))

(defun wkview--buffer-matches-profile-p (buf profile)
  "Return non-nil if BUF is a live `wkview-mode' buffer using PROFILE."
  (and (wkview--live-buffer-p buf)
       (equal (buffer-local-value 'wkview--profile buf) profile)))

(defun wkview--latest-buffer (&optional profile)
  "Return the latest live `wkview-mode' buffer matching PROFILE, or nil."
  (cl-find-if (lambda (buf)
                (wkview--buffer-matches-profile-p buf profile))
              (buffer-list)))

(defun wkview--open-buffer (url new-session &optional profile)
  "Create or reuse a `wkview-mode' buffer for PROFILE and start loading URL.
When NEW-SESSION is nil, reuse the most recent live `wkview-mode' buffer
whose `wkview--profile' equals PROFILE.
When NEW-SESSION is a buffer, reuse it if live and its `wkview--profile'
equals PROFILE, otherwise create a new buffer.
Any other non-nil value creates a new buffer."
  (wkview--ensure-module)
  (let* ((norm (wkview--normalize-url url))
         (reuse (cond
                 ((bufferp new-session)
                  (and (wkview--buffer-matches-profile-p new-session profile)
                       new-session))
                 ((not new-session)
                  (wkview--latest-buffer profile))))
         (buf (or reuse (generate-new-buffer (format "*wkview: %s*" norm)))))
    (unwind-protect
        (with-current-buffer buf
          (unless (derived-mode-p 'wkview-mode)
            (wkview-mode))
          (unless wkview--session-id
            (let ((sid (wkview--create profile)))
              (setq wkview--session-id sid
                    wkview--profile (if (stringp profile)
                                        (copy-sequence profile)
                                      profile)
                    wkview--inspectable (and wkview-inspectable
                                             (wkview--set-inspectable sid t)
                                             t))
              (puthash sid buf wkview--sessions)))
          (setq wkview--url norm)
          (wkview--load-url wkview--session-id norm))
      (when (and (not reuse)
                 (buffer-live-p buf)
                 (not (buffer-local-value 'wkview--session-id buf)))
        (kill-buffer buf)))
    buf))

;;;###autoload
(defun wkview-new-session (url)
  "Open URL in a brand-new `wkview-mode' buffer in the current window.
When called from a `wkview-mode' buffer, inherit its cookie profile;
otherwise use `wkview-default-profile'."
  (interactive
   (progn
     (require 'browse-url)
     (list (car (browse-url-interactive-arg "wkview new URL: ")))))
  (let* ((profile (if (derived-mode-p 'wkview-mode)
                      wkview--profile
                    wkview-default-profile))
         (buf (wkview--open-buffer url t profile)))
    (switch-to-buffer buf)
    (wkview--sync-all)
    buf))

;;;###autoload
(defun wkview-browse-url (url &optional new-session)
  "Open URL in a native macOS WKWebView buffer in the current window.
When NEW-SESSION is nil, reuse the most recent `wkview-mode' buffer
matching `wkview-default-profile'.
When NEW-SESSION is a buffer, reuse that buffer if live and matching
`wkview-default-profile' (or create a new one).  Any other non-nil value
\(controlled interactively by `browse-url-new-window-flag' and prefix arg)
creates a new buffer."
  (interactive
   (progn
     (require 'browse-url)
     (browse-url-interactive-arg "wkview URL: ")))
  (let ((buf (wkview--open-buffer url new-session wkview-default-profile)))
    (switch-to-buffer buf)
    (wkview--sync-all)
    buf))

;;;###autoload
(defun wkview-browse-url-other-window (url &optional new-session)
  "Open URL in a native macOS WKWebView buffer in another window.
NEW-SESSION has the same meaning as in `wkview-browse-url'."
  (interactive
   (progn
     (require 'browse-url)
     (browse-url-interactive-arg "wkview URL (other window): ")))
  (let ((buf (wkview--open-buffer url new-session wkview-default-profile)))
    (pop-to-buffer buf)
    (wkview--sync-all)
    buf))

;;;###autoload
(defun wkview-browse-url-ephemeral (url &optional new-session)
  "Open URL in an ephemeral (incognito) WKWebView buffer.
NEW-SESSION has the same meaning as in `wkview-browse-url'."
  (interactive
   (progn
     (require 'browse-url)
     (browse-url-interactive-arg "wkview ephemeral URL: ")))
  (let ((buf (wkview--open-buffer url new-session 'ephemeral)))
    (switch-to-buffer buf)
    (wkview--sync-all)
    buf))

;;;###autoload
(defun wkview-browse-url-profile (url profile &optional new-session)
  "Open URL in a WKWebView buffer using cookie PROFILE.
PROFILE may be a non-empty string (requires macOS 14.0+), the symbol
`ephemeral', or nil for the default profile.
NEW-SESSION has the same meaning as in `wkview-browse-url'."
  (interactive
   (progn
     (require 'browse-url)
     (let* ((args (browse-url-interactive-arg "wkview URL: "))
            (prof (string-trim (read-string "Profile (blank for default): "))))
       (list (car args)
             (unless (string-empty-p prof) prof)
             (cadr args)))))
  (let* ((norm-prof (cond
                     ((null profile) nil)
                     ((eq profile 'ephemeral) 'ephemeral)
                     ((and (stringp profile) (not (string-empty-p profile))) profile)
                     (t (user-error "Invalid wkview profile: %S" profile))))
         (buf (wkview--open-buffer url new-session norm-prof)))
    (switch-to-buffer buf)
    (wkview--sync-all)
    buf))

(put 'wkview-browse-url 'browse-url-browser-kind 'internal)
(put 'wkview-browse-url-other-window 'browse-url-browser-kind 'internal)
(put 'wkview-browse-url-ephemeral 'browse-url-browser-kind 'internal)
(put 'wkview-browse-url-external 'browse-url-browser-kind 'external)

(provide 'wkview)
;;; wkview.el ends here
