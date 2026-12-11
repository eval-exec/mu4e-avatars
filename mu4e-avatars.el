;;; mu4e-avatars.el --- Show sender avatars in mu4e  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Eval Exec

;; Author: Eval Exec <execvy@gmail.com>
;; URL: https://github.com/eval-exec/mu4e-avatars
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1"))
;; Keywords: mail, convenience, images
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is not part of GNU Emacs.

;; mu4e-avatars is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.
;;
;; mu4e-avatars is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with mu4e-avatars.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Display a sender avatar in the mu4e message view.
;;
;; Avatars are resolved by an ordered chain of providers:
;;
;;   local   - an image configured in `mu4e-avatars-local-avatars'
;;   gravatar - gravatar.com, looked up by MD5 of the address
;;   favicon  - the sender's email domain, via a favicon service
;;   initials - a locally generated coloured monogram (always works)
;;
;; Resolution happens asynchronously: the view is rendered immediately with
;; generated initials (or nothing), and the real image is swapped in when it
;; arrives.  Downloaded images are cached on disk, so a sender is fetched at
;; most once.  Nothing blocks the UI at any point.
;;
;; Sets `mu4e-avatars-mode' after mu4e has loaded:
;;
;;   (with-eval-after-load 'mu4e
;;     (mu4e-avatars-mode 1))
;;
;; See README.md for the privacy consequences of the network providers.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'url)
(require 'svg)

(declare-function mu4e-message-field "mu4e-message" (msg field))
(declare-function mu4e-contact-name "mu4e-contacts" (contact))
(declare-function mu4e-contact-email "mu4e-contacts" (contact))

(defvar mu4e--view-message)
(defvar mu4e-view-rendered-hook)

(defgroup mu4e-avatars nil
  "Sender avatars in the mu4e message view."
  :group 'mail
  :prefix "mu4e-avatars-")

(defcustom mu4e-avatars-size 48
  "Avatar width and height, in pixels."
  :type 'integer)

(defcustom mu4e-avatars-providers '(local gravatar favicon initials)
  "Ordered list of avatar providers.

Each provider is tried in turn until one yields an image:

  `local'    an image from `mu4e-avatars-local-avatars' (no network)
  `gravatar' gravatar.com, keyed by MD5 of the sender address
  `favicon'  the sender's domain, via `mu4e-avatars-favicon-url'
  `initials' a generated coloured monogram (no network)

Remove the network providers to disable all external requests."
  :type '(repeat (choice (const local)
                         (const gravatar)
                         (const favicon)
                         (const initials))))

