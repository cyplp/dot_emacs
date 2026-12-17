;;; conf-voice.el --- Push-to-talk dictation and voice commands -*- lexical-binding: t -*-

;;; Commentary:

;; `C-c v' starts recording the microphone, `C-c v' again stops it.  The
;; utterance is transcribed locally by whisper.cpp, then either recognized as
;; a command of `voice-command-table' (add a TODO to today's journal, open a
;; spec, open magit, push, undo) or inserted as text at point.
;;
;; Nothing leaves the machine: `pw-record' records, `whisper-cli' transcribes.
;; Both programs are customizable, which is also how the tests replace them
;; with fake scripts.
;;
;; Specification: docs/specs/voice-commands.md

;;; Code:

(require 'cl-lib)
(require 'rx)
(require 'seq)
(require 'subr-x)

;; Declared special so that a `let' in the tests binds them dynamically, and
;; so that the byte-compiler knows them before org-journal is loaded.
(defvar org-journal-dir)
(defvar org-journal-file-format)
(defvar org-journal-date-prefix)
(defvar org-journal-date-format)

(declare-function org-end-of-subtree "org" (&optional invisible-ok to-heading))
(declare-function org-update-statistics-cookies "org" (all))
(declare-function project-root "project" (project))
(declare-function magit-toplevel "magit-git" (&optional directory))
(declare-function magit-get-current-branch "magit-git" ())
(declare-function magit-get-push-remote "magit-git" (&optional branch))
(declare-function magit-push-current-to-pushremote "magit-push" (args))
(declare-function magit-status-setup-buffer "magit-status" (&optional directory))

;; --- Customization ----------------------------------------------------------

(defgroup voice nil
  "Push-to-talk dictation and voice commands."
  :group 'convenience)

(defcustom voice-record-program "pw-record"
  "Program recording the microphone into the WAV file given as last argument.
It must stop and finalize the file on SIGINT."
  :type 'string)

(defcustom voice-record-arguments '("--rate" "16000" "--channels" "1")
  "Arguments of `voice-record-program', before the output file.
Whisper works on 16 kHz mono: recording in that format spares a resampling."
  :type '(repeat string))

(defcustom voice-whisper-program
  (expand-file-name "~/.local/src/whisper.cpp/build/bin/whisper-cli")
  "The whisper.cpp command line program."
  :type 'file)

(defcustom voice-whisper-model
  (expand-file-name "~/.local/share/whisper/ggml-large-v3-turbo-q5_0.bin")
  "The ggml model used by `voice-whisper-program'.
A multilingual model is required: the dictation mixes French and English.
large-v3-turbo assumes whisper.cpp built with Vulkan: on the GPU it
transcribes a short command in about 1.4 s, on CPU it takes ten times
longer and ggml-small-q5_1.bin is the better choice."
  :type 'file)

(defcustom voice-vad-model
  (expand-file-name "~/.local/share/whisper/ggml-silero-v6.2.0.bin")
  "Silero voice activity model given to whisper, or nil to do without.
Whisper invents text on silence (\"Gracias por ver el video.\"): the
voice activity detection hands it only the parts where someone speaks."
  :type '(choice (const :tag "Sans détection de voix" nil) file))

(defcustom voice-whisper-threads 8
  "Threads given to whisper.
Beyond the number of physical cores, hyper-threads slow whisper down."
  :type 'integer)

(defcustom voice-language "auto"
  "Language given to whisper: \"auto\", \"fr\" or \"en\".
Detection is unreliable on utterances of two or three words; forcing a
language is the fix when short commands are misheard."
  :type '(choice (const "auto") (const "fr") (const "en") string))

(defcustom voice-initial-prompt
  "TODO, commit, push, spec, magit, org-mode, Emacs."
  "Text given to whisper as previous context, to bias its vocabulary.
Without it, technical words come out as their closest common word."
  :type 'string)

(defcustom voice-fill-column 80
  "Width of the lines of dictated text.
Dictated text is filled to this column, outside programming modes where
filling would break the code."
  :type 'integer)

(defcustom voice-paragraph-pause 1.5
  "Pause, in seconds, after which the dictation starts a new paragraph."
  :type 'number)

(defcustom voice-command-table
  `((,(rx bos (? (or (seq (or (seq "ajoute" (? "r"))
                              ;; Whisper hesitates between crée, créé, créer.
                              (seq "cr" (any "eé") (or "e" "é" "er")))
                          (? (+ space) (or "un" "une")))
                     (seq (or "add" "create") (? (+ space) (or "a" "an"))))
                 (+ space))
          (or "todo" "to do" "to-do" "à faire" "a faire")
          ;; French typography puts a space before the colon.
          (? (* space) (any ",:.")) (+ space) (group (+ anything)) eos)
     . voice-add-journal-todo)
    (,(rx bos (or (seq "ouvr" (or "e" "ir") (? (+ space) (or "la" "une")))
                  (seq "open" (? (+ space) (or "the" "a"))))
          (+ space) "sp" (or "e" "é") "c"
          (? (or "s" "ification" "ifications"))
          (? (? (any ",:")) (+ space) (group (+ anything))) eos)
     . voice-open-spec)
    (,(rx bos (? (or "fais un" "make a") (+ space))
          (or "commit" "commite" "committe") eos)
     . voice-open-magit)
    (,(rx bos (or "push" "pousse") eos) . voice-push)
    (,(rx bos (or "annule" "annuler" "undo") eos) . voice-undo))
  "Voice commands, as a list of (REGEXP . FUNCTION).
REGEXP is matched, case ignored, against the whole utterance once its
final punctuation is removed; the first entry that matches wins.
FUNCTION receives the text of group 1, or the empty string when the
group is absent or did not match, and runs with the buffer that was
current when the recording stopped."
  :type '(alist :key-type regexp :value-type function))

;; --- Text cleaning and routing ----------------------------------------------

(defconst voice--whisper-marker-regexp
  (rx (or (seq "[" (+ (any upper "_" " ")) "]")
          (seq "(" (+ (any alpha " ")) ")" eos)))
  "Non-speech markers whisper emits, such as [BLANK_AUDIO] or (music).")

(defconst voice--segment-regexp
  (rx bol (* space)
      "[" (group (+ (any digit ":."))) " --> " (group (+ (any digit ":."))) "]"
      (group (* nonl)))
  "A whisper output line: [00:00:00.320 --> 00:00:10.370] text.")

(defconst voice--spoken-paragraph-regexp
  (rx (* (any space ","))
      (or "nouveau paragraphe" "new paragraph")
      (* (any space ".,;:!?")))
  "Words dictated to start a new paragraph, with their punctuation.
The final point of the sentence before them belongs to that sentence.")

(cl-defstruct (voice-segment (:constructor voice-segment-create))
  "A piece of speech transcribed by whisper.
START and END are in seconds from the start of the recording, nil when
whisper printed no timestamp."
  start
  end
  text)

(defun voice--timestamp-seconds (timestamp)
  "Return the seconds of the whisper TIMESTAMP hh:mm:ss.mmm."
  (seq-reduce (lambda (total part) (+ (* total 60) (string-to-number part)))
              (split-string timestamp ":")
              0))

(defun voice--clean-segment-text (text)
  "Return TEXT without whisper markers nor extra whitespace."
  (string-trim
   (replace-regexp-in-string
    "[ \t\r]+" " "
    (replace-regexp-in-string voice--whisper-marker-regexp "" text))))

(defun voice-parse-segments (output)
  "Return the `voice-segment's of the whisper OUTPUT, empty ones left out.
A line without timestamp becomes a segment without times."
  (seq-keep
   (lambda (line)
     ;; Every group is extracted before any conversion: converting and
     ;; cleaning run regexps that overwrite the match data.
     (let* ((is-timed (string-match voice--segment-regexp line))
            (groups (and is-timed (list (match-string 1 line)
                                        (match-string 2 line)
                                        (match-string 3 line))))
            (start (and is-timed (voice--timestamp-seconds (nth 0 groups))))
            (end (and is-timed (voice--timestamp-seconds (nth 1 groups))))
            (text (voice--clean-segment-text
                   (if is-timed (nth 2 groups) line))))
       (unless (string-empty-p text)
         (voice-segment-create :start start :end end :text text))))
   (split-string output "\n")))

(defun voice--is-paragraph-pause (previous next)
  "Return non-nil when the silence between PREVIOUS and NEXT ends a paragraph."
  (and (voice-segment-end previous)
       (voice-segment-start next)
       (>= (- (voice-segment-start next) (voice-segment-end previous))
           voice-paragraph-pause)))

(defun voice-clean-transcript (output)
  "Return the dictated text of the whisper OUTPUT, as paragraphs.
Paragraphs are separated by an empty line.  A new paragraph starts after
a pause of `voice-paragraph-pause' seconds, or where \"nouveau
paragraphe\" / \"new paragraph\" was said.  The result is empty when
nothing was said."
  (let* ((segments (voice-parse-segments output))
         (joined
          (string-join
           (cl-loop for previous = nil then segment
                    for segment in segments
                    collect (concat (cond ((null previous) "")
                                          ((voice--is-paragraph-pause
                                            previous segment)
                                           "\n\n")
                                          (t " "))
                                    (voice-segment-text segment)))))
         (case-fold-search t)
         (paragraphs (split-string
                      (replace-regexp-in-string
                       voice--spoken-paragraph-regexp "\n\n" joined)
                      "\n\n+" t "[ \t\n]+")))
    (string-join paragraphs "\n\n")))

(defun voice-normalize-utterance (text)
  "Return TEXT ready to be matched against `voice-command-table'.
Whisper ends sentences with punctuation (\"Commit.\"), which would defeat
anchored patterns.  The case is kept: commands match case ignored, and
the argument of a command keeps the case it was dictated with."
  (string-trim-right (string-trim (replace-regexp-in-string "[ \t\n]+" " " text))
                     (rx (+ (any ".,;:!?…" space)))))

(cl-defstruct (voice-command-match (:constructor voice-command-match-create))
  "A voice command recognized in an utterance.
FUNCTION is the command to call, ARGUMENT the captured text, possibly
empty."
  function
  argument)

(defun voice-route (text)
  "Return the `voice-command-match' recognized in TEXT, or nil.
nil means TEXT is plain dictation."
  (let ((utterance (voice-normalize-utterance text))
        (case-fold-search t))
    (cl-loop for (pattern . command) in voice-command-table
             when (string-match pattern utterance)
             return (voice-command-match-create
                     :function command
                     :argument (string-trim
                                (or (match-string 1 utterance) ""))))))

;; --- Commands: journal ------------------------------------------------------

(defconst voice--todos-heading-regexp
  (rx bol "*" (+ blank) "TODOS"
      (? (+ blank) "[" (* (any digit "/%")) "]") (* blank) eol)
  "The level 1 heading of the journal that holds the day's tasks.
The statistics cookie, [1/17], is part of the line and must not stop
the match.")

(defun voice--ensure-org-journal-settings ()
  "Load org-journal unless its settings are already known.
The use-package :custom values are set at startup, before the package
itself is loaded; the tests bind them directly."
  (unless (boundp 'org-journal-dir)
    (require 'org-journal)))

(defun voice-journal-file (&optional time)
  "Return the journal file of the day of TIME, today by default."
  (voice--ensure-org-journal-settings)
  (expand-file-name (format-time-string org-journal-file-format time)
                    org-journal-dir))

(defun voice--insert-journal-header (time)
  "Insert the header org-journal writes at the top of a new day file.
TIME gives the date of the title."
  (insert org-journal-date-prefix
          (format-time-string org-journal-date-format time)
          "\n"))

(defun voice--goto-todos-end ()
  "Move point after the last child of the TODOS heading.
The heading is created at the end of the buffer when missing."
  (goto-char (point-min))
  (if (re-search-forward voice--todos-heading-regexp nil t)
      (org-end-of-subtree t t)
    (goto-char (point-max))
    (unless (bolp) (insert "\n"))
    (insert "* TODOS\n"))
  (unless (bolp) (insert "\n")))

(defun voice-add-journal-todo (text &optional time)
  "Add TEXT as the last TODO under the TODOS heading of the day's journal.
TIME selects the journal, today by default.  The journal is saved but
not displayed: the dictation goes on where it was."
  (interactive "sTODO : ")
  (when (string-empty-p (string-trim text))
    (user-error "TODO vide, rien n'est ajouté"))
  (require 'org)
  (let ((file (voice-journal-file time)))
    (with-current-buffer (find-file-noselect file)
      (save-excursion
        (when (= (buffer-size) 0)
          (voice--insert-journal-header time))
        (voice--goto-todos-end)
        (insert "** TODO " (string-trim text) "\n")
        (org-update-statistics-cookies t))
      (save-buffer))
    (message "TODO ajouté au journal : %s" (string-trim text))))

;; --- Commands: specs --------------------------------------------------------

(defun voice--spec-words (text)
  "Return the lowercase words of TEXT, a spec file name or a dictated name.
Dashes and underscores separate words: \"magit claude actions\" must
find magit-claude-actions.md."
  (split-string (downcase (file-name-sans-extension text)) "[-_ \t]+" t))

(defun voice-spec-candidates (specs-directory query)
  "Return the specs of SPECS-DIRECTORY whose name contains every word of QUERY.
Every spec is returned when QUERY is empty.  The paths are absolute."
  (let ((query-words (voice--spec-words query))
        (specs (directory-files specs-directory t (rx ".md" eos))))
    (seq-filter
     (lambda (spec)
       (let ((name (string-join (voice--spec-words (file-name-nondirectory spec))
                                " ")))
         (seq-every-p (lambda (word) (string-search word name)) query-words)))
     specs)))

(defun voice--specs-directory ()
  "Return the docs/specs directory of the current project."
  (let* ((project (or (project-current)
                      (user-error "Pas de projet pour ce buffer")))
         (directory (expand-file-name "docs/specs" (project-root project))))
    (unless (file-directory-p directory)
      (user-error "Pas de docs/specs dans %s" (project-root project)))
    directory))

(defun voice-open-spec (query)
  "Open the spec of the current project whose name matches QUERY.
When several specs match, or none, the choice is left to the user among
the matching ones, or among all of them."
  (interactive "sSpec : ")
  (let* ((directory (voice--specs-directory))
         (matching (voice-spec-candidates directory query))
         (choices (or matching (voice-spec-candidates directory ""))))
    (find-file
     (if (= (length matching) 1)
         (car matching)
       (expand-file-name
        (completing-read "Spec : " (mapcar #'file-name-nondirectory choices)
                         nil t)
        directory)))))

;; --- Commands: git and editing ----------------------------------------------

(defun voice--repository-root ()
  "Return the root of the git repository of the current buffer."
  (require 'magit)
  (or (magit-toplevel)
      (user-error "Pas de dépôt git pour ce buffer")))

(defun voice-open-magit (&optional _argument)
  "Open the magit status of the current repository, to commit from it."
  (interactive)
  (magit-status-setup-buffer (voice--repository-root)))

(defun voice-push (&optional _argument)
  "Push the current branch to its push remote, after confirmation.
The confirmation is not optional: the push leaves the machine, and it
was triggered by a transcription that may have misheard."
  (interactive)
  (let ((default-directory (voice--repository-root))
        (branch (magit-get-current-branch)))
    (unless branch
      (user-error "Pas de branche courante"))
    (when (y-or-n-p (format "Pousser %s vers %s ? "
                            branch
                            (or (magit-get-push-remote branch) "?")))
      (magit-push-current-to-pushremote nil))))

(defun voice-undo (&optional _argument)
  "Undo the last change of the current buffer.
The usual fix for a dictation that was misheard."
  (interactive)
  (undo))

;; --- Recording and transcription --------------------------------------------

(defvar voice--state 'idle
  "Where the dictation stands: `idle', `recording' or `transcribing'.")

(defvar voice--recorder nil
  "The recording process, while recording.")

(defvar voice--audio-file nil
  "The WAV file of the utterance being recorded or transcribed.")

(defvar voice--target nil
  "Marker of point in the buffer current when the recording stopped.")

(defvar voice--is-raw-text nil
  "Non-nil when the utterance must be inserted without looking for a command.")

(defvar voice--is-cancelled nil
  "Non-nil when the running recording was cancelled.")

(defun voice--check-programs ()
  "Signal a `user-error' naming the first missing program or model."
  (unless (executable-find voice-record-program)
    (user-error "Programme d'enregistrement introuvable : %s"
                voice-record-program))
  (unless (or (file-executable-p voice-whisper-program)
              (executable-find voice-whisper-program))
    (user-error "whisper-cli introuvable : %s" voice-whisper-program))
  (unless (file-readable-p voice-whisper-model)
    (user-error "Modèle whisper introuvable : %s" voice-whisper-model))
  (when (and voice-vad-model (not (file-readable-p voice-vad-model)))
    (user-error "Modèle VAD introuvable : %s" voice-vad-model)))

(defun voice--reset ()
  "Delete the audio file and return to the `idle' state."
  (when (and voice--audio-file (file-exists-p voice--audio-file))
    (delete-file voice--audio-file))
  (setq voice--state 'idle
        voice--recorder nil
        voice--audio-file nil
        voice--is-cancelled nil))

(defun voice--start-recording ()
  "Start recording the microphone into a new temporary WAV file."
  (voice--check-programs)
  (setq voice--audio-file (make-temp-file "voice-" nil ".wav")
        voice--is-cancelled nil
        voice--recorder
        (make-process
         :name "voice-record"
         :command `(,voice-record-program ,@voice-record-arguments
                                          ,voice--audio-file)
         :connection-type 'pipe
         :noquery t
         :sentinel #'voice--recorder-sentinel)
        voice--state 'recording)
  (message "Enregistrement… (C-c v pour arrêter)"))

(defun voice--stop-recording (is-raw-text)
  "Stop the recording; the transcription starts once the file is written.
IS-RAW-TEXT non-nil inserts the utterance without looking for a command."
  (setq voice--target (point-marker)
        voice--is-raw-text is-raw-text
        voice--state 'transcribing)
  ;; SIGINT rather than kill: the recorder must finalize the WAV header.
  (interrupt-process voice--recorder)
  (message "Transcription…"))

(defun voice--recorder-sentinel (process _event)
  "Transcribe the recording once PROCESS has written it, unless cancelled."
  (unless (process-live-p process)
    (cond (voice--is-cancelled
           (voice--reset))
          ((eq voice--state 'transcribing)
           (voice--transcribe voice--audio-file))
          (t
           (voice--reset)
           (message "L'enregistrement s'est arrêté seul (code %s)"
                    (process-exit-status process))))))

(defconst voice--wav-bytes-per-second (* 16000 2)
  "Size of one second of 16 kHz mono 16-bit audio.")

(defconst voice--audio-context-per-second 50
  "Whisper encoder positions per second of audio: one per 20 ms.")

(defconst voice--audio-context-margin 64
  "Encoder positions added to the estimate, against a cut final word.")

(defconst voice--full-audio-context 1500
  "Encoder positions of the full 30 s window whisper works on.")

(defun voice-audio-context (audio-bytes)
  "Return the whisper audio context fitting AUDIO-BYTES of 16 kHz mono audio.
Whisper encodes a 30 s window whatever the length of the audio: a
command of two seconds costs as much as a long sentence.  Sizing the
window to the recording makes short utterances several times faster."
  (min voice--full-audio-context
       (+ voice--audio-context-margin
          (ceiling (* voice--audio-context-per-second
                      (/ (float audio-bytes) voice--wav-bytes-per-second))))))

(defun voice--whisper-arguments (audio-file)
  "Return the arguments transcribing AUDIO-FILE as plain text on stdout."
  (append
   (list "--model" voice-whisper-model
        "--threads" (number-to-string voice-whisper-threads)
        "--audio-ctx" (number-to-string
                       (voice-audio-context
                        (file-attribute-size (file-attributes audio-file))))
        "--file" audio-file
        "--language" voice-language
        "--prompt" voice-initial-prompt
        "--no-prints")
   (when voice-vad-model
     (list "--vad" "--vad-model" voice-vad-model))))

(defun voice--transcribe (audio-file)
  "Transcribe AUDIO-FILE asynchronously, then dispatch the text."
  (let ((output (generate-new-buffer " *voice-whisper*"))
        (errors (generate-new-buffer " *voice-whisper-errors*")))
    (make-process
     :name "voice-whisper"
     :command (cons voice-whisper-program (voice--whisper-arguments audio-file))
     :buffer output
     :stderr errors
     :noquery t
     :sentinel (lambda (process _event)
                 (unless (process-live-p process)
                   (voice--transcription-done process output errors))))))

(defun voice--transcription-done (process output errors)
  "Handle the end of the whisper PROCESS writing to OUTPUT and ERRORS."
  (unwind-protect
      (if (/= (process-exit-status process) 0)
          (message "Échec de whisper : %s"
                   (with-current-buffer errors
                     (string-trim (buffer-substring
                                   (max (point-min) (- (point-max) 300))
                                   (point-max)))))
        (let ((text (voice-clean-transcript
                     (with-current-buffer output (buffer-string))))
              (target voice--target)
              (is-raw-text voice--is-raw-text))
          ;; Sentinels run with quit inhibited: a command asking a question,
          ;; such as `voice-push', could not be interrupted by C-g.  A timer
          ;; runs it as an ordinary command.
          (run-at-time 0 nil #'voice-dispatch text target is-raw-text)))
    (voice--reset)
    (kill-buffer output)
    (kill-buffer errors)))

;; --- Dispatch ---------------------------------------------------------------

(defun voice--separator-before (text)
  "Return the space to put before TEXT inserted at point, or the empty string.
Dictating twice in a row must not glue the words together."
  (if (or (bobp)
          (memq (char-before) '(?\s ?\t ?\n ?\( ?\[ ?\" ?'))
          (string-match-p (rx bos (any ".,;:!?)")) text))
      ""
    " "))

(defun voice--fill-dictation (start end)
  "Fill the dictated text between START and END to `voice-fill-column'.
The line where the dictation starts is filled from its beginning, so that
text dictated after existing words joins their paragraph."
  (unless (derived-mode-p 'prog-mode)
    (let ((fill-column voice-fill-column))
      (fill-region (save-excursion (goto-char start) (line-beginning-position))
                   end))))

(defun voice-insert-text (text target)
  "Insert TEXT at the TARGET marker, filled to `voice-fill-column'.
When the buffer is gone or read-only, TEXT goes to the kill ring so that
the dictation is not lost."
  (let ((buffer (marker-buffer target)))
    (if (and (buffer-live-p buffer)
             (not (buffer-local-value 'buffer-read-only buffer)))
        (with-current-buffer buffer
          (goto-char target)
          (let ((start (point))
                (end (progn (insert (voice--separator-before text) text)
                            (point-marker))))
            (voice--fill-dictation start end)
            (goto-char end)
            (set-marker end nil))
          ;; One dictation, one undo step.
          (undo-boundary))
      (kill-new text)
      (message "Buffer indisponible, texte copié : %s" text))))

(defun voice-dispatch (text target is-raw-text)
  "Run the command recognized in TEXT, or insert TEXT at TARGET.
IS-RAW-TEXT non-nil skips the command recognition."
  (let ((match (and (not is-raw-text) (voice-route text)))
        (buffer (marker-buffer target)))
    (cond ((string-empty-p text)
           (message "Rien entendu"))
          ((null match)
           (voice-insert-text text target))
          (t
           ;; Whisper output is invisible otherwise: when a command is not
           ;; recognized, this line tells what was heard.
           (message "Entendu « %s » → %s" text (voice-command-match-function match))
           (with-current-buffer (if (buffer-live-p buffer)
                                    buffer
                                  (current-buffer))
             (funcall (voice-command-match-function match)
                      (voice-command-match-argument match)))))))

;; --- Entry points -----------------------------------------------------------

(defun voice-toggle (is-raw-text)
  "Start the recording, or stop it and transcribe the utterance.
With a prefix argument IS-RAW-TEXT when stopping, the utterance is
inserted as text even when it looks like a command."
  (interactive "P")
  (pcase voice--state
    ('idle (voice--start-recording))
    ('recording (voice--stop-recording is-raw-text))
    ('transcribing (message "Transcription en cours"))))

(defun voice-cancel ()
  "Stop the recording and throw it away."
  (interactive)
  (when (eq voice--state 'recording)
    (setq voice--is-cancelled t)
    (interrupt-process voice--recorder)
    (message "Enregistrement annulé")))

(keymap-global-set "C-c v" #'voice-toggle)

(provide 'conf-voice)

;;; conf-voice.el ends here
