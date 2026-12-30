;;; conf-voice.el --- Push-to-talk dictation and voice commands -*- lexical-binding: t -*-

;;; Commentary:

;; Two keys, two uses:
;;
;; - `C-c v' dictates: it starts recording, `C-c v' again stops it, and the
;;   transcript is inserted at point, filled and split into paragraphs.
;;   Meanwhile the provisional transcript is displayed at point.
;; - F1 listens to a command of `voice-command-table' (add a TODO to today's
;;   journal, open a spec, open magit, push, undo).  The command ends on F1
;;   again or after a silence of `voice-command-silence' seconds; an
;;   unrecognized command inserts nothing.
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

(defcustom voice-language "fr"
  "Language given to whisper: \"auto\", \"fr\" or \"en\".
Forced to French by default: detection is unreliable on utterances of
two or three words, and most dictation is French.  English words
spoken inside French sentences (TODO, commit, push) still come out."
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

(defcustom voice-command-silence 1.5
  "Silence, in seconds, that ends a voice command.
The command can also be ended earlier by pressing F1 again."
  :type 'number)

(defcustom voice-silence-threshold -55.0
  "Level, in dBFS, under which the microphone is considered silent.
A quiet room measures around -75 dBFS and speech above -45 dBFS: raise
the threshold in a noisy place, where the command would never end."
  :type 'number)

(defcustom voice-command-start-timeout 5.0
  "Seconds to wait for speech after F1 before giving up the command."
  :type 'number)

(defcustom voice-partial-interval 0.5
  "Seconds between two provisional transcriptions during a dictation.
Each one transcribes everything said so far, shown at point while
speaking; nil shows only the duration and the microphone level."
  :type '(choice (const :tag "Pas de texte provisoire" nil) number))

(defface voice-preview
  '((t :inherit shadow :slant italic))
  "Face of the provisional text of a dictation, not yet in the buffer.")

(defcustom voice-command-table
  `((,(rx bos (? (or (seq (or (seq "ajoute" (? "r"))
                              ;; Whisper hesitates between crée, créé, créer.
                              (seq "cr" (any "eé") (or "e" "é" "er")))
                          (? (+ space) (or "un" "une")))
                     (seq (or "add" "create") (? (+ space) (or "a" "an"))))
                 (+ space))
          ;; Whisper often writes the spoken English word the French way.
          (or "todo" "to do" "to-do" "toudou" "tou dou" "tout doux"
              "à faire" "a faire")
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
    (,(rx bos (or "annule" "annuler" "undo") eos) . voice-undo)
    (,(rx bos (or "copie" "copier" "copy") eos) . voice-copy)
    (,(rx bos (or "colle" "coller" "paste") eos) . voice-paste))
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

(defun voice-copy (&optional _argument)
  "Copy the active region to the kill ring, and deactivate it.
The region is the one active when F1 was pressed: the command runs in
that buffer, where pressing F1 left the mark untouched."
  (interactive)
  (unless (use-region-p)
    (user-error "Pas de sélection à copier"))
  (kill-ring-save (region-beginning) (region-end))
  (deactivate-mark)
  (message "Sélection copiée"))

(defun voice-paste (&optional _argument)
  "Insert the last killed text where point was when F1 was pressed."
  (interactive)
  (yank))

;; --- Silence detection ----------------------------------------------------

(defconst voice--wav-bytes-per-second (* 16000 2)
  "Size of one second of 16 kHz mono 16-bit audio.")

(defconst voice--level-window-seconds 0.1
  "Duration of the audio windows whose level is measured.")

(defconst voice--level-window-bytes
  (round (* voice--wav-bytes-per-second voice--level-window-seconds))
  "Size of one audio window, a whole number of 16-bit samples.")

(defconst voice--silent-level -100.0
  "Level given to a window of pure zeros, whose logarithm is undefined.")

(defun voice-pcm-level (pcm)
  "Return the level, in dBFS, of the 16-bit little-endian samples PCM.
PCM is a unibyte string; the level is the root mean square of the
samples relative to full scale."
  (let ((sample-count (/ (length pcm) 2))
        (sum-of-squares 0.0))
    (dotimes (index sample-count)
      (let* ((low (aref pcm (* 2 index)))
             (high (aref pcm (1+ (* 2 index))))
             (unsigned (+ low (* 256 high)))
             (sample (if (>= unsigned 32768) (- unsigned 65536) unsigned)))
        (setq sum-of-squares (+ sum-of-squares (* sample sample)))))
    (if (or (zerop sample-count) (zerop sum-of-squares))
        voice--silent-level
      (* 20 (log (/ (sqrt (/ sum-of-squares sample-count)) 32768.0) 10)))))

(cl-defstruct (voice-listening (:constructor voice-listening-create))
  "What the silence detection has heard of a voice command so far.
HAS-HEARD-SPEECH is non-nil once a window was louder than the threshold,
SILENT-WINDOWS counts the silent windows since, WAITING-WINDOWS the
windows elapsed before any speech.  Windows are counted rather than
seconds summed: adding 0.1 fifty times falls short of 5."
  (has-heard-speech nil)
  (silent-windows 0)
  (waiting-windows 0))

(defun voice--windows-in (seconds)
  "Return the number of audio windows lasting SECONDS."
  (round (/ seconds voice--level-window-seconds)))

(defun voice-listen-to-level (listening level)
  "Update LISTENING with the LEVEL of the next audio window.
Return `finished' once speech was followed by `voice-command-silence'
seconds of silence, `abandoned' when no speech came within
`voice-command-start-timeout', nil otherwise.  The silence before the
speech does not end the command: it is the time taken to start talking."
  (cond ((> level voice-silence-threshold)
         (setf (voice-listening-has-heard-speech listening) t
               (voice-listening-silent-windows listening) 0)
         nil)
        ((voice-listening-has-heard-speech listening)
         (when (>= (cl-incf (voice-listening-silent-windows listening))
                   (voice--windows-in voice-command-silence))
           'finished))
        ((>= (cl-incf (voice-listening-waiting-windows listening))
             (voice--windows-in voice-command-start-timeout))
         'abandoned)))

(defun voice-wav-data-offset (header)
  "Return the offset of the samples in a WAV file starting with HEADER.
The header size varies with the recorder; reading it as samples would
sound like speech and end the command before it starts.  nil while the
data chunk is not yet written."
  (when-let ((position (string-search "data" header)))
    (+ position 8)))

;; --- Status display ---------------------------------------------------------

(defconst voice--level-bar-width 5
  "Number of cells of the microphone level bar.")

(defconst voice--level-bar-floor -70.0
  "Level, in dBFS, shown as an empty bar.")

(defconst voice--level-bar-ceiling -20.0
  "Level, in dBFS, shown as a full bar.")

(defun voice-level-bar (level)
  "Return a bar of `voice--level-bar-width' cells showing LEVEL in dBFS."
  (let* ((ratio (/ (- level voice--level-bar-floor)
                   (- voice--level-bar-ceiling voice--level-bar-floor)))
         (filled (max 0 (min voice--level-bar-width
                             (round (* ratio voice--level-bar-width))))))
    (concat (make-string filled ?▮)
            (make-string (- voice--level-bar-width filled) ?▯))))

(defun voice--format-duration (seconds)
  "Return SECONDS as minutes:seconds."
  (format "%d:%02d" (/ (floor seconds) 60) (% (floor seconds) 60)))

(defun voice-status-line (mode elapsed level partial width)
  "Return the echo area line of a recording.
MODE is `dictation' or `command', ELAPSED the seconds recorded, LEVEL
the last microphone level, PARTIAL the provisional text or nil.  The
line fits in WIDTH columns: the start of a long PARTIAL is cut, the end
being what was just said."
  (let* ((head (format "🎙 %s %s %s"
                       (if (eq mode 'command) "Commande" "Dictée")
                       (voice--format-duration elapsed)
                       (voice-level-bar level)))
         (tail (cond ((eq mode 'command) " (F1 ou silence pour terminer)")
                     ((and partial (not (string-empty-p partial)))
                      (concat " │ " partial))
                     (t " (C-c v pour terminer)")))
         (room (- width (string-width head))))
    (cond ((<= (string-width tail) room)
           (concat head tail))
          ((and partial (not (string-empty-p partial)))
           (concat head " │ " (voice--status-tail partial (- room 3))))
          (t
           (truncate-string-to-width (concat head tail) width)))))

(defun voice--status-tail (partial room)
  "Return the end of PARTIAL fitting in ROOM columns, behind an ellipsis.
The end is kept: it is what was just said."
  (let ((start (length partial)))
    (while (and (> start 0)
                (<= (string-width (substring partial (1- start))) (1- room)))
      (setq start (1- start)))
    (concat "…" (substring partial start))))

(defun voice--show (text)
  "Show TEXT in the echo area without logging it in *Messages*.
Nothing is shown while the minibuffer is in use: a prompt such as the
one of `voice-push' must stay readable."
  (unless (active-minibuffer-window)
    (let ((message-log-max nil))
      (message "%s" text))))

;; --- Recording and transcription --------------------------------------------

(defvar voice--state 'idle
  "Where the recording stands: `idle', `recording' or `transcribing'.")

(defvar voice--mode nil
  "What the recording is for: `dictation' or `command'.")

(defvar voice--recorder nil
  "The recording process, while recording.")

(defvar voice--audio-file nil
  "The WAV file of the utterance being recorded or transcribed.")

(defvar voice--target nil
  "Marker of point in the buffer the utterance is for.")

(defvar voice--is-cancelled nil
  "Non-nil when the running recording was cancelled.")

(defvar voice--monitor-timer nil
  "Timer measuring the microphone and updating the echo area.")

(defvar voice--listening nil
  "The `voice-listening' of the running voice command, nil in a dictation.")

(defvar voice--read-offset nil
  "Offset in the audio file of the next window to measure, nil before data.")

(defvar voice--data-offset nil
  "Offset of the first sample in the audio file, nil before data.")

(defvar voice--last-level voice--silent-level
  "Level of the last measured audio window.")

(defvar voice--start-time nil
  "`float-time' of the start of the recording.")

(defvar voice--transcription-start-time nil
  "`float-time' of the start of the final transcription.")

(defvar voice--partial-process nil
  "The running provisional transcription, if any.")

(defvar voice--partial-file nil
  "WAV snapshot given to the provisional transcription.")

(defvar voice--partial-text nil
  "Last provisional transcript of the dictation, as paragraphs.")

(defvar voice--preview-overlay nil
  "Overlay displaying the provisional text at point, if any.")

(defvar voice--last-partial-time 0
  "`float-time' of the start of the last provisional transcription.")

(defconst voice--wav-header-probe-bytes 512
  "Bytes read at the start of the audio file to find the data chunk.")

(defconst voice--monitor-period 0.1
  "Seconds between two measures of the microphone.")

(defconst voice--minimum-partial-bytes voice--wav-bytes-per-second
  "Audio needed before a provisional transcription: below a second, whisper
mostly invents.")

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

(defun voice--stop-partial ()
  "Stop the provisional transcription and forget its text.
It is useless once the recording stops, and would slow the final one
down on the GPU."
  (when (process-live-p voice--partial-process)
    (delete-process voice--partial-process))
  (when (and voice--partial-file (file-exists-p voice--partial-file))
    (delete-file voice--partial-file))
  (setq voice--partial-process nil
        voice--partial-file nil
        voice--partial-text nil))

(defun voice--reset ()
  "Delete the audio files, stop the timers and return to the `idle' state."
  (when voice--monitor-timer
    (cancel-timer voice--monitor-timer))
  (voice--stop-partial)
  (voice--delete-preview)
  (when (and voice--audio-file (file-exists-p voice--audio-file))
    (delete-file voice--audio-file))
  (setq voice--state 'idle
        voice--mode nil
        voice--recorder nil
        voice--audio-file nil
        voice--is-cancelled nil
        voice--monitor-timer nil
        voice--listening nil
        voice--read-offset nil
        voice--data-offset nil
        voice--last-level voice--silent-level))

(defun voice--start-recording (mode)
  "Start recording the microphone for MODE, `dictation' or `command'."
  (voice--check-programs)
  (setq voice--audio-file (make-temp-file "voice-" nil ".wav")
        voice--mode mode
        voice--is-cancelled nil
        voice--start-time (float-time)
        voice--last-partial-time (float-time)
        voice--listening (and (eq mode 'command) (voice-listening-create))
        voice--recorder
        (make-process
         :name "voice-record"
         :command `(,voice-record-program ,@voice-record-arguments
                                          ,voice--audio-file)
         :connection-type 'pipe
         :noquery t
         :sentinel #'voice--recorder-sentinel)
        voice--state 'recording
        voice--monitor-timer (run-at-time voice--monitor-period
                                          voice--monitor-period
                                          #'voice--monitor)))

(defun voice--stop-recording ()
  "Stop the recording; the transcription starts once the file is written."
  (voice--stop-partial)
  (setq voice--state 'transcribing
        voice--transcription-start-time (float-time))
  ;; SIGINT rather than kill: the recorder must finalize the WAV header.
  (interrupt-process voice--recorder)
  (voice--show "Transcription…"))

(defun voice--abandon-recording (reason)
  "Stop the recording without transcribing it, telling REASON."
  (setq voice--is-cancelled t)
  (interrupt-process voice--recorder)
  (message "%s" reason))

(defun voice--read-audio (start end)
  "Return the bytes of the audio file from START to END, as a unibyte string."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally voice--audio-file nil start end)
    (buffer-string)))

(defun voice--measure-new-windows ()
  "Measure the audio windows written since the last call.
Return the verdict of the silence detection of a command, `finished',
`abandoned' or nil.  The recorder writes the file as it goes, about
32 kB per second."
  (let ((size (file-attribute-size (file-attributes voice--audio-file)))
        (verdict nil))
    (unless voice--data-offset
      (setq voice--data-offset
            (voice-wav-data-offset
             (voice--read-audio 0 (min size voice--wav-header-probe-bytes)))
            voice--read-offset voice--data-offset))
    (while (and voice--read-offset
                (not verdict)
                (<= (+ voice--read-offset voice--level-window-bytes) size))
      (setq voice--last-level
            (voice-pcm-level (voice--read-audio voice--read-offset
                                                (+ voice--read-offset
                                                   voice--level-window-bytes)))
            voice--read-offset (+ voice--read-offset voice--level-window-bytes))
      (when voice--listening
        (setq verdict (voice-listen-to-level voice--listening voice--last-level))))
    verdict))

(defun voice--monitor ()
  "Measure the microphone, end a command on silence, refresh the echo area."
  (pcase voice--state
    ('recording
     (pcase (voice--measure-new-windows)
       ('finished (voice--stop-recording))
       ('abandoned (voice--abandon-recording "Rien entendu"))
       (_
        (voice--maybe-start-partial)
        (voice--refresh-preview)
        (voice--show (voice-status-line voice--mode
                                        (- (float-time) voice--start-time)
                                        voice--last-level
                                        (voice--echo-area-partial)
                                        (1- (frame-width)))))))
    ('transcribing
     (voice--show (format "Transcription… %.1f s"
                          (- (float-time) voice--transcription-start-time))))))

;; --- Provisional transcription ----------------------------------------------

(defun voice--little-endian (number bytes)
  "Return NUMBER as BYTES little-endian bytes, a unibyte string."
  (apply #'unibyte-string
         (mapcar (lambda (index) (logand (ash number (* -8 index)) 255))
                 (number-sequence 0 (1- bytes)))))

(defun voice-wav-header (data-bytes)
  "Return the 44-byte header of a 16 kHz mono 16-bit WAV of DATA-BYTES.
The file being recorded cannot be given to whisper as is: its header
announces no data until the recorder finalizes it."
  (concat "RIFF" (voice--little-endian (+ 36 data-bytes) 4)
          "WAVE"
          "fmt " (voice--little-endian 16 4)
          (voice--little-endian 1 2)    ; PCM
          (voice--little-endian 1 2)    ; mono
          (voice--little-endian 16000 4)
          (voice--little-endian voice--wav-bytes-per-second 4)
          (voice--little-endian 2 2)    ; bytes per frame
          (voice--little-endian 16 2)   ; bits per sample
          "data" (voice--little-endian data-bytes 4)))

(defun voice--write-snapshot ()
  "Write the audio recorded so far as a complete WAV; return its path."
  (let* ((size (file-attribute-size (file-attributes voice--audio-file)))
         (data-bytes (* 2 (/ (- size voice--data-offset) 2)))
         (samples (voice--read-audio voice--data-offset
                                     (+ voice--data-offset data-bytes))))
    (unless voice--partial-file
      (setq voice--partial-file (make-temp-file "voice-partial-" nil ".wav")))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert (voice-wav-header data-bytes) samples)
      (let ((coding-system-for-write 'no-conversion))
        (write-region nil nil voice--partial-file nil 'silent)))
    voice--partial-file))

(defun voice--maybe-start-partial ()
  "Start a provisional transcription of the dictation when one is due."
  (when (and voice-partial-interval
             (eq voice--mode 'dictation)
             voice--data-offset
             (not (process-live-p voice--partial-process))
             (>= (- (float-time) voice--last-partial-time) voice-partial-interval)
             (>= (- (file-attribute-size (file-attributes voice--audio-file))
                    voice--data-offset)
                 voice--minimum-partial-bytes))
    (setq voice--last-partial-time (float-time))
    (let* ((snapshot (voice--write-snapshot))
           (output (generate-new-buffer " *voice-partial*"))
           (process
            (make-process
             :name "voice-partial"
             :command (cons voice-whisper-program
                            (voice--whisper-arguments snapshot))
             :buffer output
             :stderr null-device
             :noquery t
             :sentinel #'voice--partial-done)))
      (setq voice--partial-process process))))

(defun voice--partial-done (process _event)
  "Keep the provisional transcript of PROCESS, unless it is outdated."
  (unless (process-live-p process)
    (let ((output (process-buffer process)))
      (when (and (eq process voice--partial-process)
                 (eq voice--state 'recording)
                 (zerop (process-exit-status process)))
        (setq voice--partial-text
              (voice-clean-transcript
               (with-current-buffer output (buffer-string)))))
      (kill-buffer output))))

;; --- Preview at point -------------------------------------------------------

;; An overlay rather than inserted text: every pass may rewrite the whole
;; transcript, which would fill the undo list, mark the buffer modified and
;; wake the language server up each time.  Only the final text is inserted.

(defun voice--delete-preview ()
  "Remove the provisional text displayed in the buffer."
  (when voice--preview-overlay
    (delete-overlay voice--preview-overlay)
    (setq voice--preview-overlay nil)))

(defun voice-preview-string (text max-lines)
  "Return TEXT laid out as `voice-insert-text' would insert it at point.
Only the last MAX-LINES lines are kept: Emacs cannot scroll inside an
overlay taller than the window, and what was just said is at the end."
  (let* ((column (current-column))
         (must-fill (not (derived-mode-p 'prog-mode)))
         (separated (concat (voice--separator-before text) text))
         (laid-out
          (with-temp-buffer
            ;; Stands for the text before point, which shortens the first line.
            (insert (make-string column ?x) separated)
            (when must-fill
              (let ((fill-column voice-fill-column))
                (fill-region (point-min) (point-max))))
            (buffer-substring-no-properties (+ (point-min) column) (point-max))))
         (lines (split-string laid-out "\n")))
    (if (> (length lines) max-lines)
        (concat "…\n" (string-join (last lines max-lines) "\n"))
      laid-out)))

(defun voice--refresh-preview ()
  "Display the provisional text at point in the selected window.
It follows point, as the final text goes where point is at the end of
the dictation.  It stays in place while the minibuffer is in use."
  (unless (or (null voice--partial-text)
              (minibufferp (window-buffer)))
    (with-current-buffer (window-buffer)
      (if (or buffer-read-only (string-empty-p voice--partial-text))
          (voice--delete-preview)
        (save-excursion
          (goto-char (window-point))
          (unless voice--preview-overlay
            (setq voice--preview-overlay (make-overlay (point) (point))))
          (move-overlay voice--preview-overlay (point) (point) (current-buffer))
          (overlay-put voice--preview-overlay 'after-string
                       (concat
                        (propertize (voice-preview-string
                                     voice--partial-text
                                     (max 1 (/ (window-body-height) 2)))
                                    'face 'voice-preview)
                        ;; Draws the cursor after the text, not before it.
                        (propertize " " 'cursor t))))))))

(defun voice--echo-area-partial ()
  "Return the provisional text for the echo area, on one line, or nil.
It is needed only where the text cannot be displayed at point."
  (when (and voice--partial-text (not voice--preview-overlay))
    (replace-regexp-in-string "\n+" " " voice--partial-text)))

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
              (mode voice--mode))
          ;; Sentinels run with quit inhibited: a command asking a question,
          ;; such as `voice-push', could not be interrupted by C-g.  A timer
          ;; runs it as an ordinary command.
          (run-at-time 0 nil #'voice-dispatch text target mode)))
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

(defun voice-run-command (text target)
  "Run the voice command recognized in TEXT, in the buffer of TARGET.
An unrecognized command inserts nothing: what was heard is shown, so
that the missing phrasing can be added to `voice-command-table'."
  (let ((match (voice-route text))
        (buffer (marker-buffer target)))
    (if (null match)
        (message "Commande non reconnue : « %s »" text)
      (message "Entendu « %s » → %s" text (voice-command-match-function match))
      (with-current-buffer (if (buffer-live-p buffer) buffer (current-buffer))
        (goto-char target)
        (funcall (voice-command-match-function match)
                 (voice-command-match-argument match))))))

(defun voice-dispatch (text target mode)
  "Insert TEXT at TARGET for a dictation, run it for a command.
MODE is `dictation' or `command'."
  (cond ((string-empty-p text)
         (message "Rien entendu"))
        ((eq mode 'command)
         (voice-run-command text target))
        (t
         (voice-insert-text text target))))

;; --- Entry points -----------------------------------------------------------

(defun voice-dictate ()
  "Start a dictation, or stop it and insert the text at point.
The text is never taken for a command: commands have their own key."
  (interactive)
  (pcase (list voice--state voice--mode)
    (`(idle ,_)
     (voice--start-recording 'dictation)
     (message "Dictée… (C-c v pour arrêter)"))
    ('(recording dictation)
     (setq voice--target (point-marker))
     ;; Stays displayed until the final text replaces it.
     (voice--refresh-preview)
     (voice--stop-recording))
    ('(recording command)
     (message "Commande en cours : F1 pour la terminer"))
    (`(transcribing ,_)
     (message "Transcription en cours"))))

(defun voice-command ()
  "Listen to a voice command, or end it now.
The command also ends by itself after `voice-command-silence' seconds of
silence.  It runs where point was when it started: the buffer, the
project and the repository are those of the moment F1 was pressed."
  (interactive)
  (pcase (list voice--state voice--mode)
    (`(idle ,_)
     (voice--start-recording 'command)
     (setq voice--target (point-marker))
     (message "Commande… (F1 ou silence pour terminer)"))
    ('(recording command)
     (voice--stop-recording))
    ('(recording dictation)
     (message "Dictée en cours : C-c v pour la terminer"))
    (`(transcribing ,_)
     (message "Transcription en cours"))))

(defun voice-cancel ()
  "Stop the recording and throw it away."
  (interactive)
  (when (eq voice--state 'recording)
    (voice--abandon-recording "Enregistrement annulé")))

(keymap-global-set "C-c v" #'voice-dictate)
(keymap-global-set "<f1>" #'voice-command)

(provide 'conf-voice)

;;; conf-voice.el ends here
