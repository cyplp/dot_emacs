;;; conf-magit-claude.el --- Send magit diff selections to Claude Code -*- lexical-binding: t -*-

;;; Commentary:

;; From any magit buffer showing a diff, designate code — the active region
;; inside a hunk, else the hunk at point, else the whole file at point — and
;; send it to the claude-code-ide session of the repository with an action:
;; ask, edit, explain or review.
;;
;; The diff itself travels with the request: removed lines and the commit the
;; code comes from would be lost by visiting the file and mentioning it.
;;
;; Specification: docs/specs/magit-claude-actions.md

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'magit)
(require 'transient)

;; --- Selection --------------------------------------------------------------

(cl-defstruct (magit-claude-selection (:constructor magit-claude-selection-create))
  "A piece of diff designated in a magit buffer.
FILE is relative to the repository root.  START-LINE and END-LINE are
line numbers in the current version of FILE, nil when the selection has
no meaningful range (deleted, binary or purely renamed file).  KIND is
one of `modified', `added', `deleted', `renamed', `binary' and
`untracked'.  STAGE-STATE is `staged', `unstaged' or nil, REVISION the
abbreviated commit the diff belongs to, or nil."
  file
  old-file
  start-line
  end-line
  diff-text
  revision
  stage-state
  kind)

(defconst magit-claude-no-code-message
  "Placez le point sur un hunk, un fichier ou sélectionnez des lignes de diff"
  "Error shown when nothing at point can be sent to Claude.")

(defconst magit-claude-no-repository-message
  "Pas de dépôt git pour ce buffer"
  "Error shown when the buffer belongs to no git repository.")

(defun magit-claude--repository-root ()
  "Return the root directory of the repository of the current buffer.

:return string: the absolute root directory, with a trailing slash
:raise user-error: when the buffer belongs to no repository"
  (or (magit-toplevel)
      (user-error "%s" magit-claude-no-repository-message)))

(defun magit-claude--line-range (first-new-line body-lines first-index last-index)
  "Return the range, in the new file, of some lines of a hunk body.

A removed line has no number in the new file: it is anchored on the new
line that follows it, which is where it used to be.  Lines that are not
diff lines (\"\\ No newline at end of file\") are ignored.

:param first-new-line: number of the first line of the hunk in the new file
:param body-lines: the lines of the hunk body, without the @@ heading
:param first-index: index in BODY-LINES of the first selected line
:param last-index: index in BODY-LINES of the last selected line
:return cons: (START . END), or nil when no selected line is a diff line"
  (let ((new-line first-new-line)
        (anchors nil))
    (cl-loop for line in body-lines
             for index from 0
             for prefix = (and (> (length line) 0) (aref line 0))
             do (let ((is-selected (<= first-index index last-index)))
                  (pcase prefix
                    ((or ?\s ?+)
                     (when is-selected (push new-line anchors))
                     (cl-incf new-line))
                    (?- (when is-selected (push new-line anchors))))))
    (and anchors
         (cons (apply #'min anchors) (apply #'max anchors)))))

(defun magit-claude--section-text (section)
  "Return the raw text of SECTION.

Properties are dropped: magit-delta hides the +/- markers behind
`display' properties and overlays, the underlying text stays the diff git
produced.

:param section: a magit section
:return string: the text between the start and the end of SECTION"
  (buffer-substring-no-properties (oref section start) (oref section end)))

(defun magit-claude--hunk-body-lines (hunk)
  "Return the body lines of HUNK, without its @@ heading.

:param hunk: a magit hunk section
:return list: the lines of the body, as strings without newline"
  (split-string (buffer-substring-no-properties (oref hunk content) (oref hunk end))
                "\n" t))

(defun magit-claude--is-meta-hunk-p (hunk)
  "Return non-nil when HUNK carries no line range (mode or rename change).

:param hunk: a magit hunk section
:return boolean: non-nil for a meta hunk"
  (null (oref hunk to-range)))

(defun magit-claude--file-kind (file-section)
  "Return the kind of change shown by FILE-SECTION.

:param file-section: a magit file section
:return symbol: one of `binary', `added', `deleted', `renamed',
`untracked' and `modified'"
  (let ((header (or (oref file-section header) "")))
    (cond ((oref file-section binary) 'binary)
          ((string-match-p "^new file mode" header) 'added)
          ((string-match-p "^deleted file mode" header) 'deleted)
          ((oref file-section source) 'renamed)
          ((eq (magit-diff-type file-section) 'untracked) 'untracked)
          (t 'modified))))

(defun magit-claude--stage-state (section)
  "Return `staged' or `unstaged' for SECTION, nil for any other diff type.

:param section: a magit file or hunk section
:return symbol: `staged', `unstaged' or nil"
  (car (memq (magit-diff-type section) '(staged unstaged))))

(defun magit-claude--revision ()
  "Return the abbreviated commit shown by the current buffer, or nil.

:return string: the abbreviated hash, or nil outside a commit diff"
  (cond ((derived-mode-p 'magit-revision-mode)
         (magit-rev-abbrev magit-buffer-revision))
        ((and (derived-mode-p 'magit-diff-mode)
              (eq (magit-diff-type) 'committed))
         magit-buffer-diff-range)))

(defun magit-claude--make-selection (file-section &rest slots)
  "Return a selection of FILE-SECTION completed by SLOTS.

:param file-section: the magit file section the selection belongs to
:param slots: keyword arguments of `magit-claude-selection-create'
:return magit-claude-selection: the new selection"
  (apply #'magit-claude-selection-create
         :file (oref file-section value)
         :old-file (oref file-section source)
         :kind (magit-claude--file-kind file-section)
         :revision (magit-claude--revision)
         :stage-state (magit-claude--stage-state file-section)
         slots))

(defun magit-claude--body-line-index (hunk position)
  "Return the index, among the body lines of HUNK, of the line at POSITION.

A position on the @@ heading counts as the first body line.

:param hunk: a magit hunk section
:param position: a buffer position inside HUNK
:return integer: the zero-based index of the body line"
  (if (< position (oref hunk content))
      0
    (count-lines (oref hunk content)
                 (save-excursion (goto-char position) (line-beginning-position)))))

(defun magit-claude--hunk-selection (hunk &optional region-beginning region-end)
  "Return the selection of HUNK, restricted to a region when given.

:param hunk: a magit hunk section with a line range
:param region-beginning: start of the region inside the hunk body, or nil
:param region-end: end of the region inside the hunk body, or nil
:return magit-claude-selection: the selection"
  (let* ((body-lines (magit-claude--hunk-body-lines hunk))
         (first-new-line (car (oref hunk to-range)))
         (is-region (and region-beginning region-end))
         (first-index (if is-region
                          (magit-claude--body-line-index hunk region-beginning)
                        0))
         (last-body-index (1- (length body-lines)))
         ;; A region ending at the very end of the hunk points past its last line.
         (last-index (if is-region
                         (min last-body-index
                              (magit-claude--body-line-index hunk region-end))
                       last-body-index))
         (range (magit-claude--line-range first-new-line body-lines first-index last-index))
         (text (if is-region
                   (concat (string-join (seq-subseq body-lines first-index (1+ last-index)) "\n")
                           "\n")
                 (magit-claude--section-text hunk))))
    (magit-claude--make-selection (oref hunk parent)
                                  :start-line (car range)
                                  :end-line (cdr range)
                                  :diff-text text)))

(defun magit-claude--file-selection (file-section)
  "Return the selection of the whole diff of FILE-SECTION.

:param file-section: a magit file section
:return magit-claude-selection: the selection"
  (let* ((hunks (seq-remove #'magit-claude--is-meta-hunk-p
                            (oref file-section children)))
         (ranges (mapcar (lambda (hunk) (oref hunk to-range)) hunks))
         (kind (magit-claude--file-kind file-section))
         (has-range (and ranges (not (memq kind '(deleted binary))))))
    (magit-claude--make-selection
     file-section
     :start-line (and has-range (apply #'min (mapcar #'car ranges)))
     :end-line (and has-range
                    (apply #'max (mapcar #'magit-claude--range-last-line ranges)))
     :diff-text (mapconcat #'magit-claude--section-text hunks ""))))

(defun magit-claude--range-last-line (range)
  "Return the last line covered by a hunk RANGE.

:param range: a hunk range (START COUNT), as magit stores it
:return integer: the last line, START itself for an empty range"
  (pcase-let ((`(,start ,count) range))
    (max start (+ start count -1))))

(defun magit-claude--section-selection (section)
  "Return the selection of a hunk or file SECTION, without region.

:param section: a magit hunk or file section
:return magit-claude-selection: the selection"
  (if (and (magit-section-match 'hunk section)
           (not (magit-claude--is-meta-hunk-p section)))
      (magit-claude--hunk-selection section)
    (magit-claude--file-selection
     (if (magit-section-match 'hunk section) (oref section parent) section))))

(defun magit-claude-selections-at-point ()
  "Return the selections designated at point in a magit buffer.

The active region inside a hunk selects its lines; a region over sibling
hunks or files selects all of them; otherwise the hunk or the file at
point is selected.

:return list: a non-empty list of `magit-claude-selection'
:raise user-error: outside a repository or when nothing at point is code"
  (magit-claude--repository-root)
  (let ((section (magit-current-section))
        (siblings (magit-region-sections '(hunk file) t)))
    (cond
     ((and section
           (magit-section-match 'hunk section)
           (not (magit-claude--is-meta-hunk-p section))
           (eq (magit-diff-scope section) 'region))
      (list (magit-claude--hunk-selection section
                                          (magit-diff-hunk-region-beginning)
                                          (region-end))))
     (siblings
      (mapcar #'magit-claude--section-selection siblings))
     ((and section (magit-section-match '(hunk file) section))
      (list (magit-claude--section-selection section)))
     (t (user-error "%s" magit-claude-no-code-message)))))

;; --- Prompt -----------------------------------------------------------------

;; Prompts are written in English like the rest of the code; Claude answers in
;; the language its own configuration asks for.

(defconst magit-claude-read-only-sentence "Do not modify any file."
  "Sentence closing every prompt that must not change the code.")

(defconst magit-claude-edit-sentence "Apply the requested change to the files."
  "Sentence closing the prompt of the edit action.")

(defconst magit-claude-actions
  '((ask :label "Interroger"
         :intro "Answer the following question about the code selected below."
         :instruction-label "Question"
         :needs-instruction t)
    (edit :label "Modifier"
          :intro "Make the following change to the code selected below."
          :instruction-label "Requested change"
          :needs-instruction t
          :is-edit t)
    (explain :label "Expliquer"
             :intro "Explain what the change selected below does and why it was likely made.")
    (review :label "Relire"
            :intro "Review the change selected below: point out bugs, risky edge cases and readability issues."))
  "The actions offered on a selection, keyed by symbol.
Each value is a plist: `:label' shown to the user, `:intro' opening the
prompt, `:instruction-label' introducing the user's instruction,
`:needs-instruction' when the user must type one, `:is-edit' when Claude
may change the files.")

(defun magit-claude--action-property (action property)
  "Return PROPERTY of ACTION in `magit-claude-actions'.

:param action: an action symbol, such as `ask'
:param property: a keyword of the action plist
:return: the value of the property"
  (plist-get (alist-get action magit-claude-actions) property))

(defun magit-claude-selection-reference (selection)
  "Return how SELECTION is referenced in a prompt.

A file present on disk is mentioned with @, so that Claude can open it;
a deleted file is only named.

:param selection: a `magit-claude-selection'
:return string: such as \"@src/app.py#L10-14\""
  (let* ((file (magit-claude-selection-file selection))
         (start-line (magit-claude-selection-start-line selection))
         (end-line (magit-claude-selection-end-line selection))
         (range (cond ((null start-line) "")
                      ((eql start-line end-line) (format "#L%d" start-line))
                      (t (format "#L%d-%d" start-line end-line)))))
    (pcase (magit-claude-selection-kind selection)
      ('deleted (format "%s (deleted)" file))
      ('renamed (format "@%s%s (renamed from %s)"
                        file range (magit-claude-selection-old-file selection)))
      ('binary (format "@%s (binary)" file))
      ('added (format "@%s%s (new file)" file range))
      ('untracked (format "@%s (untracked)" file))
      (_ (format "@%s%s" file range)))))

(defun magit-claude--selection-origin (selection)
  "Return the words telling where the diff of SELECTION comes from, or nil.

:param selection: a `magit-claude-selection'
:return string: such as \"unstaged changes\", or nil"
  (pcase (magit-claude-selection-stage-state selection)
    ('staged "staged changes")
    ('unstaged "unstaged changes")))

(defun magit-claude--selection-block (selection)
  "Return the prompt lines describing SELECTION.

:param selection: a `magit-claude-selection'
:return list: the lines, as strings"
  (let ((origin (magit-claude--selection-origin selection))
        (diff-text (string-trim-right (or (magit-claude-selection-diff-text selection) ""))))
    (delq nil
          (list (concat (magit-claude-selection-reference selection)
                        (and origin (format " (%s)" origin)))
                (and (not (string-empty-p diff-text))
                     (concat "```diff\n" diff-text "\n```"))))))

(defun magit-claude--commit-sentence (action selections)
  "Return the sentence naming the commit SELECTIONS come from, or nil.

:param action: the action symbol
:param selections: the list of `magit-claude-selection'
:return string: the sentence, or nil when the diff belongs to no commit"
  (when-let* ((revision (seq-some #'magit-claude-selection-revision selections)))
    (if (magit-claude--action-property action :is-edit)
        (format "This code comes from commit %s; apply the change to the current working tree."
                revision)
      (format "This code comes from commit %s." revision))))

(defun magit-claude-build-prompt (action selections &optional instruction)
  "Return the prompt asking Claude to perform ACTION on SELECTIONS.

:param action: an action symbol of `magit-claude-actions'
:param selections: a non-empty list of `magit-claude-selection'
:param instruction: the text typed by the user, for actions needing one
:return string: the prompt"
  (let ((instruction-label (magit-claude--action-property action :instruction-label)))
    (string-join
     (append
      (list (magit-claude--action-property action :intro))
      (and instruction-label
           (list (format "%s: %s" instruction-label (string-trim instruction))))
      (mapcan #'magit-claude--selection-block selections)
      (delq nil (list (magit-claude--commit-sentence action selections)))
      (list (if (magit-claude--action-property action :is-edit)
                magit-claude-edit-sentence
              magit-claude-read-only-sentence)))
     "\n\n")))

;; --- claude-code-ide adapter ------------------------------------------------

;; The only place touching claude-code-ide, private functions included: they
;; may change with `:rev :newest', a contract test checks they still exist.
;; Tests swap the whole backend instead of mocking functions one by one.

(declare-function claude-code-ide "claude-code-ide" ())
(declare-function claude-code-ide--resolve-session "claude-code-ide" (intent &optional prompt))
(declare-function claude-code-ide--terminal-send-string "claude-code-ide" (string))
(declare-function claude-code-ide--terminal-send-return "claude-code-ide" ())
(declare-function claude-code-ide-mcp-session-buffer "claude-code-ide-mcp" (session))
(declare-function claude-code-ide-mcp-session-client "claude-code-ide-mcp" (session))

;; claude-code-ide is loaded lazily: declared so the compiler knows it.
(defvar claude-code-ide-window-height)

(defconst magit-claude-claude-code-ide-functions
  '(claude-code-ide
    claude-code-ide--resolve-session
    claude-code-ide--terminal-send-string
    claude-code-ide--terminal-send-return
    claude-code-ide-mcp-session-buffer
    claude-code-ide-mcp-session-client)
  "The claude-code-ide functions the default backend relies on.")

(cl-defstruct (magit-claude-backend (:constructor magit-claude-backend-create))
  "How to reach Claude.  Every slot holds a function.
RESOLVE takes a repository root and returns a session or nil; START
takes a root and starts a session there; IS-READY, BUFFER and SUBMIT
take a session; EMIT takes a session and a string to type; DISPLAY
takes the session buffer and shows it without selecting it."
  resolve
  start
  is-ready
  buffer
  emit
  submit
  display)

(defun magit-claude--with-session-buffer (session function)
  "Call FUNCTION in the terminal buffer of SESSION.

:param session: a claude-code-ide session
:param function: a function without argument"
  (with-current-buffer (claude-code-ide-mcp-session-buffer session)
    (funcall function)))

(defun magit-claude--claude-code-ide-backend ()
  "Return the backend talking to claude-code-ide, loading it on first use.

:return magit-claude-backend: the backend"
  (require 'claude-code-ide)
  (magit-claude-backend-create
   :resolve (lambda (_root)
              (claude-code-ide--resolve-session 'auto "Send to Claude instance: "))
   :start (lambda (_root) (claude-code-ide))
   :is-ready #'claude-code-ide-mcp-session-client
   :buffer #'claude-code-ide-mcp-session-buffer
   :emit (lambda (session string)
           (magit-claude--with-session-buffer
            session (lambda () (claude-code-ide--terminal-send-string string))))
   :submit (lambda (session)
             (magit-claude--with-session-buffer
              session #'claude-code-ide--terminal-send-return))
   ;; Split the magit window itself instead of a frame-wide side window, so
   ;; the answer sits under the code it is about; focus stays in magit.
   :display (lambda (buffer)
              (unless (get-buffer-window buffer)
                (display-buffer
                 buffer
                 `((display-buffer-below-selected)
                   (inhibit-same-window . t)
                   (window-height . ,claude-code-ide-window-height)))))))

(defvar magit-claude--backend nil
  "The backend used to reach Claude; nil means claude-code-ide.
Bound by the tests.")

(defun magit-claude--resolve-session (backend root)
  "Return the session of ROOT found by BACKEND, or nil.

claude-code-ide finds the project of `default-directory': called from a
subdirectory it could pick a nested project instead of the repository.

:param backend: a `magit-claude-backend'
:param root: the repository root
:return: the session, or nil"
  (let ((default-directory root))
    (funcall (magit-claude-backend-resolve backend) root)))

(defun magit-claude--start-session (backend root)
  "Start a session of ROOT with BACKEND.

:param backend: a `magit-claude-backend'
:param root: the repository root"
  (let ((default-directory root))
    (funcall (magit-claude-backend-start backend) root)))

(defun magit-claude--current-backend ()
  "Return the backend in use.

:return magit-claude-backend: `magit-claude--backend' or the claude-code-ide one"
  (or magit-claude--backend (magit-claude--claude-code-ide-backend)))

;; --- Sending ----------------------------------------------------------------

(defconst magit-claude-paste-start "\e[200~"
  "Sequence opening a bracketed paste.")

(defconst magit-claude-paste-end "\e[201~"
  "Sequence closing a bracketed paste.")

(defvar magit-claude--submit-delay 0.1
  "Seconds between the paste and the return key.
The same pause as `claude-code-ide-send-prompt': a return arriving while
the CLI still processes the paste would be swallowed by it.")

(defconst magit-claude-empty-instruction-message "Consigne vide : rien n'est envoyé"
  "Message shown when the user typed no instruction.")

(defconst magit-claude-closed-session-message "Session Claude fermée : rien envoyé"
  "Message shown when the session has no live terminal any more.")

(defun magit-claude--neutralize-escapes (prompt)
  "Return PROMPT with every escape character made visible as ^[.

A diff may contain the sequence closing a bracketed paste: sent raw, it
would end the paste early and submit the rest as another message.

:param prompt: the prompt text
:return string: the prompt without escape character"
  (string-replace "\e" "^[" prompt))

(defun magit-claude--send (session prompt summary)
  "Type PROMPT into SESSION as a single message, then report SUMMARY.

The CLI submits on every newline it receives: the prompt is wrapped in
a bracketed paste so that its lines reach it as one message.

:param session: the session to type into
:param prompt: the prompt text
:param summary: the description of the request for the final message
:return boolean: non-nil when the prompt was sent"
  (let* ((backend (magit-claude--current-backend))
         (buffer (funcall (magit-claude-backend-buffer backend) session)))
    (if (not (buffer-live-p buffer))
        (progn (message "%s" magit-claude-closed-session-message) nil)
      (funcall (magit-claude-backend-emit backend) session
               (concat magit-claude-paste-start
                       (magit-claude--neutralize-escapes prompt)
                       magit-claude-paste-end))
      (sit-for magit-claude--submit-delay)
      (funcall (magit-claude-backend-submit backend) session)
      ;; The request starts from magit: the user stays there, as after a stage.
      (funcall (magit-claude-backend-display backend) buffer)
      (message "Claude %s" summary)
      t)))

;; --- Waiting for a new session ----------------------------------------------

;; claude-code-ide runs no hook when the CLI connects to its MCP server: the
;; session is polled until it has a client, within a bounded delay.

(defvar magit-claude--connection-timeout 30
  "Seconds to wait for a new Claude session to connect.")

(defvar magit-claude--connection-interval 0.5
  "Seconds between two checks of a session being connected.")

(defvar magit-claude--pending-sends (make-hash-table :test #'equal)
  "Timers of the prompts waiting for a session, keyed by repository root.")

(defconst magit-claude-starting-message
  "Démarrage de Claude… le prompt partira à la connexion"
  "Message shown when a session is being started for the request.")

(defconst magit-claude-already-waiting-message
  "Un envoi attend déjà la connexion de Claude pour ce dépôt"
  "Message shown when a second request comes while one is waiting.")

(defun magit-claude--stop-waiting (root)
  "Forget the prompt waiting for a session of ROOT.

:param root: the repository root"
  (when-let* ((timer (gethash root magit-claude--pending-sends)))
    (cancel-timer timer))
  (remhash root magit-claude--pending-sends))

(defun magit-claude--check-connection (root prompt summary deadline)
  "Send PROMPT once the session of ROOT is connected, give up after DEADLINE.

:param root: the repository root
:param prompt: the prompt text
:param summary: the description of the request for the final message
:param deadline: the `float-time' after which the prompt is dropped"
  (let* ((backend (magit-claude--current-backend))
         ;; Resolved again on each check: the started session did not exist
         ;; when the wait began.
         (session (magit-claude--resolve-session backend root)))
    (cond
     ((and session (funcall (magit-claude-backend-is-ready backend) session))
      (magit-claude--stop-waiting root)
      (magit-claude--send session prompt summary))
     ((> (float-time) deadline)
      (magit-claude--stop-waiting root)
      (let ((buffer (and session (funcall (magit-claude-backend-buffer backend) session))))
        ;; Formatted apart: `message' would curve the apostrophe of its format.
        (message "%s" (format "Claude ne s'est pas connecté en %s s : rien envoyé (voir le buffer %s)"
                              magit-claude--connection-timeout
                              (if (buffer-live-p buffer) (buffer-name buffer) "*Messages*"))))))))

(defun magit-claude--wait-then-send (root prompt summary)
  "Send PROMPT to the session of ROOT as soon as it is connected.

:param root: the repository root
:param prompt: the prompt text
:param summary: the description of the request for the final message"
  (let ((deadline (+ (float-time) magit-claude--connection-timeout)))
    (puthash root
             (run-with-timer magit-claude--connection-interval
                             magit-claude--connection-interval
                             #'magit-claude--check-connection
                             root prompt summary deadline)
             magit-claude--pending-sends)))

(defun magit-claude--deliver (root prompt summary)
  "Send PROMPT to the Claude session of ROOT, starting one when needed.

:param root: the repository root
:param prompt: the prompt text
:param summary: the description of the request for the final message"
  (if (gethash root magit-claude--pending-sends)
      (message "%s" magit-claude-already-waiting-message)
    (let* ((backend (magit-claude--current-backend))
           (session (magit-claude--resolve-session backend root)))
      (if (and session (funcall (magit-claude-backend-is-ready backend) session))
          (magit-claude--send session prompt summary)
        (unless session
          (magit-claude--start-session backend root))
        (message "%s" magit-claude-starting-message)
        (magit-claude--wait-then-send root prompt summary)))))

;; --- Actions ----------------------------------------------------------------

(defvar magit-claude-instruction-history nil
  "Instructions typed for Claude, for M-p and M-n in the minibuffer.")

(defun magit-claude--summary (action selections)
  "Return the description of ACTION on SELECTIONS for the final message.

:param action: the action symbol
:param selections: the list of `magit-claude-selection'
:return string: such as \"Expliquer : src/app.py#L10-14 +1\""
  (let ((reference (string-remove-prefix
                    "@" (magit-claude-selection-reference (car selections))))
        (others (length (cdr selections))))
    (format "%s : %s%s"
            (magit-claude--action-property action :label)
            reference
            (if (> others 0) (format " +%d" others) ""))))

(defun magit-claude--instruction-prompt (action selections)
  "Return the minibuffer prompt asking the instruction of ACTION.

:param action: the action symbol
:param selections: the list of `magit-claude-selection'
:return string: the minibuffer prompt"
  (let ((revision (seq-some #'magit-claude-selection-revision selections)))
    (if (and revision (magit-claude--action-property action :is-edit))
        (format "Modifier (working tree actuel, depuis %s) : " revision)
      (format "%s : " (magit-claude--action-property action :label)))))

(defun magit-claude-dispatch (action selections &optional instruction)
  "Ask Claude to perform ACTION on SELECTIONS, with INSTRUCTION when needed.

:param action: an action symbol of `magit-claude-actions'
:param selections: the list of `magit-claude-selection' to send
:param instruction: the text typed by the user, for actions needing one"
  (if (and (magit-claude--action-property action :needs-instruction)
           (string-blank-p (or instruction "")))
      (message "%s" magit-claude-empty-instruction-message)
    (magit-claude--deliver (magit-claude--repository-root)
                           (magit-claude-build-prompt action selections instruction)
                           (magit-claude--summary action selections))))

(defun magit-claude-run-action (action)
  "Perform ACTION on the code at point, reading an instruction when needed.

The selection is read first: nothing is asked when there is no code.

:param action: an action symbol of `magit-claude-actions'"
  (let* ((selections (magit-claude-selections-at-point))
         (instruction (and (magit-claude--action-property action :needs-instruction)
                           (read-string (magit-claude--instruction-prompt action selections)
                                        nil 'magit-claude-instruction-history))))
    (magit-claude-dispatch action selections instruction)))

(defun magit-claude-ask ()
  "Ask Claude a question about the code at point."
  (interactive)
  (magit-claude-run-action 'ask))

(defun magit-claude-edit ()
  "Ask Claude to change the code at point."
  (interactive)
  (magit-claude-run-action 'edit))

(defun magit-claude-explain ()
  "Ask Claude to explain the change at point."
  (interactive)
  (magit-claude-run-action 'explain))

(defun magit-claude-review ()
  "Ask Claude to review the change at point."
  (interactive)
  (magit-claude-run-action 'review))

;; --- Menu and bindings ------------------------------------------------------

(defconst magit-claude-scope-names
  '((region . "région") (hunk . "hunk") (hunks . "hunks")
    (file . "fichier") (files . "fichiers"))
  "Names shown in the menu for the scopes of `magit-diff-scope'.")

(defun magit-claude-scope-description ()
  "Return what the menu would send, as shown in its heading.

:return string: such as \"Claude : hunk src/app.py L10-14\""
  (condition-case nil
      (let* ((selections (magit-claude-selections-at-point))
             (first-selection (car selections))
             (start-line (magit-claude-selection-start-line first-selection))
             (end-line (magit-claude-selection-end-line first-selection))
             (scope (alist-get (magit-diff-scope) magit-claude-scope-names)))
        (string-join
         (delq nil
               (list "Claude :"
                     scope
                     (magit-claude-selection-file first-selection)
                     (cond ((null start-line) nil)
                           ((eql start-line end-line) (format "L%d" start-line))
                           (t (format "L%d-%d" start-line end-line)))
                     (and (cdr selections) (format "+%d" (length (cdr selections))))))
         " "))
    (user-error "Claude : aucun code au point")))

(defun magit-claude--menu-heading ()
  "Return the heading of the menu, computed in the buffer it was opened from.

:return string: the heading"
  (with-current-buffer (or transient--original-buffer (current-buffer))
    (magit-claude-scope-description)))

(transient-define-prefix magit-claude ()
  "Send the code at point in a magit buffer to Claude Code."
  [:description magit-claude--menu-heading
   ("i" "Interroger" magit-claude-ask)
   ("m" "Modifier" magit-claude-edit)
   ("e" "Expliquer" magit-claude-explain)
   ("r" "Relire" magit-claude-review)
   ("g" "Menu général" claude-code-ide-menu)])

;; F2 opens the general claude-code-ide menu everywhere else (conf-claude.el);
;; in magit the code at point is what matters, the general menu stays one key
;; away under `g'.
(keymap-set magit-mode-map "<f2>" #'magit-claude)

;; `.' is free in `magit-dispatch', forge only inserts `N'.
(unless (ignore-errors (transient-get-suffix 'magit-dispatch "."))
  (transient-append-suffix 'magit-dispatch "!" '("." "Claude" magit-claude)))

(provide 'conf-magit-claude)

;;; conf-magit-claude.el ends here
