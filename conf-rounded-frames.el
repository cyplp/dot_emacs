;;; conf-rounded-frames.el --- Rounded corners for posframes -*- lexical-binding: t -*-

;;; Commentary:

;; Emacs cannot round the corners of a frame, and the compositor only sees
;; top-level windows, not child frames.  The X server can clip any window
;; though: scripts/round_x11_windows.py does it for the posframes, whose X
;; window ids are sent to it as they appear.
;;
;; Only for X11 (XWayland included).  Elsewhere the corners stay square.

;;; Code:

(defgroup rounded-frames nil
  "Rounded corners for posframes."
  :group 'frames)

(defcustom rounded-frames-radius 16
  "Radius of the corners, in physical pixels.
Read when the helper starts: restart it with `rounded-frames-restart'."
  :type 'natnum)

(defcustom rounded-frames-python "python3"
  "Python interpreter running the helper."
  :type 'string)

(defconst rounded-frames--script
  (expand-file-name "scripts/round_x11_windows.py" user-emacs-directory)
  "The helper clipping the corners of X11 windows.")

(defvar rounded-frames--process nil
  "The running helper, if any.")

(defun rounded-frames--ensure-process ()
  "Return the helper process, started if needed."
  (unless (process-live-p rounded-frames--process)
    (setq rounded-frames--process
          (make-process :name "rounded-frames"
                        :command (list rounded-frames-python
                                       rounded-frames--script
                                       (number-to-string rounded-frames-radius))
                        :connection-type 'pipe
                        :noquery t)))
  rounded-frames--process)

(defun rounded-frames--round (frame)
  "Round the corners of FRAME when it is a posframe not yet rounded.
The helper then follows its resizes by itself.  The process is recorded
in FRAME so that a restarted helper gets the frame again."
  (when (and (eq (framep frame) 'x)
             (frame-parameter frame 'posframe-buffer)
             (not (and (process-live-p rounded-frames--process)
                       (eq (frame-parameter frame 'rounded-frames-process)
                           rounded-frames--process))))
    (let ((process (rounded-frames--ensure-process)))
      (process-send-string
       process (concat (frame-parameter frame 'outer-window-id) "\n"))
      (set-frame-parameter frame 'rounded-frames-process process))))

(defun rounded-frames-restart ()
  "Restart the helper, to apply a new `rounded-frames-radius'."
  (interactive)
  (when (process-live-p rounded-frames--process)
    (delete-process rounded-frames--process))
  (mapc #'rounded-frames--round (frame-list)))

(when (executable-find rounded-frames-python)
  (add-hook 'window-size-change-functions #'rounded-frames--round))

(provide 'conf-rounded-frames)

;;; conf-rounded-frames.el ends here
