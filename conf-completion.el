;;; conf-completion.el --- Minibuffer and in-buffer completion -*- lexical-binding: t -*-

;;; Commentary:

;; Split of roles: vertico owns the minibuffer (M-x, files, buffers), corfu
;; owns completion at point in the buffer.  Both rely on the standard Emacs
;; completion interfaces, hence share the `completion-styles' set below.
;;
;; helm is no longer enabled globally.  It stays installed as a dependency of
;; helm-dash, helm-ls-git, helm-sql-connect, helm-rhythmbox and
;; restclient-helm, which load it on demand.
;;
;; corfu relies on `completion-at-point-functions', the standard Emacs
;; interface: eglot, dabbrev and the major modes feed it without a dedicated
;; plugin.  That is what replaces auto-complete and company, both previously
;; present through satellite packages (auto-complete-rst, auto-complete-nxml).

;;; Code:

;; --- Minibuffer -------------------------------------------------------------

(use-package vertico
  :ensure t
  :custom
  (vertico-cycle t)
  :init
  (vertico-mode 1))

;; Path editing as in ido: DEL right after a "/" removes the whole directory,
;; elsewhere it deletes one character.  Bundled with vertico.
(use-package vertico-directory
  :ensure nil
  :after vertico
  :bind (:map vertico-map
         ("RET" . vertico-directory-enter)
         ("DEL" . vertico-directory-delete-char)
         ("M-DEL" . vertico-directory-delete-word))
  ;; Typing "~/" or "/" after a path clears what it makes obsolete.
  :hook (rfn-eshadow-update-overlay . vertico-directory-tidy))

;; Shows the minibuffer centered on the frame.
(use-package vertico-posframe
  :ensure t
  :after vertico
  ;; A line border would be cut at the rounded corners (conf-rounded-frames.el):
  ;; a tinted background sets the frame apart, the border being its margin.
  :custom
  (vertico-posframe-border-width 12)
  :custom-face
  (vertico-posframe ((t (:inherit fringe))))
  ;; The package's own background would otherwise win over the inherited one.
  (vertico-posframe-border ((t (:inherit fringe :background unspecified))))
  :config
  (vertico-posframe-mode 1))

(use-package orderless
  :ensure t
  :custom
  ;; `basic' is the fallback required by dynamic completion tables (tramp).
  (completion-styles '(orderless basic))
  ;; `partial-completion' expands paths such as /u/s/d to /usr/share/doc.
  (completion-category-overrides '((file (styles basic partial-completion)))))

(use-package marginalia
  :ensure t
  :init
  (marginalia-mode 1))

(use-package consult
  :ensure t
  ;; Not on "M-s r", taken by `symbol-overlay-rename' (conf-misc.el).
  :bind (("C-x b" . consult-buffer)
         ("M-s g" . consult-ripgrep)))

;; vertico sorts candidates by history: persisting it brings the frequent
;; commands to the top of M-x across restarts.
(savehist-mode 1)

;; --- In-buffer --------------------------------------------------------------

(use-package corfu
  :ensure t
  :custom
  ;; Automatic trigger: without it corfu only shows up on
  ;; `completion-at-point', which amounts to typing the shortcut every time.
  (corfu-auto t)
  (corfu-auto-prefix 2)
  (corfu-auto-delay 0.15)
  (corfu-cycle t)
  ;; Do not complete on exit by default: an unwanted insertion at the slightest
  ;; cursor move costs more than a missed completion.
  (corfu-preview-current nil)
  (corfu-quit-no-match 'separator)
  :init
  (global-corfu-mode 1)
  :config
  ;; Documentation of the current candidate in a side tooltip.
  (corfu-popupinfo-mode 1))

;; dabbrev is the fallback source in buffers without a language server.
;; By default it walks image and archive buffers, which produces binary
;; candidates.
(use-package dabbrev
  :custom
  (dabbrev-ignored-buffer-regexps '("\\.\\(?:pdf\\|jpe?g\\|png\\|gz\\|zip\\)\\'")))

(provide 'conf-completion)

;;; conf-completion.el ends here
