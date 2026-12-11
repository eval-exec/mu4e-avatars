;;; mu4e-avatars-mu4e.el --- mu4e integration  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Eval Exec

;; Author: Eval Exec <execvy@gmail.com>
;; URL: https://github.com/eval-exec/mu4e-avatars
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is not part of GNU Emacs.

;; mu4e-avatars is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:

;; mu4e-specific adapters.  This file is the only place that knows about
;; mu4e messages, headers, and GitHub notification headers; resolution and
;; caching live in `mu4e-avatars-core'.

;;; Code:

(require 'cl-lib)
(require 'mail-utils)
(require 'seq)
(require 'subr-x)
(require 'mu4e-avatars-core)

(declare-function mu4e-message-field "mu4e-message" (msg field))
(declare-function mu4e-contact-name "mu4e-contacts" (contact))
(declare-function mu4e-contact-email "mu4e-contacts" (contact))
(declare-function mu4e~headers-field-value "mu4e-headers" (msg field))
(declare-function mu4e-get-headers-buffer "mu4e-headers" ())

(defvar mu4e--view-message)
(defvar mu4e-view-rendered-hook)
(defvar mu4e-headers-found-hook)
(defvar gnus-original-article-buffer)
(defvar mu4e-avatars-headers-mode)

(defcustom mu4e-avatars-headers-prefetch t
  "Prefetch avatars for senders visible in the headers list.
GitHub actors are read with one batch child process; every sender
then resolves through `mu4e-avatars-providers' at most
`mu4e-avatars-prefetch-concurrency' at a time."
  :type 'boolean
  :group 'mu4e-avatars)

(defcustom mu4e-avatars-headers-size 'auto
  "Avatar size for the headers list, in pixels or `auto'.
`auto' matches the line height, so header rows keep their height."
  :type '(choice integer (const :tag "Match line height" auto))
  :group 'mu4e-avatars)

(defvar mu4e-avatars--github-message->user (make-hash-table :test #'equal)
  "Map message-id to GitHub actor, learned from viewing or scanning.")

(defvar mu4e-avatars--actor-scan-process nil
  "Batch process currently reading `X-GitHub-Sender' headers.")

;;; Identity from a message

(defun mu4e-avatars--github-notification-email-p (email)
  "Return non-nil when EMAIL is GitHub's notification sender."
  (and email (string= (downcase email) "notifications@github.com")))

(defun mu4e-avatars--message-header (msg header)
  "Return HEADER from MSG, reading a bounded prefix of its file."
  (when-let* ((path (mu4e-message-field msg :path)))
    (when (file-readable-p path)
      (with-temp-buffer
        (insert-file-contents path nil 0 20000)
        (goto-char (point-min))
        (let ((end (or (search-forward "\n\n" nil t) (point-max))))
          (narrow-to-region (point-min) end)
          (goto-char (point-min))
          (mail-fetch-field header))))))