(defcustom mu4e-avatars-local-avatars nil
  "Alist of sender addresses to local image files.

Keys are exact addresses, or regular expressions matched against the
lowercased address.  Example:

  ((\"boss@example.com\" . \"~/pictures/boss.png\")
   (\"@example\\\\.com$\" . \"~/pictures/company.png\"))"
  :type '(alist :key-type (string :tag "Address or regexp")
                :value-type (file :tag "Image file")))

(defcustom mu4e-avatars-gravatar-url
  "https://gravatar.com/avatar/%s?s=%d&d=404"
  "URL template for Gravatar lookups.
The first %s is the MD5 of the address, the %d the requested size.
`d=404' makes Gravatar answer 404 when an address has no avatar,
so the next provider can be tried."
  :type 'string)

(defcustom mu4e-avatars-favicon-url
  "https://www.google.com/s2/favicons?domain=%s&sz=%d"
  "URL template for domain favicons.
The first %s is the email domain, the %d the requested size.
The default service returns PNG images, which Emacs can display
without external image libraries."
  :type 'string)

(defcustom mu4e-avatars-cache-dir
  (expand-file-name "mu4e-avatars/" (or (bound-and-true-p user-cache-directory)
                                        (locate-user-emacs-file "cache/")))
  "Directory where downloaded avatars are cached."
  :type 'directory)

(defcustom mu4e-avatars-negative-cache-ttl 86400
  "Seconds to remember that no avatar was found for an address.
Set to nil to retry on every lookup."
  :type '(choice (const :tag "Always retry" nil) integer))

(defcustom mu4e-avatars-user-agent "mu4e-avatars/0.1"
  "User-Agent header sent with avatar requests."
  :type 'string)

(defcustom mu4e-avatars-verbose nil
  "When non-nil, log avatar resolution errors."
  :type 'boolean)

(defconst mu4e-avatars--palette
  '("#1f77b4" "#d62728" "#2ca02c" "#9467bd" "#ff7f0e"
    "#17becf" "#8c564b" "#e377c2" "#bcbd22" "#7f7f7f")
  "Background colours for generated initials.")

(defvar mu4e-avatars--cache (make-hash-table :test #'equal)
  "In-memory avatar cache.
Maps an address key to a plist with `:state' (`ready', `fetching' or
`missing'), `:image', `:expires' and `:callbacks'.")

;;; Helpers

(defun mu4e-avatars--normalize (email)
  "Return EMAIL lowercased and trimmed."
  (string-trim (downcase email)))

(defun mu4e-avatars--key (email)
  "Return the cache key for EMAIL."
  (md5 (mu4e-avatars--normalize email)))

(defun mu4e-avatars--cache-file (key)
  "Return the cache file name for KEY."
  (expand-file-name (concat key ".png") mu4e-avatars-cache-dir))

(defun mu4e-avatars--domain (email)
  "Return the domain part of EMAIL, or nil."
  (let ((domain (cadr (split-string (mu4e-avatars--normalize email) "@"))))
    (and domain (not (string-empty-p domain)) domain)))

(defun mu4e-avatars--message (format-string &rest args)
  "Log a message when `mu4e-avatars-verbose' is set."
  (when mu4e-avatars-verbose
    (apply #'message (concat "mu4e-avatars: " format-string) args)))

(defun mu4e-avatars--load-image (file)
  "Load FILE as a scaled avatar image, or return nil."
  (when (and file (stringp file) (file-readable-p file))
    (condition-case err
        (create-image file nil nil
                      :width mu4e-avatars-size
                      :height mu4e-avatars-size
                      :ascent 'center)
      (error
       (mu4e-avatars--message "cannot load %s: %S" file err)
       nil))))

;;; Initials

(defun mu4e-avatars--initials-text (email &optional name)
  "Return one or two initials for NAME, falling back to EMAIL."
  (let ((name (and name (string-trim name))))
    (if (and name (not (string-empty-p name)))
        (let* ((words (seq-filter (lambda (word) (not (string-empty-p word)))
                                  (split-string name "[[:space:]]+")))
               (letters (mapconcat (lambda (word) (substring word 0 1))
                                   (seq-take words 2) "")))
          (if (string-empty-p letters)
              (mu4e-avatars--initials-text email nil)
            (upcase letters)))
      (let ((local (car (split-string (mu4e-avatars--normalize email) "@"))))
        (upcase (if (and local (not (string-empty-p local)))
                    (substring local 0 1)
                  "?"))))))

(defun mu4e-avatars--color (email)
  "Return a stable background colour for EMAIL."
  (let ((number (string-to-number (substring (md5 (mu4e-avatars--normalize email))
                                             0 8)
                                  16)))
    (nth (mod number (length mu4e-avatars--palette))
         mu4e-avatars--palette)))

(defun mu4e-avatars-initials (email &optional name)
  "Return an initials image for EMAIL and optional NAME.
Returns nil when Emacs lacks SVG support."
  (when (image-type-available-p 'svg)
    (let* ((size (float mu4e-avatars-size))
           (svg (svg-create size size)))
      (svg-circle svg (/ size 2) (/ size 2) (/ size 2)
                  :fill (mu4e-avatars--color email))
      (svg-text svg (mu4e-avatars--initials-text email name)
                :x (/ size 2) :y (/ size 2)
                :text-anchor "middle"
                :dominant-baseline "central"
                :font-size (* size 0.45)
                :font-family "sans-serif"
                :fill "white")
      (svg-image svg :ascent 'center))))

;;; Provider chain

(defun mu4e-avatars--local-image (email)
  "Return the configured local avatar image for EMAIL, or nil."
  (let* ((address (mu4e-avatars--normalize email))
         (entry (or (assoc address mu4e-avatars-local-avatars)
                    (seq-find
                     (lambda (candidate)
                       (condition-case nil
                           (string-match-p (car candidate) address)
                         (error nil)))
                     mu4e-avatars-local-avatars))))
    (and entry (mu4e-avatars--load-image (cdr entry)))))

(defun mu4e-avatars--try-providers (email key providers)
  "Try PROVIDERS in order to resolve an avatar for EMAIL under KEY."
  (if (null providers)
      (mu4e-avatars--finish key nil 'missing)
    (pcase (car providers)
      ('local
       (if-let* ((image (mu4e-avatars--local-image email)))
           (mu4e-avatars--finish key image 'ready)
         (mu4e-avatars--try-providers email key (cdr providers))))
      ('initials
       (if-let* ((image (mu4e-avatars-initials email)))
           (mu4e-avatars--finish key image 'ready)
         (mu4e-avatars--try-providers email key (cdr providers))))
      ('gravatar
       (mu4e-avatars--fetch
        (format mu4e-avatars-gravatar-url key (* 2 mu4e-avatars-size))
        key
        (lambda (file)
          (if-let* ((image (mu4e-avatars--load-image file)))
              (mu4e-avatars--finish key image 'ready)
            (mu4e-avatars--try-providers email key (cdr providers))))))
      ('favicon
       (if-let* ((domain (mu4e-avatars--domain email)))
           (mu4e-avatars--fetch
            (format mu4e-avatars-favicon-url domain (* 2 mu4e-avatars-size))
            key
            (lambda (file)
              (if-let* ((image (mu4e-avatars--load-image file)))
                  (mu4e-avatars--finish key image 'ready)
                (mu4e-avatars--try-providers email key (cdr providers)))))
         (mu4e-avatars--try-providers email key (cdr providers))))
      (_ (mu4e-avatars--try-providers email key (cdr providers))))))

(defun mu4e-avatars--finish (key image state)
  "Store IMAGE for KEY with STATE and run pending callbacks."
  (let* ((entry (gethash key mu4e-avatars--cache))
         (callbacks (plist-get entry :callbacks)))
    (puthash key (list :state state
                       :image image
                       :expires (and (eq state 'missing)
                                     mu4e-avatars-negative-cache-ttl
                                     (+ (float-time)
                                        mu4e-avatars-negative-cache-ttl)))
             mu4e-avatars--cache)
    (dolist (callback callbacks)
      (condition-case err
          (funcall callback image)
        (error (mu4e-avatars--message "callback failed: %S" err))))))

(defun mu4e-avatars--refresh (email key callback)
  "Start resolving EMAIL under KEY, calling CALLBACK when done."
  (puthash key (list :state 'fetching
                     :callbacks (and callback (list callback)))
           mu4e-avatars--cache)
  (mu4e-avatars--try-providers email key
                               (copy-sequence mu4e-avatars-providers)))

;;; Fetching

(defun mu4e-avatars--store-response (file)
  "Store the current URL response body in FILE.
Return FILE when data was written, nil otherwise."
  (goto-char (point-min))
  (when (re-search-forward "\r?\n\r?\n" nil t)
    (let ((data (buffer-substring-no-properties (point) (point-max))))
      (when (> (length data) 0)
        (make-directory (file-name-directory file) t)
        (let ((coding-system-for-write 'no-conversion))
          (with-temp-file file
            (set-buffer-multibyte nil)
            (insert data)))
        file))))

(defun mu4e-avatars--fetch (url key callback)
  "Fetch URL asynchronously, storing the image in KEY's cache file.
Call CALLBACK with the file name on success, nil on failure."
  (let ((destination (mu4e-avatars--cache-file key))
        (url-request-extra-headers
         `(("User-Agent" . ,mu4e-avatars-user-agent))))
    (condition-case err
        (url-retrieve
         url
         (lambda (status)
           (let ((file nil))
             (unless (plist-get status :error)
               (setq file (mu4e-avatars--store-response destination)))
             (when (buffer-live-p (current-buffer))
               (kill-buffer (current-buffer)))
             (funcall callback file)))
         nil t)
      (error
       (mu4e-avatars--message "fetch failed for %s: %S" url err)
       (funcall callback nil)))))

;;; Public API

(defun mu4e-avatars-get (email &optional callback)
  "Return an avatar image for EMAIL, or nil.

When no image is cached yet, resolution starts in the background and
CALLBACK is called with the resulting image (or nil) when it finishes.
CALLBACK may run in any buffer; guard it with `with-current-buffer'."
  (when (and email (string-match-p "@" email))
    (let* ((key (mu4e-avatars--key email))
           (entry (gethash key mu4e-avatars--cache)))
      (pcase (plist-get entry :state)
        ('ready (plist-get entry :image))
        ('fetching
         (when callback
           (plist-put entry :callbacks
                      (append (plist-get entry :callbacks) (list callback)))
           (puthash key entry mu4e-avatars--cache))
         nil)
        ('missing
         (if (and (plist-get entry :expires)
                  (< (float-time) (plist-get entry :expires)))
             nil
           (mu4e-avatars--refresh email key callback)
           nil))
        (_
         (if-let* ((image (mu4e-avatars--load-image
                           (mu4e-avatars--cache-file key))))
             (progn (puthash key (list :state 'ready :image image)
                             mu4e-avatars--cache)
                    image)
           (mu4e-avatars--refresh email key callback)
           nil))))))

(defun mu4e-avatars-clear-cache ()
  "Forget all cached avatars."
  (interactive)
  (clrhash mu4e-avatars--cache)
  (when (file-directory-p mu4e-avatars-cache-dir)
    (dolist (file (directory-files mu4e-avatars-cache-dir t
                                   "\\`[0-9a-f]+\\.[a-z]+\\'"))
      (ignore-errors (delete-file file))))
  (when (called-interactively-p 'interactive)
    (message "mu4e-avatars: cache cleared")))

;;; mu4e integration

(defun mu4e-avatars--header-end ()
  "Return the position just after the header block in the current buffer."
  (save-excursion
    (goto-char (point-min))
    (while (and (not (eobp))
                (looking-at "^[[:alpha:]][[:alnum:]-]*:"))
      (forward-line 1)
      (while (and (not (eobp)) (looking-at "^[ \t]"))
        (forward-line 1)))
    (point)))

(defun mu4e-avatars--buffer-has-avatar-p ()
  "Return non-nil when the current buffer already shows an avatar."
  (seq-some (lambda (overlay) (overlay-get overlay 'mu4e-avatars))
            (overlays-in (point-min) (point-max))))

(defun mu4e-avatars--insert-for-message (msg)
  "Insert a sender avatar for MSG at the end of the header block."
  (let* ((from (car (mu4e-message-field msg :from)))
         (email (and from (mu4e-contact-email from)))
         (name (and from (mu4e-contact-name from))))
    (when (and email (not (mu4e-avatars--buffer-has-avatar-p)))
      (let* ((buffer (current-buffer))
             (placeholder (or (mu4e-avatars-initials email name) ""))
             overlay)
        (let ((inhibit-read-only t))
          (save-excursion
            (goto-char (mu4e-avatars--header-end))
            (let ((start (point)))
              (insert " \n")
              (setq overlay (make-overlay start (1+ start))))))
        (overlay-put overlay 'mu4e-avatars email)
        (overlay-put overlay 'display placeholder)
        (overlay-put overlay 'help-echo
                     (if name (format "%s <%s>" name email) email))
        (mu4e-avatars-get
         email
         (lambda (image)
           (when (and image (buffer-live-p buffer) (overlay-buffer overlay))
             (with-current-buffer buffer
               (overlay-put overlay 'display image)
               (force-window-update buffer)))))))))

(defun mu4e-avatars--view-hook ()
  "Add the sender avatar to the current mu4e view buffer."
  (when (bound-and-true-p mu4e--view-message)
    (condition-case err
        (mu4e-avatars--insert-for-message mu4e--view-message)
      (error (mu4e-avatars--message "view hook failed: %S" err)))))

;;;###autoload
(define-minor-mode mu4e-avatars-mode
  "Show sender avatars in mu4e message views."
  :global t
  :lighter nil
  :group 'mu4e-avatars
  (if mu4e-avatars-mode
      (add-hook 'mu4e-view-rendered-hook #'mu4e-avatars--view-hook)
    (remove-hook 'mu4e-view-rendered-hook #'mu4e-avatars--view-hook)))

(provide 'mu4e-avatars)
;;; mu4e-avatars.el ends here
