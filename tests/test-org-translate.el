;;; test-org-translate.el --- Translation tests -*- lexical-binding: t -*-

;;; Commentary:

;; Run from the root of the repository:
;;
;;   emacs -Q --batch -l ert -l tests/test-org-translate.el \
;;         -f ert-run-tests-batch-and-exit
;;
;; The claude CLI is replaced by fake shell scripts through its customizable
;; name: the process and its sentinel really run, only the model is not called.

;;; Code:

(require 'ert)

(add-to-list 'load-path
             (file-name-directory
              (directory-file-name
               (file-name-directory (or load-file-name buffer-file-name)))))
(require 'conf-org-translate)

(defmacro org-translate-test--with-region (script text selected &rest body)
  "Run BODY in an org buffer holding TEXT, its part SELECTED being the region.
SCRIPT is the shell code of the fake claude."
  (declare (indent 3))
  `(let ((org-translate-command (make-temp-file "fake-claude-" nil nil
                                                (concat "#!/bin/sh\n" ,script)))
         (transient-mark-mode t)
         (kill-ring nil))
     (set-file-modes org-translate-command #o755)
     (unwind-protect
         (with-temp-buffer
           (org-mode)
           (buffer-enable-undo)
           (insert ,text)
           (goto-char (point-min))
           (search-forward ,selected)
           (set-mark (match-beginning 0))
           (activate-mark)
           ,@body)
       (delete-file org-translate-command))))

(defun org-translate-test--wait ()
  "Process events until no translation is pending in the buffer."
  (with-timeout (10 (error "Translation still pending"))
    (while (overlays-in (point-min) (point-max))
      (accept-process-output nil 0.05))))

(ert-deftest org-translate-test-replaces-selection-only ()
  "Only the selection is replaced, its blank edges being kept."
  (org-translate-test--with-region "cat >/dev/null; echo 'Demat dañs'"
      "Avant Bonjour \nAprès" " Bonjour \n"
    (org-translate-region "breton")
    (org-translate-test--wait)
    (should (equal (buffer-string) "Avant Demat dañs \nAprès"))))

(ert-deftest org-translate-test-sends-text-on-stdin ()
  "Claude receives the exact selection, accents included."
  (org-translate-test--with-region "printf '<'; cat; printf '>'"
      "* Été\n- déjà *vu*" "* Été\n- déjà *vu*"
    (org-translate-region "anglais")
    (org-translate-test--wait)
    (should (equal (buffer-string) "<* Été\n- déjà *vu*>"))))

(ert-deftest org-translate-test-asks-for-chosen-language ()
  "The chosen language is the one given to Claude."
  (should (equal (mapcar (lambda (language)
                           (string-match-p
                            (concat "message to " (cdr language) "\\.")
                            (car (last (org-translate--arguments (cdr language))))))
                         org-translate-languages)
                 (make-list 3 (string-match-p
                               "message to"
                               (org-translate--system-prompt "French"))))))

(ert-deftest org-translate-test-undo-restores-text ()
  "One undo brings the original text back."
  (org-translate-test--with-region "cat >/dev/null; echo Hello"
      "Bonjour" "Bonjour"
    (undo-boundary)
    (org-translate-region "anglais")
    (org-translate-test--wait)
    (should (equal (buffer-string) "Hello"))
    (primitive-undo 1 (if (car buffer-undo-list)
                          buffer-undo-list
                        (cdr buffer-undo-list)))
    (should (equal (buffer-string) "Bonjour"))))

(ert-deftest org-translate-test-edited-text-is-not-overwritten ()
  "A text edited meanwhile is kept, the translation goes to the kill ring."
  (org-translate-test--with-region "cat >/dev/null; sleep 0.3; echo Hello"
      "Bonjour" "Bonjour"
    (org-translate-region "anglais")
    (goto-char 4)
    (insert "X")
    (org-translate-test--wait)
    (should (equal (list (buffer-string) (current-kill 0))
                   '("BonXjour" "Hello")))))

(ert-deftest org-translate-test-failure-keeps-text ()
  "A failing claude leaves the text untouched."
  (org-translate-test--with-region "cat >/dev/null; echo 'not logged in'; exit 1"
      "Bonjour" "Bonjour"
    (org-translate-region "anglais")
    (org-translate-test--wait)
    (should (equal (list (buffer-string) kill-ring) '("Bonjour" nil)))))

(ert-deftest org-translate-test-without-selection-is-refused ()
  "No region, or a blank one, is a `user-error'."
  (org-translate-test--with-region "echo Hello" "a   b" "   "
    (should-error (org-translate-region "anglais") :type 'user-error)
    (deactivate-mark)
    (should-error (org-translate-region "anglais") :type 'user-error)))

(provide 'test-org-translate)

;;; test-org-translate.el ends here