(defun mu4e-avatars--github-sender (msg)
  "Return the GitHub username that triggered MSG, or nil.
GitHub puts the actor's login in the `X-GitHub-Sender' header."
  (let* ((from (car (mu4e-message-field msg :from)))
         (email (and from (mu4e-contact-email from))))
    (when (mu4e-avatars--github-notification-email-p email)
      (let* ((raw (or (and (boundp 'mu4e--view-message)
                           (eq msg mu4e--view-message)
                           (boundp 'gnus-original-article-buffer)
                           (buffer-live-p gnus-original-article-buffer)
                           (with-current-buffer gnus-original-article-buffer
                             (save-excursion
                               (goto-char (point-min))
                               (mail-fetch-field "x-github-sender"))))
                      (mu4e-avatars--message-header msg "X-GitHub-Sender")))
             (user (and raw (string-trim raw))))
        (and user
             (string-match-p "\\`[A-Za-z0-9-]+\\(?:\\[bot\\]\\)?\\'" user)
             user)))))

(defun mu4e-avatars--identity-for-message (msg)
  "Return the avatar identity for MSG.
Also remembers GitHub actors by message-id so the headers list can
use their avatars after a message has been viewed once."
  (let* ((from (car (mu4e-message-field msg :from)))
         (email (and from (mu4e-contact-email from)))
         (name (and from (mu4e-contact-name from)))
         (github (mu4e-avatars--github-sender msg)))
    (when github
      (when-let* ((id (mu4e-message-field msg :message-id)))
        (puthash id github mu4e-avatars--github-message->user)))
    (mu4e-avatars-identity-create email name github)))

;;; Message view

(defun mu4e-avatars--buffer-has-avatar-p ()
  "Return non-nil when the current buffer already shows an avatar."
  (seq-some (lambda (overlay) (overlay-get overlay 'mu4e-avatars))
            (overlays-in (point-min) (point-max))))

(defun mu4e-avatars--from-value-start ()
  "Return the position of the From value, or nil."
  (save-excursion
    (goto-char (point-min))
    (when (re-search-forward "^From:[ \t]*" nil t)
      (point))))

(defun mu4e-avatars--update-headers-rows (identity)
  "Refresh headers rows that share IDENTITY's avatar."
  (when-let* ((headers (get-buffer "*mu4e-headers*"))
              (key (mu4e-avatars-identity-key identity)))
    (with-current-buffer headers
      (let ((inhibit-read-only t)
            (changed nil))
        (save-excursion
          (goto-char (point-min))
          (while (not (eobp))
            (let ((row-msg (get-text-property (point) 'msg)))
              (when row-msg
                (let* ((from (car (mu4e-message-field row-msg :from)))
                       (email (and from (mu4e-contact-email from)))
                       (name (and from (mu4e-contact-name from)))
                       (github
                        (and (mu4e-avatars--github-notification-email-p email)
                             (gethash (mu4e-message-field row-msg :message-id)
                                      mu4e-avatars--github-message->user)))
                       (row-identity
                        (mu4e-avatars-identity-create email nil github)))
                  (when (equal key (mu4e-avatars-identity-key row-identity))
                    (let* ((bol (line-beginning-position))
                           (eol (line-end-position))
                           (pos (save-excursion
                                  (goto-char bol)
                                  (search-forward mu4e-avatars--placeholder
                                                  eol t)))
                           (image (and pos (mu4e-avatars--headers-image
                                            email name github))))
                      (when (and pos image)
                        (put-text-property (1- pos) pos 'display image)
                        (setq changed t)))))))
            (forward-line 1))
          (when changed
            ;; Refresh immediately; no user input is required.
            (force-window-update (current-buffer))))))))

(defun mu4e-avatars--insert-for-message (msg)
  "Insert a sender avatar for MSG into the From line."
  (let* ((identity (mu4e-avatars--identity-for-message msg))
         (email (mu4e-avatars-identity-email identity))
         (name (mu4e-avatars-identity-name identity)))
    (when (and email
               (display-graphic-p)
               (mu4e-avatars--from-value-start)
               (not (mu4e-avatars--buffer-has-avatar-p)))
      (let* ((buffer (current-buffer))
             overlay cached)
        (let ((inhibit-read-only t))
          (save-excursion
            (goto-char (mu4e-avatars--from-value-start))
            (let ((start (point)))
              ;; The object replacement character is not whitespace, so
              ;; mu4e's header alignment never consumes it.
              (insert mu4e-avatars--placeholder " ")
              (setq overlay (make-overlay start (1+ start))))))
        (overlay-put overlay 'mu4e-avatars email)
        (overlay-put overlay 'help-echo
                     (if name (format "%s <%s>" name email) email))
        ;; Show initials immediately, then ask the resolver.  When the
        ;; image is already cached the resolver returns it directly (the
        ;; callback is only used for pending resolutions).
        (overlay-put overlay 'display
                     (or (mu4e-avatars-initials email name) ""))
        (setq cached
              (mu4e-avatars-resolve
               identity
               (lambda (image)
                 (when (and image (buffer-live-p buffer)
                            (overlay-buffer overlay))
                   (with-current-buffer buffer
                     (overlay-put overlay 'display image)
                     (force-window-update buffer))
                   (mu4e-avatars--update-headers-rows identity)))))
        (when cached
          (overlay-put overlay 'display cached))
        (mu4e-avatars--update-headers-rows identity)))))

(defun mu4e-avatars--view-hook ()
  "Add the sender avatar to the current mu4e view buffer."
  (when (bound-and-true-p mu4e--view-message)
    (condition-case err
        (mu4e-avatars--insert-for-message mu4e--view-message)
      (error (mu4e-avatars--message "view hook failed: %S" err)))))

;;; Headers list

(defun mu4e-avatars--headers-scan-actors ()
  "Asynchronously learn GitHub actors for visible notification rows.
Note: `mu4e-headers-found-hook' runs outside the headers buffer, so
the buffer is looked up explicitly."
  (when mu4e-avatars-headers-mode
    (when-let* ((headers (or (and (fboundp 'mu4e-get-headers-buffer)
                                  (mu4e-get-headers-buffer))
                             (get-buffer "*mu4e-headers*"))))
      (with-current-buffer headers
        (let (rows identities)
          (save-excursion
            (goto-char (point-min))
            (while (not (eobp))
              (let* ((msg (get-text-property (point) 'msg))
                     (from (and msg (car (mu4e-message-field msg :from))))
                     (email (and from (mu4e-contact-email from)))
                     (name (and from (mu4e-contact-name from)))
                     (id (and msg (mu4e-message-field msg :message-id)))
                     (path (and msg (mu4e-message-field msg :path))))
                (when (and msg email)
                  (if (mu4e-avatars--github-notification-email-p email)
                      (let ((github (and id
                                         (gethash id
                                                  mu4e-avatars--github-message->user))))
                        (if (and id path (null github))
                            ;; Unknown actor: needs the batch header scan.
                            (push (list path id name) rows)
                          ;; Known actor: still enqueue so a missing image
                          ;; (new cache key, cleared cache) is fetched.
                          (when github
                            (push (mu4e-avatars-identity-create
                                   email name github)
                                  identities))))
                    ;; Non-GitHub senders are known immediately.
                    (push (mu4e-avatars-identity-create email name)
                          identities))))
              (forward-line 1)))
          (when (and mu4e-avatars-headers-prefetch identities)
            (mu4e-avatars-prefetch
             identities
             (lambda (identity _image)
               (mu4e-avatars--update-headers-rows identity))))
          (when rows
            (mu4e-avatars--start-actor-scan (nreverse rows))))))))

(defun mu4e-avatars--start-actor-scan (rows)
  "Run one grep over ROWS to read their `X-GitHub-Sender' headers.
ROWS is a list of (PATH MESSAGE-ID NAME)."
  (when (executable-find "grep")
    (when (process-live-p mu4e-avatars--actor-scan-process)
      (delete-process mu4e-avatars--actor-scan-process))
    (let ((info (make-hash-table :test #'equal))
          (buffer (generate-new-buffer " *mu4e-avatars-actors*")))
      (dolist (row rows)
        (puthash (car row) row info))
      (setq mu4e-avatars--actor-scan-process
            (make-process
             :name "mu4e-avatars-actors"
             :buffer buffer
             :noquery t
             :command (append (list "grep" "-m1" "-i" "-H"
                                    "^X-GitHub-Sender:")
                              (mapcar #'car rows))
             :sentinel
             (lambda (process _event)
               (when (memq (process-status process) '(exit signal))
                 (mu4e-avatars--apply-actor-scan buffer info)
                 (when (buffer-live-p buffer)
                   (kill-buffer buffer)))))))))

(defun mu4e-avatars--apply-actor-scan (buffer info)
  "Parse actor scan output in BUFFER and refresh matching rows.
INFO maps paths to (PATH MESSAGE-ID NAME)."
  (let ((identities nil)
        (case-fold-search t))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (goto-char (point-min))
        (while (not (eobp))
          (let ((line (buffer-substring-no-properties
                       (line-beginning-position) (line-end-position))))
            ;; grep -H prints "PATH:X-GitHub-Sender: LOGIN".  The path
            ;; group is greedy because paths may contain colons.
            (when (string-match
                   "\\`\\(.*\\):X-GitHub-Sender:[ \t]*\\(.+\\)\\'" line)
              (let* ((path (match-string 1 line))
                     (user (string-trim (match-string 2 line)))
                     (row (gethash path info)))
                (when (and row
                           (string-match-p
                            "\\`[A-Za-z0-9-]+\\(?:\\[bot\\]\\)?\\'" user))
                  (puthash (nth 1 row) user
                           mu4e-avatars--github-message->user)
                  (push (mu4e-avatars-identity-create
                         "notifications@github.com" (nth 2 row) user)
                        identities)))))
          (forward-line 1))))
    (let ((seen (make-hash-table :test #'equal))
          (pending nil))
      (dolist (identity identities)
        (let ((key (mu4e-avatars-identity-key identity)))
          (unless (gethash key seen)
            (puthash key t seen)
            ;; Cached actors refresh immediately.
            (mu4e-avatars--update-headers-rows identity)
            (push identity pending))))
      (when (and mu4e-avatars-headers-prefetch pending)
        (mu4e-avatars-prefetch
         (nreverse pending)
         (lambda (identity _image)
           (mu4e-avatars--update-headers-rows identity)))))))

(defun mu4e-avatars--headers-image (email &optional name github)
  "Return a headers-sized avatar for EMAIL, NAME and optional GITHUB.
Only local/cached images and initials are used; the headers list
never triggers network requests.  For GitHub notifications without
a known actor the email-keyed cache is skipped, since it could only
be the generic GitHub favicon."
  (or (mu4e-avatars--local-image email mu4e-avatars-headers-size)
      (let ((key (if github
                     (mu4e-avatars-identity-key
                      (mu4e-avatars-identity-create email nil github))
                   (mu4e-avatars--key email))))
        (unless (and (null github)
                     (mu4e-avatars--github-notification-email-p email))
          (mu4e-avatars-image-from-file
           (mu4e-avatars--cache-file key)
           mu4e-avatars-headers-size)))
      (mu4e-avatars-initials email name mu4e-avatars-headers-size)))

(defun mu4e-avatars--headers-from-value (orig msg field)
  "Prepend an avatar to the `:from' field value.
ORIG is the original `mu4e~headers-field-value'; MSG and FIELD are
passed through unchanged."
  (let ((value (funcall orig msg field)))
    (if (not (and (eq field :from) (display-graphic-p)))
        value
      (let* ((from (car (mu4e-message-field msg :from)))
             (email (and from (mu4e-contact-email from)))
             (name (and from (mu4e-contact-name from)))
             (github
              (and (mu4e-avatars--github-notification-email-p email)
                   (gethash (mu4e-message-field msg :message-id)
                            mu4e-avatars--github-message->user)))
             (image (and email
                         (mu4e-avatars--headers-image email name github))))
        (if image
            (concat (propertize mu4e-avatars--placeholder 'display image)
                    " " value)
          value)))))

(defun mu4e-avatars--headers-enable ()
  "Advise mu4e's headers field renderer."
  (unless (advice-member-p #'mu4e-avatars--headers-from-value
                           'mu4e~headers-field-value)
    (advice-add 'mu4e~headers-field-value :around
                #'mu4e-avatars--headers-from-value)))

(defun mu4e-avatars--headers-disable ()
  "Remove the headers field advice."
  (advice-remove 'mu4e~headers-field-value
                 #'mu4e-avatars--headers-from-value))

;;; Modes

;;;###autoload
(define-minor-mode mu4e-avatars-mode
  "Show sender avatars in mu4e message views."
  :global t
  :lighter nil
  :group 'mu4e-avatars
  (if mu4e-avatars-mode
      (add-hook 'mu4e-view-rendered-hook #'mu4e-avatars--view-hook)
    (remove-hook 'mu4e-view-rendered-hook #'mu4e-avatars--view-hook)))

;;;###autoload
(define-minor-mode mu4e-avatars-headers-mode
  "Show sender avatars in the From column of mu4e's headers list.
Only local/cached images and generated initials are used; the list
does not trigger network requests."
  :global t
  :lighter nil
  :group 'mu4e-avatars
  (if mu4e-avatars-headers-mode
      (progn
        (mu4e-avatars--headers-enable)
        (add-hook 'mu4e-headers-found-hook
                  #'mu4e-avatars--headers-scan-actors))
    (remove-hook 'mu4e-headers-found-hook
                 #'mu4e-avatars--headers-scan-actors)
    (mu4e-avatars-cancel-prefetch)
    (mu4e-avatars--headers-disable)))

(provide 'mu4e-avatars-mu4e)
;;; mu4e-avatars-mu4e.el ends here
