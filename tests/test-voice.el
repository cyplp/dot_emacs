;;; test-voice.el --- Voice dictation tests -*- lexical-binding: t -*-

;;; Commentary:

;; Run from the root of the repository:
;;
;;   emacs -Q --batch -l ert -l tests/test-voice.el \
;;         -f ert-run-tests-batch-and-exit
;;
;; The recorder and whisper are replaced by fake shell scripts through their
;; customizable program names: the processes, sentinels and timers really
;; run, only the microphone and the model are out of the loop.
;;
;; The magit commands (commit, push) are not covered: magit is absent under
;; `emacs -Q', and checking that a confirmation precedes the push would mean
;; substituting `y-or-n-p'.  They are checked by hand.

;;; Code:

(require 'ert)

(add-to-list 'load-path
             (file-name-directory
              (directory-file-name
               (file-name-directory (or load-file-name buffer-file-name)))))
(require 'conf-voice)
(require 'org)

;; Special here too: under lexical binding, the `let' of the tests would
;; otherwise bind them lexically, invisible to the module.
(defvar org-journal-dir)
(defvar org-journal-file-format)
(defvar org-journal-date-prefix)
(defvar org-journal-date-format)

;;; Helpers

(defconst voice-test--time (encode-time '(0 0 10 17 12 2026 nil nil t))
  "Fixed date of the journal tests, 2026-12-17.")

(defmacro voice-test--with-directory (directory &rest body)
  "Run BODY with DIRECTORY bound to a new temporary directory, then delete it."
  (declare (indent 1))
  `(let ((,directory (file-name-as-directory (make-temp-file "voice-test-" t))))
     (unwind-protect (progn ,@body)
       (delete-directory ,directory t))))

(defmacro voice-test--with-journal (directory &rest body)
  "Run BODY with org-journal settings pointing to the temporary DIRECTORY."
  (declare (indent 1))
  `(voice-test--with-directory ,directory
     (let ((org-journal-dir ,directory)
           (org-journal-file-format "%Y-%m-%d.org")
           (org-journal-date-prefix "#+TITLE: ")
           (org-journal-date-format "%Y-%m-%d"))
       ,@body)))

(defun voice-test--journal-content (directory)
  "Return the saved content of the 2026-12-17 journal in DIRECTORY.
The visiting buffer is killed so that the next test starts afresh."
  (let ((file (expand-file-name "2026-12-17.org" directory)))
    (when-let ((buffer (get-file-buffer file)))
      (kill-buffer buffer))
    (with-temp-buffer
      (insert-file-contents file)
      (buffer-string))))

(defun voice-test--write-script (directory name body)
  "Write the executable shell script NAME in DIRECTORY with BODY."
  (let ((script (expand-file-name name directory)))
    (with-temp-file script
      (insert "#!/bin/sh\n" body "\n"))
    (set-file-modes script #o755)
    script))

(defun voice-test--wait-until-idle ()
  "Process events until the dictation is back to `idle' and dispatched.
The dispatch runs from a timer after the state is reset, hence the
extra round."
  (with-timeout (10 (error "Dictation still %s" voice--state))
    (while (not (eq voice--state 'idle))
      (accept-process-output nil 0.05)))
  (accept-process-output nil 0.1))

(defmacro voice-test--with-fake-programs (directory whisper-body &rest body)
  "Run BODY with fake recorder and whisper scripts in DIRECTORY.
WHISPER-BODY is the shell code of the fake whisper."
  (declare (indent 2))
  `(voice-test--with-directory ,directory
     (let ((voice-record-program
            (voice-test--write-script
             ,directory "record"
             "trap 'exit 0' INT\nwhile :; do sleep 0.05; done"))
           (voice-record-arguments nil)
           (voice-whisper-program
            (voice-test--write-script ,directory "whisper" ,whisper-body))
           (voice-whisper-model (make-temp-file "voice-model-"))
           (voice-vad-model nil))
       (unwind-protect (progn ,@body)
         (delete-file voice-whisper-model)
         (when (process-live-p voice--recorder)
           (delete-process voice--recorder))
         (voice--reset)))))

(defun voice-test--dictate (buffer)
  "Record then stop in BUFFER, and wait for the dispatch."
  (with-current-buffer buffer
    (voice-dictate)
    (should (eq voice--state 'recording))
    (voice-dictate)
    (should (eq voice--state 'transcribing)))
  (voice-test--wait-until-idle))

;;; Transcript cleaning

(ert-deftest voice-test-clean-transcript-joins-segments ()
  "Whisper segments become one line, without markers or padding."
  (should (equal (voice-clean-transcript
                  " Bonjour à tous.\n [BLANK_AUDIO]\n Ça va ?\n")
                 "Bonjour à tous. Ça va ?")))

(ert-deftest voice-test-clean-transcript-of-silence-is-empty ()
  "A transcript made of markers only is empty."
  (should (equal (voice-clean-transcript " [BLANK_AUDIO]\n") "")))

;;; Segments and paragraphs

(ert-deftest voice-test-parse-segments-reads-timestamps ()
  "Timestamps are converted to seconds, markers dropped."
  (should (equal (voice-parse-segments
                  (concat "[00:00:00.320 --> 00:00:04.500]   Première phrase.\n"
                          "[00:01:02.000 --> 00:01:03.250]   [BLANK_AUDIO]\n"))
                 (list (voice-segment-create :start 0.32 :end 4.5
                                             :text "Première phrase.")))))

(ert-deftest voice-test-short-pause-keeps-paragraph ()
  "Segments separated by a short pause form one paragraph."
  (should (equal (voice-clean-transcript
                  (concat "[00:00:00.000 --> 00:00:02.000]  Une phrase.\n"
                          "[00:00:02.500 --> 00:00:04.000]  Une autre.\n"))
                 "Une phrase. Une autre.")))

(ert-deftest voice-test-long-pause-starts-paragraph ()
  "A pause of `voice-paragraph-pause' starts a new paragraph."
  (should (equal (voice-clean-transcript
                  (concat "[00:00:00.000 --> 00:00:02.000]  Une phrase.\n"
                          "[00:00:04.000 --> 00:00:05.000]  Un autre sujet.\n"))
                 "Une phrase.\n\nUn autre sujet.")))

(ert-deftest voice-test-spoken-paragraph-starts-paragraph ()
  "\"Nouveau paragraphe\" and \"new paragraph\" become paragraph breaks."
  (should (equal (voice-clean-transcript
                  (concat " Une phrase. Nouveau paragraphe. Un autre sujet."
                          " New paragraph, the end."))
                 "Une phrase.\n\nUn autre sujet.\n\nthe end.")))

;;; Routing

(ert-deftest voice-test-route-french-todo ()
  "AC4: a dictated French TODO keeps the case of its text."
  (should (equal (voice-route "Ajoute un TODO, appeler Paul.")
                 (voice-command-match-create
                  :function 'voice-add-journal-todo
                  :argument "appeler Paul"))))

(ert-deftest voice-test-route-todo-without-verb ()
  "A TODO dictated without verb, as whisper writes it, is a command."
  (should (equal (mapcar (lambda (utterance)
                           (voice-command-match-argument (voice-route utterance)))
                         '("TODO, appeler Paul." "Todo: appeler Paul"
                           "To do. Appeler Paul." "to-do appeler Paul"
                           "À faire, appeler Paul." "A faire : appeler Paul"
                           "Toudou, appeler Paul." "Créer un toudou appeler Paul"
                           "Tout doux, appeler Paul."))
                 '("appeler Paul" "appeler Paul" "Appeler Paul" "appeler Paul"
                   "appeler Paul" "appeler Paul" "appeler Paul" "appeler Paul"
                   "appeler Paul"))))

(ert-deftest voice-test-route-todo-word-alone-is-text ()
  "The word TODO alone has no task to add: it is plain dictation."
  (should-not (voice-route "TODO.")))

(ert-deftest voice-test-route-create-todo ()
  "\"Créer un TODO\" and its whisper spellings add a TODO."
  (should (equal (mapcar (lambda (utterance)
                           (voice-command-match-argument (voice-route utterance)))
                         '("Créer un TODO, appeler Paul." "Crée un TODO appeler Paul"
                           "Créé un to-do : appeler Paul" "Create a todo call Paul"))
                 '("appeler Paul" "appeler Paul" "appeler Paul" "call Paul"))))

(ert-deftest voice-test-route-english-todo ()
  "AC5: a dictated English TODO."
  (should (equal (voice-route "Add a todo review the MR")
                 (voice-command-match-create
                  :function 'voice-add-journal-todo
                  :argument "review the MR"))))

(ert-deftest voice-test-route-spec-with-name ()
  "AC8: the name of the spec is the argument."
  (should (equal (voice-route "Ouvre la spec magit claude actions.")
                 (voice-command-match-create
                  :function 'voice-open-spec
                  :argument "magit claude actions"))))

(ert-deftest voice-test-route-spec-without-name ()
  "AC9: a spec without name has an empty argument."
  (should (equal (voice-route "Open spec.")
                 (voice-command-match-create
                  :function 'voice-open-spec :argument ""))))

(ert-deftest voice-test-route-single-word-commands ()
  "AC11, AC14: commit, push and undo, whatever their punctuation."
  (should (equal (mapcar (lambda (text)
                           (voice-command-match-function (voice-route text)))
                         '("Commit." "Fais un commit." "push" "Pousse !"
                           "Annule." "Annuler." "Undo"))
                 '(voice-open-magit voice-open-magit voice-push voice-push
                   voice-undo voice-undo voice-undo))))

(ert-deftest voice-test-route-ignores-keyword-inside-sentence ()
  "AC16: a command word inside a sentence is plain dictation."
  (should-not (voice-route "Il faut faire un commit avant de partir."))
  (should-not (voice-route "Commit and push the branch.")))

(ert-deftest voice-test-route-uses-new-table-entry ()
  "AC22: an entry added to the table is recognized."
  (let ((voice-command-table
         (cons (cons (rx bos "sauve" eos) 'save-buffer) voice-command-table)))
    (should (equal (voice-route "Sauve.")
                   (voice-command-match-create
                    :function 'save-buffer :argument "")))))

;;; Journal

(ert-deftest voice-test-todo-goes-last-under-todos ()
  "AC4: the TODO is the last child of TODOS and the cookie is updated."
  (voice-test--with-journal directory
    (with-temp-file (expand-file-name "2026-12-17.org" directory)
      (insert "#+TITLE: 2026-12-17\n"
              "* TODOS [1/2]\n"
              "** DONE préparer présentation\n"
              "** TODO multi tenant\n"
              "*** TODO sous-tâche\n"
              "* Notes\n"
              "du texte\n"))
    (voice-add-journal-todo "appeler Paul" voice-test--time)
    (should (equal (voice-test--journal-content directory)
                   (concat "#+TITLE: 2026-12-17\n"
                           "* TODOS [1/3]\n"
                           "** DONE préparer présentation\n"
                           "** TODO multi tenant\n"
                           "*** TODO sous-tâche\n"
                           "** TODO appeler Paul\n"
                           "* Notes\n"
                           "du texte\n")))))

(ert-deftest voice-test-todo-creates-missing-journal ()
  "AC6: a missing journal is created with its header and TODOS."
  (voice-test--with-journal directory
    (voice-add-journal-todo "appeler Paul" voice-test--time)
    (should (equal (voice-test--journal-content directory)
                   (concat "#+TITLE: 2026-12-17\n"
                           "* TODOS\n"
                           "** TODO appeler Paul\n")))))

(ert-deftest voice-test-todo-creates-missing-heading ()
  "AC7: a journal without TODOS gets the heading at its end."
  (voice-test--with-journal directory
    (with-temp-file (expand-file-name "2026-12-17.org" directory)
      (insert "#+TITLE: 2026-12-17\n* Notes\ndu texte"))
    (voice-add-journal-todo "appeler Paul" voice-test--time)
    (should (equal (voice-test--journal-content directory)
                   (concat "#+TITLE: 2026-12-17\n"
                           "* Notes\n"
                           "du texte\n"
                           "* TODOS\n"
                           "** TODO appeler Paul\n")))))

(ert-deftest voice-test-todo-leaves-current-buffer ()
  "AC4: adding a TODO does not change the current buffer."
  (voice-test--with-journal directory
    (with-temp-buffer
      (let ((dictation-buffer (current-buffer)))
        (voice-add-journal-todo "appeler Paul" voice-test--time)
        (should (eq (current-buffer) dictation-buffer))))
    (voice-test--journal-content directory)))

(ert-deftest voice-test-empty-todo-is-refused ()
  "An empty TODO is a `user-error'."
  (should-error (voice-add-journal-todo "  ") :type 'user-error))

;;; Specs

(defun voice-test--make-specs (directory)
  "Create a docs/specs directory with three specs in DIRECTORY."
  (let ((specs (expand-file-name "docs/specs" directory)))
    (make-directory specs t)
    (dolist (name '("magit-claude-actions.md" "mcp-explorer.md"
                    "org-emphasis-on-selection.md"))
      (write-region "" nil (expand-file-name name specs)))
    specs))

(ert-deftest voice-test-spec-candidates-match-every-word ()
  "AC8: dictated words find the dashed file name."
  (voice-test--with-directory directory
    (let ((specs (voice-test--make-specs directory)))
      (should (equal (mapcar #'file-name-nondirectory
                             (voice-spec-candidates specs "Magit Claude actions"))
                     '("magit-claude-actions.md"))))))

(ert-deftest voice-test-spec-candidates-without-query-lists-all ()
  "AC9: no query lists every spec."
  (voice-test--with-directory directory
    (let ((specs (voice-test--make-specs directory)))
      (should (equal (mapcar #'file-name-nondirectory
                             (voice-spec-candidates specs ""))
                     '("magit-claude-actions.md" "mcp-explorer.md"
                       "org-emphasis-on-selection.md"))))))

(ert-deftest voice-test-open-spec-visits-single-match ()
  "AC8: a single matching spec is opened in the project."
  (voice-test--with-directory directory
    (voice-test--make-specs directory)
    (let ((default-directory directory))
      (call-process "git" nil nil nil "init" "--quiet")
      (with-temp-buffer
        (voice-open-spec "magit claude actions")
        (unwind-protect
            (should (equal (file-name-nondirectory buffer-file-name)
                           "magit-claude-actions.md"))
          (kill-buffer))))))

(ert-deftest voice-test-open-spec-outside-project-is-refused ()
  "AC10: no project, no spec."
  (voice-test--with-directory directory
    (let ((default-directory directory))
      (should-error (voice-open-spec "mcp") :type 'user-error))))

;;; Insertion and dispatch

(ert-deftest voice-test-dispatch-inserts-dictation-at-target ()
  "AC3: dictation is inserted at the target with a separating space."
  (with-temp-buffer
    (insert "Salut")
    (let ((target (point-marker)))
      (goto-char (point-min))
      (voice-dispatch "Bonjour à tous." target 'dictation)
      (should (equal (buffer-string) "Salut Bonjour à tous.")))))

(ert-deftest voice-test-dictation-never-runs-commands ()
  "A command word dictated with C-c v is inserted as text."
  (with-temp-buffer
    (voice-dispatch "Commit." (point-marker) 'dictation)
    (should (equal (buffer-string) "Commit."))))

(ert-deftest voice-test-unrecognized-command-inserts-nothing ()
  "A command that matches nothing inserts nothing."
  (with-temp-buffer
    (voice-dispatch "Bonjour à tous." (point-marker) 'command)
    (should (equal (buffer-string) ""))))

(ert-deftest voice-test-dispatch-empty-text-inserts-nothing ()
  "AC20: an empty transcript inserts nothing."
  (with-temp-buffer
    (voice-dispatch "" (point-marker) 'dictation)
    (should (equal (buffer-string) ""))))

(ert-deftest voice-test-dispatch-undo-reverts-last-dictation ()
  "AC14: \"annule\" undoes the last dictation of the target buffer."
  (with-temp-buffer
    (buffer-enable-undo)
    (insert "début")
    (undo-boundary)
    (voice-dispatch "Bonjour." (point-marker) 'dictation)
    (voice-dispatch "Annule." (point-marker) 'command)
    (should (equal (buffer-string) "début"))))

(ert-deftest voice-test-copy-command-copies-region ()
  "\"Copie\" puts the active region in the kill ring."
  (let ((kill-ring nil)
        (transient-mark-mode t))
    (with-temp-buffer
      (insert "un deux trois")
      (set-mark 4)
      (goto-char 8)
      (activate-mark)
      (voice-dispatch "Copie." (point-marker) 'command)
      (should (equal (current-kill 0) "deux"))
      (should-not (region-active-p)))))

(ert-deftest voice-test-copy-without-region-is-refused ()
  "\"Copy\" without selection is a `user-error'."
  (let ((transient-mark-mode t))
    (with-temp-buffer
      (should-error (voice-dispatch "Copy" (point-marker) 'command)
                    :type 'user-error))))

(ert-deftest voice-test-paste-command-yanks-at-target ()
  "\"Colle\" inserts the last kill where F1 was pressed."
  (let ((kill-ring nil))
    (kill-new "deux ")
    (with-temp-buffer
      (insert "un trois")
      (let ((target (copy-marker 4)))
        (goto-char (point-max))
        (voice-dispatch "Colle." target 'command)
        (should (equal (buffer-string) "un deux trois"))))))

(ert-deftest voice-test-read-only-target-goes-to-kill-ring ()
  "AC21: a read-only target sends the text to the kill ring."
  (let ((kill-ring nil))
    (with-temp-buffer
      (setq buffer-read-only t)
      (voice-insert-text "Bonjour." (point-marker))
      (should (equal (buffer-string) ""))
      (should (equal (current-kill 0) "Bonjour.")))))

(ert-deftest voice-test-killed-target-goes-to-kill-ring ()
  "AC21: a killed target sends the text to the kill ring."
  (let ((kill-ring nil)
        (target (with-temp-buffer (point-marker))))
    (voice-insert-text "Bonjour." target)
    (should (equal (current-kill 0) "Bonjour."))))

;;; Silence detection

(ert-deftest voice-test-pcm-level-of-zeros-is-silent ()
  "Pure zeros have the lowest level."
  (should (equal (voice-pcm-level (make-string 3200 0)) -100.0)))

(ert-deftest voice-test-pcm-level-of-full-scale ()
  "Samples at -32768 are at 0 dBFS."
  (should (equal (round (voice-pcm-level (apply #'unibyte-string
                                                (make-list 3200 128))))
                 0)))

(ert-deftest voice-test-pcm-level-reads-signed-samples ()
  "A quiet signal around zero, positive and negative, is low."
  (should (< (voice-pcm-level (unibyte-string 10 0 246 255)) -60)))

(ert-deftest voice-test-wav-data-offset ()
  "The samples start after the data chunk header, wherever it is."
  (should (equal (voice-wav-data-offset "RIFF0000WAVEfmt 0000data0000") 28))
  (should-not (voice-wav-data-offset "RIFF0000WAVE")))

(defun voice-test--listen (levels)
  "Feed LEVELS to a new listening and return the verdicts."
  (let ((listening (voice-listening-create)))
    (mapcar (lambda (level) (voice-listen-to-level listening level)) levels)))

(ert-deftest voice-test-silence-after-speech-finishes-command ()
  "Fifteen silent windows after speech end the command."
  (let ((voice-command-silence 1.5)
        (voice-silence-threshold -55.0))
    (should (equal (car (last (voice-test--listen
                               (append '(-30.0) (make-list 15 -75.0)))))
                   'finished))
    (should (equal (car (last (voice-test--listen
                               (append '(-30.0) (make-list 14 -75.0)))))
                   nil))))

(ert-deftest voice-test-speech-resets-silence ()
  "Speech in the middle of a pause restarts the silence count."
  (let ((voice-command-silence 1.5)
        (voice-silence-threshold -55.0))
    (should-not (memq 'finished
                      (voice-test--listen
                       (append '(-30.0) (make-list 10 -75.0)
                               '(-30.0) (make-list 10 -75.0)))))))

(ert-deftest voice-test-silence-before-speech-does-not-finish ()
  "Silence before speaking is waiting, abandoned only after the timeout."
  (let ((voice-command-silence 1.5)
        (voice-command-start-timeout 5.0)
        (voice-silence-threshold -55.0))
    (should-not (memq 'finished (voice-test--listen (make-list 20 -75.0))))
    (should (equal (car (last (voice-test--listen (make-list 50 -75.0))))
                   'abandoned))))

;;; Status display

(ert-deftest voice-test-level-bar-spans-speech-levels ()
  "Silence shows an empty bar, loud speech a full one."
  (should (equal (mapcar #'voice-level-bar '(-100.0 -40.0 -10.0))
                 '("▯▯▯▯▯" "▮▮▮▯▯" "▮▮▮▮▮"))))

(ert-deftest voice-test-status-line-of-dictation-without-text ()
  "Before any provisional text, the dictation shows how to end it."
  (should (equal (voice-status-line 'dictation 64.2 -100.0 nil 80)
                 "🎙 Dictée 1:04 ▯▯▯▯▯ (C-c v pour terminer)")))

(ert-deftest voice-test-status-line-of-command ()
  "A command shows how it ends, never provisional text."
  (should (equal (voice-status-line 'command 2.0 -100.0 "ignoré" 80)
                 "🎙 Commande 0:02 ▯▯▯▯▯ (F1 ou silence pour terminer)")))

(ert-deftest voice-test-status-line-keeps-end-of-long-text ()
  "A long provisional text is cut at its start, to the given width."
  (let ((line (voice-status-line 'dictation 3.0 -100.0
                                 (concat (make-string 100 ?a) " fin") 40)))
    (should (equal line "🎙 Dictée 0:03 ▯▯▯▯▯ │ …aaaaaaaaaaaaa fin"))
    (should (= (string-width line) 40))))

(ert-deftest voice-test-status-line-without-room-is-truncated ()
  "Too narrow for the hint, the line is cut instead of failing."
  (should (= (string-width (voice-status-line 'command 2.0 -100.0 nil 20)) 20)))

(ert-deftest voice-test-wav-header-describes-data ()
  "The snapshot header is 44 bytes and points at the samples."
  (let ((header (voice-wav-header 32000)))
    (should (= (length header) 44))
    (should (equal (voice-wav-data-offset header) 44))
    (should (equal (substring header 40 44) (unibyte-string 0 125 0 0)))))

;;; Whisper audio context

(ert-deftest voice-test-audio-context-follows-duration ()
  "Two seconds of audio need 100 positions plus the margin."
  (should (equal (voice-audio-context (* 2 16000 2)) 164)))

(ert-deftest voice-test-audio-context-is-capped ()
  "A long recording never exceeds the full 30 s window."
  (should (equal (voice-audio-context (* 60 16000 2)) 1500)))

(ert-deftest voice-test-whisper-arguments-enable-vad ()
  "The voice activity model is handed to whisper when configured."
  (let ((voice-vad-model "/models/vad.bin"))
    (should (equal (last (voice--whisper-arguments null-device) 3)
                   '("--vad" "--vad-model" "/models/vad.bin")))))

(ert-deftest voice-test-whisper-arguments-without-vad ()
  "Without voice activity model, whisper gets no VAD option."
  (let ((voice-vad-model nil))
    (should-not (member "--vad" (voice--whisper-arguments null-device)))))

(ert-deftest voice-test-missing-vad-model-refuses-to-record ()
  "A configured but missing VAD model is reported before any recording."
  (voice-test--with-fake-programs directory "echo ' Bonjour.'"
    (let ((voice-vad-model "/nonexistent/vad.bin"))
      (should-error (voice-dictate) :type 'user-error)
      (should (eq voice--state 'idle)))))

;;; Filling

(defconst voice-test--long-sentence
  (concat "Ceci est une longue phrase dictée qui dépasse largement la limite"
          " de quatre-vingts caractères par ligne.")
  "A dictated sentence longer than 80 columns.")

(ert-deftest voice-test-dictation-is-filled-to-80-columns ()
  "Dictated paragraphs are filled to `voice-fill-column'."
  (with-temp-buffer
    (text-mode)
    (voice-insert-text (concat voice-test--long-sentence "\n\nSuite.")
                       (point-marker))
    (should (equal (buffer-string)
                   (concat "Ceci est une longue phrase dictée qui dépasse"
                           " largement la limite de\n"
                           "quatre-vingts caractères par ligne.\n\n"
                           "Suite.")))
    (should (= (point) (point-max)))))

(ert-deftest voice-test-dictation-is-not-filled-in-code ()
  "In a programming mode the dictation is inserted as is."
  (with-temp-buffer
    (prog-mode)
    (voice-insert-text voice-test--long-sentence (point-marker))
    (should (equal (buffer-string) voice-test--long-sentence))))

(ert-deftest voice-test-command-spoken-over-two-paragraphs-is-routed ()
  "A command split by a pause is still recognized."
  (should (equal (voice-command-match-function
                  (voice-route "Ajoute un TODO.\n\nappeler Paul."))
                 'voice-add-journal-todo)))

;;; Recording and transcription, with fake programs

(ert-deftest voice-test-dictation-end-to-end ()
  "AC1, AC2, AC3: record, stop, transcribe, insert; the WAV is deleted."
  (voice-test--with-fake-programs directory "echo ' Bonjour à tous.'"
    (with-temp-buffer
      (voice-test--dictate (current-buffer))
      (should (equal (buffer-string) "Bonjour à tous."))
      (should (equal (directory-files temporary-file-directory nil
                                      (rx bos "voice-" (* any) ".wav" eos))
                     nil)))))

(ert-deftest voice-test-toggle-while-transcribing-is-ignored ()
  "AC17: no new recording while a transcription runs."
  (voice-test--with-fake-programs directory "sleep 0.5; echo ' Bonjour.'"
    (with-temp-buffer
      (voice-dictate)
      (voice-dictate)
      (voice-dictate)
      (should (eq voice--state 'transcribing))
      (voice-test--wait-until-idle)
      (should (equal (buffer-string) "Bonjour.")))))

(ert-deftest voice-test-whisper-failure-resets-state ()
  "AC19: a failing whisper leaves nothing inserted and the state idle."
  (voice-test--with-fake-programs directory "echo 'model broken' >&2; exit 3"
    (with-temp-buffer
      (voice-test--dictate (current-buffer))
      (should (equal (buffer-string) ""))
      (should (eq voice--state 'idle)))))

(ert-deftest voice-test-missing-whisper-refuses-to-record ()
  "AC18: a missing whisper is reported before any recording."
  (let ((voice-whisper-program "/nonexistent/whisper-cli"))
    (should-error (voice-dictate) :type 'user-error)
    (should (eq voice--state 'idle))))

(ert-deftest voice-test-dictation-key-ignores-running-command ()
  "C-c v does not end a command: each key ends its own recording."
  (voice-test--with-fake-programs directory "echo ' Annule.'"
    (with-temp-buffer
      (voice-command)
      (voice-dictate)
      (should (equal (list voice--state voice--mode) '(recording command)))
      (voice-cancel)
      (voice-test--wait-until-idle))))

(ert-deftest voice-test-command-ends-on-f1 ()
  "F1 again ends the command, which then runs."
  (voice-test--with-fake-programs directory "echo ' Annule.'"
    (with-temp-buffer
      (buffer-enable-undo)
      (insert "début")
      (undo-boundary)
      (voice-command)
      (should (equal (list voice--state voice--mode) '(recording command)))
      (voice-command)
      (voice-test--wait-until-idle)
      (should (equal (buffer-string) "")))))

(defconst voice-test--speech-then-silence-recorder
  (concat "printf 'RIFF0000WAVEdata0000' > \"$1\"\n"
          "head -c 16000 /dev/urandom >> \"$1\"\n"
          "trap 'exit 0' INT\n"
          "while :; do head -c 3200 /dev/zero >> \"$1\"; sleep 0.1; done")
  "Fake recorder: half a second of loud noise, then silence, until SIGINT.")

(defconst voice-test--silence-recorder
  (concat "printf 'RIFF0000WAVEdata0000' > \"$1\"\n"
          "trap 'exit 0' INT\n"
          "while :; do head -c 3200 /dev/zero >> \"$1\"; sleep 0.1; done")
  "Fake recorder: silence only, until SIGINT.")

(ert-deftest voice-test-command-ends-on-silence ()
  "After speech, a silence of `voice-command-silence' ends the command."
  (voice-test--with-fake-programs directory "echo ' Annule.'"
    (let ((voice-record-program
           (voice-test--write-script directory "speak"
                                     voice-test--speech-then-silence-recorder))
          (voice-command-silence 0.5))
      (with-temp-buffer
        (buffer-enable-undo)
        (insert "début")
        (undo-boundary)
        (voice-command)
        (voice-test--wait-until-idle)
        (should (equal (buffer-string) ""))))))

(ert-deftest voice-test-command-without-speech-is-abandoned ()
  "No speech within `voice-command-start-timeout': nothing runs."
  (voice-test--with-fake-programs directory "echo ' Annule.'"
    (let ((voice-record-program
           (voice-test--write-script directory "mute"
                                     voice-test--silence-recorder))
          (voice-command-start-timeout 0.5))
      (with-temp-buffer
        (buffer-enable-undo)
        (insert "début")
        (undo-boundary)
        (voice-command)
        (voice-test--wait-until-idle)
        (should (equal (buffer-string) "début"))))))

(defconst voice-test--speech-recorder
  (concat "printf 'RIFF0000WAVEdata0000' > \"$1\"\n"
          "trap 'exit 0' INT\n"
          "while :; do head -c 3200 /dev/urandom >> \"$1\"; sleep 0.1; done")
  "Fake recorder: loud noise, until SIGINT.")

(ert-deftest voice-test-dictation-shows-provisional-text ()
  "During a dictation, the transcript so far becomes the provisional text,
which the final transcription replaces."
  (voice-test--with-fake-programs directory "echo ' Bonjour à tous.'"
    (let ((voice-record-program
           (voice-test--write-script directory "speak"
                                     voice-test--speech-recorder))
          (voice-partial-interval 0.3))
      (with-temp-buffer
        (voice-dictate)
        (with-timeout (5 (error "No provisional text"))
          (while (not voice--partial-text)
            (accept-process-output nil 0.05)))
        (should (equal voice--partial-text "Bonjour à tous."))
        (should (string-prefix-p "voice-partial-"
                                 (file-name-nondirectory voice--partial-file)))
        (voice-dictate)
        (voice-test--wait-until-idle)
        (should (equal (buffer-string) "Bonjour à tous."))
        (should-not voice--partial-text)
        (should-not (directory-files temporary-file-directory nil
                                     (rx bos "voice-partial-")))))))

(defun voice-test--preview-text ()
  "Return the provisional text displayed in the buffer, or nil."
  (and voice--preview-overlay
       (substring-no-properties
        (overlay-get voice--preview-overlay 'after-string))))

(ert-deftest voice-test-preview-follows-point-without-editing ()
  "The provisional text is displayed at point, the buffer being untouched."
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (insert "Salut")
      (set-buffer-modified-p nil)
      (let ((voice--partial-text "Bonjour à tous."))
        (unwind-protect
            (progn
              (voice--refresh-preview)
              (should (equal (voice-test--preview-text) " Bonjour à tous. "))
              (goto-char (point-min))
              (voice--refresh-preview)
              (should (equal (list (overlay-start voice--preview-overlay)
                                   (buffer-string)
                                   (buffer-modified-p)
                                   (voice--echo-area-partial))
                             '(1 "Salut" nil nil))))
          (voice--delete-preview))))))

(ert-deftest voice-test-preview-in-read-only-buffer-uses-echo-area ()
  "Where nothing can be inserted, the text stays in the echo area."
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (setq buffer-read-only t)
      (let ((voice--partial-text "Un.\n\nDeux."))
        (voice--refresh-preview)
        (should-not voice--preview-overlay)
        (should (equal (voice--echo-area-partial) "Un. Deux."))))))

(ert-deftest voice-test-preview-is-laid-out-like-final-text ()
  "The provisional text breaks its lines where the final one will."
  (with-temp-buffer
    (text-mode)
    (insert "Un début de ligne")
    (let ((preview (voice-preview-string voice-test--long-sentence 10))
          (before (buffer-string)))
      (voice-insert-text voice-test--long-sentence (point-marker))
      (should (equal (concat before preview) (buffer-string))))))

(ert-deftest voice-test-long-preview-keeps-last-lines ()
  "A preview too tall for the window keeps what was just said."
  (with-temp-buffer
    (should (equal (voice-preview-string "Un.\n\nDeux.\n\nTrois." 3)
                   "…\nDeux.\n\nTrois."))))

(ert-deftest voice-test-preview-lasts-until-final-text ()
  "The preview stays during the final transcription, then disappears."
  (voice-test--with-fake-programs directory "sleep 0.2; echo ' Bonjour.'"
    (let ((voice-record-program
           (voice-test--write-script directory "speak"
                                     voice-test--speech-recorder))
          (voice-partial-interval 0.3))
      (save-window-excursion
        (with-temp-buffer
          (switch-to-buffer (current-buffer))
          (voice-dictate)
          (with-timeout (5 (error "No preview"))
            (while (not voice--preview-overlay)
              (accept-process-output nil 0.05)))
          (voice-dictate)
          (should (equal (voice-test--preview-text) "Bonjour. "))
          (should (equal (buffer-string) ""))
          (voice-test--wait-until-idle)
          (should-not voice--preview-overlay)
          (should (equal (buffer-string) "Bonjour.")))))))

(ert-deftest voice-test-cancel-throws-recording-away ()
  "Cancelling a recording returns to idle without transcribing."
  (voice-test--with-fake-programs directory "echo ' Bonjour.'"
    (with-temp-buffer
      (voice-dictate)
      (voice-cancel)
      (voice-test--wait-until-idle)
      (should (equal (buffer-string) "")))))

(provide 'test-voice)

;;; test-voice.el ends here
