;;; test-magit-claude.el --- tests of the magit to Claude bridge -*- lexical-binding: t -*-

;;; Commentary:

;; Run from the root of the repository:
;;
;;   emacs -Q --batch -l ert -l tests/test-magit-claude.el \
;;         -f ert-run-tests-batch-and-exit
;;
;; Every test builds a throw-away git repository and reads real magit
;; buffers.  `package-initialize' makes the packages of elpa/ loadable under
;; `emacs -Q'; it reads local files only.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'package)

(package-initialize)

(require 'magit)

(defconst magit-claude-test-root
  (expand-file-name ".." (file-name-directory (or load-file-name buffer-file-name)))
  "Root of the configuration repository.")

(load (expand-file-name "conf-magit-claude.el" magit-claude-test-root) nil t)

;;; Fixture

(defconst magit-claude-test--line-count 30
  "Number of lines of the committed src/app.py.")

(defun magit-claude-test--git (&rest arguments)
  "Run git with ARGUMENTS in `default-directory', failing the test on error.

:param arguments: the git arguments
:return string: the standard output"
  (with-temp-buffer
    (let ((status (apply #'call-process "git" nil t nil
                         "-c" "user.name=test" "-c" "user.email=test@example.com"
                         arguments)))
      (unless (zerop status)
        (error "git %s failed: %s" (string-join arguments " ") (buffer-string)))
      (buffer-string))))

(defun magit-claude-test--write (file content)
  "Write CONTENT to FILE, relative to `default-directory', creating its directory.

:param file: the relative file name
:param content: the text to write"
  (make-directory (file-name-directory (expand-file-name file)) t)
  (with-temp-file file (insert content)))

(defun magit-claude-test--numbered-lines (count &optional replacements)
  "Return COUNT lines \"line N\", some replaced according to REPLACEMENTS.

:param count: the number of lines
:param replacements: an alist (LINE-NUMBER . TEXT)
:return string: the lines, each ended by a newline"
  (mapconcat (lambda (number)
               (concat (or (alist-get number replacements) (format "line %d" number)) "\n"))
             (number-sequence 1 count)
             ""))

(defmacro magit-claude-test--with-repository (&rest body)
  "Run BODY in a fresh repository where src/app.py has two unstaged hunks.

The hunks change lines 3 and 25.  `default-directory' is the root of the
repository during BODY."
  (declare (indent 0))
  `(let* ((repository (file-name-as-directory (make-temp-file "magit-claude-" t)))
          (default-directory repository))
     (unwind-protect
         (progn
           (magit-claude-test--git "init" "-q" "-b" "main")
           (magit-claude-test--write "src/app.py"
                                     (magit-claude-test--numbered-lines magit-claude-test--line-count))
           (magit-claude-test--write "src/util.py" (magit-claude-test--numbered-lines 5))
           (magit-claude-test--git "add" ".")
           (magit-claude-test--git "commit" "-q" "-m" "initial")
           (magit-claude-test--write "src/app.py"
                                     (magit-claude-test--numbered-lines
                                      magit-claude-test--line-count
                                      '((3 . "changed 3") (25 . "changed 25"))))
           ,@body)
       (dolist (buffer (buffer-list))
         (when (with-current-buffer buffer
                 (and (derived-mode-p 'magit-mode)
                      (string-prefix-p repository (expand-file-name default-directory))))
           (kill-buffer buffer)))
       (delete-directory repository t))))

(defun magit-claude-test--status-buffer ()
  "Return a fresh magit status buffer of `default-directory'.

:return buffer: the status buffer"
  (magit-status-setup-buffer default-directory))

(defun magit-claude-test--goto (regexp)
  "Move point to the beginning of the first line matching REGEXP.

:param regexp: the regexp searched from the start of the buffer"
  (goto-char (point-min))
  (re-search-forward regexp)
  (goto-char (line-beginning-position)))

(defun magit-claude-test--select-lines (first-regexp last-regexp)
  "Activate a region from the line matching FIRST-REGEXP to the end of LAST-REGEXP's.

:param first-regexp: regexp of the first selected line
:param last-regexp: regexp of the last selected line"
  (transient-mark-mode 1)
  (magit-claude-test--goto first-regexp)
  (push-mark (point) t t)
  (magit-claude-test--goto last-regexp)
  (goto-char (line-end-position)))

(defun magit-claude-test--select-headings (first-regexp last-regexp)
  "Activate a region from the heading matching FIRST-REGEXP to LAST-REGEXP's.

:param first-regexp: regexp of the first heading
:param last-regexp: regexp of the last heading"
  (transient-mark-mode 1)
  (magit-claude-test--goto first-regexp)
  (push-mark (point) t t)
  (magit-claude-test--goto last-regexp))

(defun magit-claude-test--only-selection ()
  "Return the single selection at point, failing when there are several.

:return magit-claude-selection: the selection"
  (let ((selections (magit-claude-selections-at-point)))
    (should (= (length selections) 1))
    (car selections)))

;;; Guard

(ert-deftest magit-claude-test-dependencies-are-loaded ()
  "Magit and transient load under emacs -Q: no test may skip for want of them."
  (should (featurep 'magit))
  (should (featurep 'transient)))

;;; Slice 1: selection

(ert-deftest magit-claude-test-hunk-at-point ()
  "Hunk at point, no region: the whole hunk, its new-side range, unstaged."
  (magit-claude-test--with-repository
    (with-current-buffer (magit-claude-test--status-buffer)
      (magit-claude-test--goto "^\\+changed 25")
      (let ((selection (magit-claude-test--only-selection)))
        (should (equal (magit-claude-selection-file selection) "src/app.py"))
        (should (equal (magit-claude-selection-start-line selection) 22))
        (should (equal (magit-claude-selection-end-line selection) 28))
        (should (string-prefix-p "@@ -22,7 +22,7 @@" (magit-claude-selection-diff-text selection)))
        (should (string-match-p "^\\+changed 25$" (magit-claude-selection-diff-text selection)))
        (should-not (string-match-p "changed 3" (magit-claude-selection-diff-text selection)))
        (should (eq (magit-claude-selection-stage-state selection) 'unstaged))
        (should (eq (magit-claude-selection-kind selection) 'modified))))))

(ert-deftest magit-claude-test-from-subdirectory ()
  "A status opened from src/ still references the file from the root."
  (magit-claude-test--with-repository
    (let ((default-directory (expand-file-name "src/")))
      (with-current-buffer (magit-claude-test--status-buffer)
        (magit-claude-test--goto "^\\+changed 3")
        (should (equal (magit-claude-selection-file (magit-claude-test--only-selection))
                       "src/app.py"))))))

(ert-deftest magit-claude-test-region-inside-hunk ()
  "A region of three lines selects exactly those lines and their range."
  (magit-claude-test--with-repository
    (with-current-buffer (magit-claude-test--status-buffer)
      (magit-claude-test--select-lines "^-line 3$" "^ line 4$")
      (let ((selection (magit-claude-test--only-selection)))
        (should (equal (magit-claude-selection-diff-text selection)
                       "-line 3\n+changed 3\n line 4\n"))
        (should (equal (magit-claude-selection-start-line selection) 3))
        (should (equal (magit-claude-selection-end-line selection) 4))))))

(ert-deftest magit-claude-test-region-of-removed-lines ()
  "Removed lines are anchored on the current line where they used to be."
  (magit-claude-test--with-repository
    (with-current-buffer (magit-claude-test--status-buffer)
      (magit-claude-test--select-lines "^-line 3$" "^-line 3$")
      (let ((selection (magit-claude-test--only-selection)))
        (should (equal (magit-claude-selection-diff-text selection) "-line 3\n"))
        (should (equal (magit-claude-selection-start-line selection) 3))
        (should (equal (magit-claude-selection-end-line selection) 3))))))

(ert-deftest magit-claude-test-region-of-removed-and-added-lines ()
  "A removed then added line covers the added line and the anchor only."
  (magit-claude-test--with-repository
    (with-current-buffer (magit-claude-test--status-buffer)
      (magit-claude-test--select-lines "^-line 3$" "^\\+changed 3$")
      (let ((selection (magit-claude-test--only-selection)))
        (should (equal (magit-claude-selection-start-line selection) 3))
        (should (equal (magit-claude-selection-end-line selection) 3))))))

(ert-deftest magit-claude-test-line-range-ignores-no-newline-marker ()
  "The \\ No newline marker neither counts nor anchors."
  (should (equal (magit-claude--line-range
                  10 '(" a" "-b" "+c" "\\ No newline at end of file") 0 3)
                 '(10 . 11))))

(ert-deftest magit-claude-test-file-heading ()
  "On a file heading, both hunks of the file are selected."
  (magit-claude-test--with-repository
    (with-current-buffer (magit-claude-test--status-buffer)
      (magit-claude-test--goto "^modified +src/app.py")
      (let ((selection (magit-claude-test--only-selection)))
        (should (string-match-p "changed 3" (magit-claude-selection-diff-text selection)))
        (should (string-match-p "changed 25" (magit-claude-selection-diff-text selection)))
        (should (equal (magit-claude-selection-start-line selection) 1))
        (should (equal (magit-claude-selection-end-line selection) 28))))))

(ert-deftest magit-claude-test-region-over-two-hunks ()
  "A region from a hunk heading to the next one selects both hunks."
  (magit-claude-test--with-repository
    (with-current-buffer (magit-claude-test--status-buffer)
      (magit-claude-test--select-headings "^@@ -1," "^@@ -22,")
      (let ((selections (magit-claude-selections-at-point)))
        (should (equal (mapcar #'magit-claude-selection-start-line selections) '(1 22)))
        (should (equal (mapcar #'magit-claude-selection-end-line selections) '(6 28)))))))

(ert-deftest magit-claude-test-region-over-two-files ()
  "A region over two file headings selects one diff per file."
  (magit-claude-test--with-repository
    (magit-claude-test--write "src/util.py"
                              (magit-claude-test--numbered-lines 5 '((2 . "changed 2"))))
    (with-current-buffer (magit-claude-test--status-buffer)
      (magit-claude-test--select-headings "^modified +src/app.py" "^modified +src/util.py")
      (let ((selections (magit-claude-selections-at-point)))
        (should (equal (mapcar #'magit-claude-selection-file selections)
                       '("src/app.py" "src/util.py")))
        (should (string-match-p "changed 2" (magit-claude-selection-diff-text (cadr selections))))))))

(ert-deftest magit-claude-test-staged-hunk ()
  "A hunk of the staged section is marked staged."
  (magit-claude-test--with-repository
    (magit-claude-test--write "src/util.py"
                              (magit-claude-test--numbered-lines 5 '((2 . "changed 2"))))
    (magit-claude-test--git "add" "src/util.py")
    (with-current-buffer (magit-claude-test--status-buffer)
      (magit-claude-test--goto "^\\+changed 2$")
      (should (eq (magit-claude-selection-stage-state (magit-claude-test--only-selection))
                  'staged)))))

(ert-deftest magit-claude-test-commit-diff ()
  "A hunk of a revision buffer carries the abbreviated commit."
  (magit-claude-test--with-repository
    (magit-claude-test--git "commit" "-q" "-a" "-m" "change")
    (let ((revision (magit-rev-parse "HEAD")))
      (with-current-buffer (magit-revision-setup-buffer revision nil nil)
        (magit-claude-test--goto "^\\+changed 3")
        (let ((selection (magit-claude-test--only-selection)))
          (should (equal (magit-claude-selection-revision selection)
                         (magit-rev-abbrev revision)))
          (should-not (magit-claude-selection-stage-state selection)))))))

(ert-deftest magit-claude-test-special-files ()
  "Added, deleted, renamed and binary files get a kind and a fitting range."
  (magit-claude-test--with-repository
    (magit-claude-test--write "src/orig.py" "original\n")
    (magit-claude-test--write "src/old.py" "old\n")
    (magit-claude-test--write "img.png" (string 0 1 2 3))
    (magit-claude-test--git "add" ".")
    (magit-claude-test--git "commit" "-q" "-m" "more files")
    (magit-claude-test--write "src/new.py" "a\nb\nc\n")
    (magit-claude-test--git "mv" "src/orig.py" "src/moved.py")
    (magit-claude-test--git "rm" "-q" "src/old.py")
    (magit-claude-test--write "img.png" (string 0 4 5 6))
    (magit-claude-test--git "add" ".")
    (with-current-buffer (magit-claude-test--status-buffer)
      (cl-flet ((selection-on (regexp)
                  (magit-claude-test--goto regexp)
                  (magit-claude-test--only-selection)))
        (let ((added (selection-on "^new file +src/new.py"))
              (deleted (selection-on "^deleted +src/old.py"))
              (renamed (selection-on "^renamed +src/orig.py"))
              (binary (selection-on "^modified +img.png")))
          (should (equal (list (magit-claude-selection-kind added)
                               (magit-claude-selection-start-line added)
                               (magit-claude-selection-end-line added))
                         '(added 1 3)))
          (should (equal (list (magit-claude-selection-kind deleted)
                               (magit-claude-selection-start-line deleted))
                         '(deleted nil)))
          (should (equal (list (magit-claude-selection-kind renamed)
                               (magit-claude-selection-file renamed)
                               (magit-claude-selection-old-file renamed)
                               (magit-claude-selection-start-line renamed))
                         '(renamed "src/moved.py" "src/orig.py" nil)))
          (should (equal (list (magit-claude-selection-kind binary)
                               (magit-claude-selection-start-line binary))
                         '(binary nil))))))))

(ert-deftest magit-claude-test-position-without-code ()
  "A commit line of a log designates no code."
  (magit-claude-test--with-repository
    (with-current-buffer (magit-log-setup-buffer '("HEAD") nil nil)
      (magit-claude-test--goto "initial")
      (should (equal (cadr (should-error (magit-claude-selections-at-point)
                                         :type 'user-error))
                     magit-claude-no-code-message)))))

(ert-deftest magit-claude-test-outside-repository ()
  "A buffer outside any repository is refused."
  (let ((default-directory (file-name-as-directory (make-temp-file "magit-claude-norepo-" t))))
    (unwind-protect
        (with-temp-buffer
          (should (equal (cadr (should-error (magit-claude-selections-at-point)
                                             :type 'user-error))
                         magit-claude-no-repository-message)))
      (delete-directory default-directory t))))

(ert-deftest magit-claude-test-display-properties-ignored ()
  "Display properties and overlays, as magit-delta sets them, are not read."
  (magit-claude-test--with-repository
    (with-current-buffer (magit-claude-test--status-buffer)
      (magit-claude-test--goto "^\\+changed 25")
      (let ((raw-text (magit-claude-selection-diff-text (magit-claude-test--only-selection)))
            (inhibit-read-only t))
        (put-text-property (point) (1+ (point)) 'display "")
        (overlay-put (make-overlay (point) (line-end-position)) 'display "rendered")
        (should (equal (magit-claude-selection-diff-text (magit-claude-test--only-selection))
                       raw-text))))))

(ert-deftest magit-claude-test-real-magit-delta ()
  "With magit-delta-mode on, the extracted text is still the raw git diff."
  (skip-unless (executable-find "delta"))
  (skip-unless (require 'magit-delta nil t))
  (magit-claude-test--with-repository
    (with-current-buffer (magit-claude-test--status-buffer)
      (magit-delta-mode 1)
      (unwind-protect
          (progn
            (magit-refresh)
            (magit-claude-test--goto "changed 25")
            (let ((text (magit-claude-selection-diff-text (magit-claude-test--only-selection))))
              (should (string-match-p "^\\+changed 25$" text))
              (should (string-match-p "^-line 25$" text))
              (should-not (string-match-p "\e" text))))
        (magit-delta-mode -1)))))

;;; Slice 2: prompt

(defun magit-claude-test--app-selection (&rest slots)
  "Return a selection of src/app.py lines 10 to 14, with SLOTS overriding.

:param slots: keyword arguments of `magit-claude-selection-create'
:return magit-claude-selection: the selection"
  (apply #'magit-claude-selection-create
         (append slots
                 (list :file "src/app.py" :start-line 10 :end-line 14
                       :diff-text "@@ -10,5 +10,5 @@\n-old\n+new\n"
                       :stage-state 'unstaged :kind 'modified))))

(ert-deftest magit-claude-test-prompt-of-each-action ()
  "Each action references the code, carries the diff and its canonical sentence."
  (dolist (case `((ask "pourquoi ce test ?" ,magit-claude-read-only-sentence ,magit-claude-edit-sentence)
                  (edit "renomme cette variable" ,magit-claude-edit-sentence ,magit-claude-read-only-sentence)
                  (explain nil ,magit-claude-read-only-sentence ,magit-claude-edit-sentence)
                  (review nil ,magit-claude-read-only-sentence ,magit-claude-edit-sentence)))
    (pcase-let* ((`(,action ,instruction ,present-sentence ,absent-sentence) case)
                 (prompt (magit-claude-build-prompt
                          action (list (magit-claude-test--app-selection)) instruction)))
      (should (string-search "@src/app.py#L10-14" prompt))
      (should (string-search "-old\n+new" prompt))
      (should (string-search "unstaged" prompt))
      (should (string-search present-sentence prompt))
      (should-not (string-search absent-sentence prompt))
      (when instruction
        (should (string-search instruction prompt))))))

(ert-deftest magit-claude-test-prompt-edit-from-commit ()
  "An edit from a commit points to the current working tree."
  (should (string-search
           "This code comes from commit abc1234; apply the change to the current working tree."
           (magit-claude-build-prompt
            'edit (list (magit-claude-test--app-selection :revision "abc1234" :stage-state nil))
            "renomme"))))

(ert-deftest magit-claude-test-prompt-of-several-selections ()
  "Each selected file gets its reference and its diff block."
  (let ((prompt (magit-claude-build-prompt
                 'review
                 (list (magit-claude-test--app-selection)
                       (magit-claude-test--app-selection :file "src/util.py" :start-line 2 :end-line 2)))))
    (should (string-search "@src/app.py#L10-14" prompt))
    (should (string-search "@src/util.py#L2" prompt))
    (should (= (with-temp-buffer (insert prompt) (how-many "^```diff$" (point-min) (point-max))) 2))))

(ert-deftest magit-claude-test-prompt-without-optional-fields ()
  "Without commit nor index state the prompt has no stray empty line."
  (should (equal (magit-claude-build-prompt
                  'explain (list (magit-claude-test--app-selection :stage-state nil)))
                 (concat "Explain what the change selected below does and why it was likely made.\n\n"
                         "@src/app.py#L10-14\n\n"
                         "```diff\n@@ -10,5 +10,5 @@\n-old\n+new\n```\n\n"
                         "Do not modify any file."))))

(ert-deftest magit-claude-test-reference-of-special-files ()
  "Deleted, renamed, binary and added files are referenced distinctly."
  (should (equal (magit-claude-selection-reference
                  (magit-claude-selection-create :file "src/old.py" :kind 'deleted))
                 "src/old.py (deleted)"))
  (should (equal (magit-claude-selection-reference
                  (magit-claude-selection-create :file "src/moved.py" :old-file "src/orig.py"
                                                 :kind 'renamed))
                 "@src/moved.py (renamed from src/orig.py)"))
  (should (equal (magit-claude-selection-reference
                  (magit-claude-selection-create :file "img.png" :kind 'binary))
                 "@img.png (binary)"))
  (should (equal (magit-claude-selection-reference
                  (magit-claude-selection-create :file "src/new.py" :start-line 1 :end-line 3
                                                 :kind 'added))
                 "@src/new.py#L1-3 (new file)")))

;;; Slices 3 and 4: sending

(cl-defstruct (magit-claude-test-session (:constructor magit-claude-test-session-create))
  "A fake Claude session: a terminal BUFFER, connected when IS-READY."
  buffer
  is-ready)

(defvar magit-claude-test--events nil
  "What the collector backend received, most recent first.")

(defvar magit-claude-test--session nil
  "The session the collector backend resolves, nil when none exists.")

(defun magit-claude-test--collector-backend ()
  "Return a backend recording every call in `magit-claude-test--events'.

:return magit-claude-backend: the backend"
  (magit-claude-backend-create
   :resolve (lambda (root)
              (push (list 'resolve root default-directory
                          (and (project-current) (expand-file-name (project-root (project-current)))))
                    magit-claude-test--events)
              magit-claude-test--session)
   :start (lambda (root)
            (push (list 'start root) magit-claude-test--events)
            (setq magit-claude-test--session
                  (magit-claude-test-session-create
                   :buffer (generate-new-buffer " *claude-test*"))))
   :is-ready #'magit-claude-test-session-is-ready
   :buffer #'magit-claude-test-session-buffer
   :emit (lambda (_session string) (push (list 'emit string) magit-claude-test--events))
   :submit (lambda (_session) (push (list 'submit) magit-claude-test--events))
   :display #'display-buffer))

(defmacro magit-claude-test--with-collector (session &rest body)
  "Run BODY with the collector backend resolving SESSION.

Waiting delays are short so that the connection tests stay fast."
  (declare (indent 1))
  `(let ((magit-claude--backend (magit-claude-test--collector-backend))
         (magit-claude-test--session ,session)
         (magit-claude-test--events nil)
         (magit-claude--submit-delay 0)
         (magit-claude--connection-timeout 0.3)
         (magit-claude--connection-interval 0.02)
         (magit-claude--pending-sends (make-hash-table :test #'equal)))
     (unwind-protect
         (progn ,@body)
       (maphash (lambda (_root timer) (cancel-timer timer)) magit-claude--pending-sends)
       (when magit-claude-test--session
         (kill-buffer (magit-claude-test-session-buffer magit-claude-test--session))))))

(defun magit-claude-test--ready-session ()
  "Return a connected fake session.

:return magit-claude-test-session: the session"
  (magit-claude-test-session-create :buffer (generate-new-buffer " *claude-test*") :is-ready t))

(defun magit-claude-test--events-of (kind)
  "Return the recorded events of KIND, oldest first.

:param kind: an event symbol such as `emit'
:return list: the events"
  (reverse (seq-filter (lambda (event) (eq (car event) kind)) magit-claude-test--events)))

(defun magit-claude-test--last-message ()
  "Return the last line of the *Messages* buffer.

:return string: the last message"
  (with-current-buffer (messages-buffer)
    (goto-char (point-max))
    ;; Repeated messages are collapsed as "text [N times]".
    (replace-regexp-in-string
     " \\[[0-9]+ times\\]\\'" ""
     (string-trim (buffer-substring-no-properties (line-beginning-position 0) (point-max))))))

(defun magit-claude-test--wait-for (predicate seconds)
  "Let timers run until PREDICATE holds or SECONDS elapse.

:param predicate: a function without argument
:param seconds: the longest wait
:return boolean: the last value of PREDICATE"
  (let ((deadline (+ (float-time) seconds)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.01))
    (funcall predicate)))

(defun magit-claude-test--is-waiting-p ()
  "Return non-nil while a prompt waits or a connection timer is live.

:return boolean: non-nil when something still waits"
  (or (> (hash-table-count magit-claude--pending-sends) 0)
      (seq-some (lambda (timer) (eq (timer--function timer) #'magit-claude--check-connection))
                timer-list)))

(ert-deftest magit-claude-test-multiline-prompt-is-one-paste ()
  "A multi-line prompt is typed as one paste, then submitted once."
  (magit-claude-test--with-collector (magit-claude-test--ready-session)
    (let ((prompt (concat (mapconcat (lambda (number) (format "line %d  " number))
                                     (number-sequence 1 18) "\n")
                          "\n\n\nlast")))
      (should (magit-claude--send magit-claude-test--session prompt "Expliquer : src/app.py#L10-14"))
      (should (equal (mapcar #'car (reverse magit-claude-test--events)) '(emit submit)))
      (should (equal (cadr (car (magit-claude-test--events-of 'emit)))
                     (concat "\e[200~" prompt "\e[201~")))
      (should (get-buffer-window (magit-claude-test-session-buffer magit-claude-test--session)))
      (should-not (eq (window-buffer (selected-window))
                      (magit-claude-test-session-buffer magit-claude-test--session)))
      (should (equal (magit-claude-test--last-message) "Claude Expliquer : src/app.py#L10-14")))))

(ert-deftest magit-claude-test-escape-in-diff-cannot-close-paste ()
  "An escape character of the diff is made visible: one paste, one message."
  (magit-claude-test--with-collector (magit-claude-test--ready-session)
    (magit-claude--send magit-claude-test--session "before\e[201~after" "Relire : x")
    (let ((typed (cadr (car (magit-claude-test--events-of 'emit)))))
      (should (equal typed "\e[200~before^[[201~after\e[201~")))
    (should (= (length (magit-claude-test--events-of 'submit)) 1))))

(ert-deftest magit-claude-test-empty-instruction ()
  "An empty or blank instruction sends nothing and starts nothing."
  (dolist (action '(ask edit))
    (dolist (instruction '("" "   "))
      (magit-claude-test--with-repository
        (with-current-buffer (magit-claude-test--status-buffer)
          (magit-claude-test--goto "^\\+changed 3")
          (magit-claude-test--with-collector nil
            (cl-letf (((symbol-function 'read-string) (lambda (&rest _) instruction)))
              (magit-claude-run-action action))
            (should-not magit-claude-test--events)
            (should (equal (magit-claude-test--last-message)
                           magit-claude-empty-instruction-message))))))))

(ert-deftest magit-claude-test-no-send-without-code ()
  "From a log commit line, no action asks anything nor sends anything."
  (magit-claude-test--with-repository
    (with-current-buffer (magit-log-setup-buffer '("HEAD") nil nil)
      (magit-claude-test--goto "initial")
      (magit-claude-test--with-collector (magit-claude-test--ready-session)
        (cl-letf (((symbol-function 'read-string)
                   (lambda (&rest _) (error "No instruction may be asked"))))
          (dolist (action '(ask edit explain review))
            (should-error (magit-claude-run-action action) :type 'user-error)))
        (should-not magit-claude-test--events)))))

(ert-deftest magit-claude-test-session-resolved-from-root ()
  "From a subdirectory, the session is resolved from the repository root."
  (magit-claude-test--with-repository
    (let ((root default-directory))
      (with-current-buffer (magit-claude-test--status-buffer)
        (magit-claude-test--goto "^\\+changed 3")
        (setq default-directory (expand-file-name "src/" root))
        (magit-claude-test--with-collector (magit-claude-test--ready-session)
          (magit-claude-run-action 'explain)
          (should (equal (car (magit-claude-test--events-of 'resolve))
                         (list 'resolve root root root)))
          (should (= (length (magit-claude-test--events-of 'emit)) 1)))))))

(ert-deftest magit-claude-test-closed-session ()
  "A session whose terminal was killed gets nothing and a clear message."
  (magit-claude-test--with-collector (magit-claude-test--ready-session)
    (kill-buffer (magit-claude-test-session-buffer magit-claude-test--session))
    (should-not (magit-claude--send magit-claude-test--session "prompt" "Relire : x"))
    (should-not (magit-claude-test--events-of 'emit))
    (should (equal (magit-claude-test--last-message) magit-claude-closed-session-message))
    (setf (magit-claude-test-session-buffer magit-claude-test--session)
          (generate-new-buffer " *claude-test*"))))

(ert-deftest magit-claude-test-claude-code-ide-contract ()
  "Every claude-code-ide function the adapter calls still exists."
  (skip-unless (require 'claude-code-ide nil t))
  (dolist (function magit-claude-claude-code-ide-functions)
    (should (fboundp function))))

(ert-deftest magit-claude-test-start-then-send ()
  "Without session, one is started and the prompt leaves at connection."
  (magit-claude-test--with-collector nil
    (magit-claude--deliver "/repo/" "prompt" "Relire : x")
    (should (equal (magit-claude-test--events-of 'start) '((start "/repo/"))))
    (should (equal (magit-claude-test--last-message) magit-claude-starting-message))
    (should-not (magit-claude-test--events-of 'emit))
    (setf (magit-claude-test-session-is-ready magit-claude-test--session) t)
    (should (magit-claude-test--wait-for
             (lambda () (magit-claude-test--events-of 'submit)) 1.0))
    (should (= (length (magit-claude-test--events-of 'emit)) 1))
    (should (get-buffer-window (magit-claude-test-session-buffer magit-claude-test--session)))
    (should-not (magit-claude-test--is-waiting-p))))

(ert-deftest magit-claude-test-session-still-connecting ()
  "A session that exists but is not connected yet is not started again."
  (magit-claude-test--with-collector
      (magit-claude-test-session-create :buffer (generate-new-buffer " *claude-test*"))
    (magit-claude--deliver "/repo/" "prompt" "Relire : x")
    (run-with-timer 0.05 nil (lambda ()
                               (setf (magit-claude-test-session-is-ready magit-claude-test--session) t)))
    (should (magit-claude-test--wait-for
             (lambda () (magit-claude-test--events-of 'submit)) 1.0))
    (should-not (magit-claude-test--events-of 'start))))

(ert-deftest magit-claude-test-second-request-while-waiting ()
  "A request coming while another waits is refused; only the first leaves."
  (magit-claude-test--with-collector nil
    (magit-claude--deliver "/repo/" "first" "Relire : x")
    (magit-claude--deliver "/repo/" "second" "Relire : y")
    (should (equal (magit-claude-test--last-message) magit-claude-already-waiting-message))
    (setf (magit-claude-test-session-is-ready magit-claude-test--session) t)
    (should (magit-claude-test--wait-for
             (lambda () (magit-claude-test--events-of 'submit)) 1.0))
    (should (equal (magit-claude-test--events-of 'emit)
                   '((emit "\e[200~first\e[201~"))))))

(ert-deftest magit-claude-test-connection-timeout ()
  "A session never connecting drops the prompt and leaves nothing waiting."
  (magit-claude-test--with-collector nil
    (magit-claude--deliver "/repo/" "prompt" "Relire : x")
    (should (magit-claude-test--wait-for
             (lambda () (not (magit-claude-test--is-waiting-p))) 2.0))
    (should-not (magit-claude-test--events-of 'emit))
    (should (equal (magit-claude-test--last-message)
                   (format "Claude ne s'est pas connecté en 0.3 s : rien envoyé (voir le buffer %s)"
                           (buffer-name (magit-claude-test-session-buffer
                                         magit-claude-test--session)))))))

;;; Slice 5: menu and bindings

(defun magit-claude-test--suffix-command (prefix key)
  "Return the command bound to KEY in the transient PREFIX.

:param prefix: a transient prefix symbol
:param key: the key of the suffix
:return symbol: the command"
  (let ((suffix (transient-get-suffix prefix key)))
    ;; A suffix specification is (CLASS . PLIST).
    (plist-get (cdr suffix) :command)))

(defun magit-claude-test--count-key (layout key)
  "Return how many suffixes of LAYOUT use KEY.

:param layout: a transient layout, nested lists and vectors
:param key: the key looked for
:return integer: the number of suffixes"
  (cond ((vectorp layout)
         (magit-claude-test--count-key (append layout nil) key))
        ((consp layout)
         (+ (if (and (eq (car layout) :key) (consp (cdr layout)) (equal (cadr layout) key)) 1 0)
            (magit-claude-test--count-key (car layout) key)
            (magit-claude-test--count-key (cdr layout) key)))
        (t 0)))

(ert-deftest magit-claude-test-menu-suffixes ()
  "The menu offers the four actions and the general menu on fixed keys."
  (should (equal (mapcar (lambda (key) (magit-claude-test--suffix-command 'magit-claude key))
                         '("i" "m" "e" "r" "g"))
                 '(magit-claude-ask magit-claude-edit magit-claude-explain magit-claude-review
                   claude-code-ide-menu))))

(ert-deftest magit-claude-test-menu-heading-shows-scope ()
  "The heading of the menu tells what would be sent."
  (magit-claude-test--with-repository
    (with-current-buffer (magit-claude-test--status-buffer)
      (magit-claude-test--goto "^\\+changed 25")
      (should (equal (magit-claude-scope-description) "Claude : hunk src/app.py L22-28"))
      (magit-claude-test--goto "^\\* ?Recent commits\\|^Recent commits")
      (should (equal (magit-claude-scope-description) "Claude : aucun code au point")))))

(ert-deftest magit-claude-test-instruction-is-read-and-sent ()
  "The typed instruction reaches Claude, read with its own history."
  (magit-claude-test--with-repository
    (with-current-buffer (magit-claude-test--status-buffer)
      (magit-claude-test--goto "^\\+changed 3")
      (magit-claude-test--with-collector (magit-claude-test--ready-session)
        (let (read-arguments)
          (cl-letf (((symbol-function 'read-string)
                     (lambda (&rest arguments) (setq read-arguments arguments) "pourquoi ?")))
            (call-interactively #'magit-claude-ask))
          (should (equal (car read-arguments) "Interroger : "))
          (should (eq (nth 2 read-arguments) 'magit-claude-instruction-history))
          (should (string-search "Question: pourquoi ?"
                                 (cadr (car (magit-claude-test--events-of 'emit))))))))))

(ert-deftest magit-claude-test-edit-prompt-from-commit ()
  "From a commit, the edit prompt says the working tree will be changed."
  (magit-claude-test--with-repository
    (magit-claude-test--git "commit" "-q" "-a" "-m" "change")
    (let ((revision (magit-rev-parse "HEAD")))
      (with-current-buffer (magit-revision-setup-buffer revision nil nil)
        (magit-claude-test--goto "^\\+changed 3")
        (magit-claude-test--with-collector (magit-claude-test--ready-session)
          (let (minibuffer-prompt)
            (cl-letf (((symbol-function 'read-string)
                       (lambda (prompt &rest _) (setq minibuffer-prompt prompt) "")))
              (call-interactively #'magit-claude-edit))
            (should (equal minibuffer-prompt
                           (format "Modifier (working tree actuel, depuis %s) : "
                                   (magit-rev-abbrev revision))))))))))

(ert-deftest magit-claude-test-f2-bindings ()
  "F2 opens the menu in magit and is left alone elsewhere."
  (should (eq (keymap-lookup magit-mode-map "<f2>") #'magit-claude))
  (should-not (eq (keymap-lookup global-map "<f2>") #'magit-claude)))

(ert-deftest magit-claude-test-dispatch-entry ()
  "The magit dispatch menu opens the Claude menu on `.', its only user."
  (skip-unless (require 'forge nil t))
  (should (eq (magit-claude-test--suffix-command 'magit-dispatch ".") #'magit-claude))
  (should (= (magit-claude-test--count-key (get 'magit-dispatch 'transient--layout) ".") 1)))

;;; test-magit-claude.el ends here
