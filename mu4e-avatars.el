;;; mu4e-avatars.el --- Show sender avatars in mu4e  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Eval Exec

;; Author: Eval Exec <execvy@gmail.com>
;; URL: https://github.com/eval-exec/mu4e-avatars
;; Version: 0.4.2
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
(require 'image)
(require 'mail-utils)
(require 'seq)
(require 'subr-x)
(require 'url)
(require 'url-util)
(require 'svg)

(declare-function mu4e-message-field "mu4e-message" (msg field))
(declare-function mu4e-contact-name "mu4e-contacts" (contact))
(declare-function mu4e-contact-email "mu4e-contacts" (contact))
(declare-function mu4e~headers-field-value "mu4e-headers" (msg field))

(defvar mu4e--view-message)
(defvar mu4e-view-rendered-hook)

(defgroup mu4e-avatars nil
  "Sender avatars in the mu4e message view."
  :group 'mail
  :prefix "mu4e-avatars-")

(defcustom mu4e-avatars-size 'auto
  "Avatar width and height, in pixels, or `auto' for the line height.
Matching the line height keeps the avatar from making the line
taller."
  :type '(choice integer (const :tag "Match line height" auto)))

(defcustom mu4e-avatars-headers-size 'auto
  "Avatar size for the headers list, in pixels or `auto'.
`auto' matches the line height, so header rows keep their height."
  :type '(choice integer (const :tag "Match line height" auto)))

(defcustom mu4e-avatars-providers '(local github gravatar favicon initials)
  "Ordered list of avatar providers.

Each provider is tried in turn until one yields an image:

  `local'    an image from `mu4e-avatars-local-avatars' (no network)
  `github'   the actor of a GitHub notification, by username from the
             `X-GitHub-Sender' header (no-ops for other mail)
  `gravatar' gravatar.com, keyed by MD5 of the sender address
  `favicon'  the sender's domain, via `mu4e-avatars-favicon-url'
  `initials' a generated coloured monogram (no network)

Remove the network providers to disable all external requests."
  :type '(repeat (choice (const local)
                         (const github)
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

(defcustom mu4e-avatars-github-url
  "https://avatars.githubusercontent.com/%s?v=4&s=%d"
  "URL template for GitHub user avatars.
The first %s is the URL-encoded login from the notification's
`X-GitHub-Sender' header, the %d the requested size.  The avatars
host is used instead of `github.com/<login>.png' because it also
serves app bots whose login ends in `[bot]'."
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

(defcustom mu4e-avatars-fetcher 'auto
  "How avatar requests are performed.

`auto'    use curl when it is available, otherwise `url-retrieve'
`curl'    run curl as a child process: DNS, TLS and HTTP all happen
          outside Emacs, so the main thread never blocks
`url'     use `url-retrieve' in-process (simple, but hostname
          resolution happens on the main thread)"
  :type '(choice (const :tag "Prefer curl, fall back to url" auto)
                 (const :tag "curl child process" curl)
                 (const :tag "url-retrieve in-process" url)))

(defcustom mu4e-avatars-verbose nil
  "When non-nil, log avatar resolution errors."
  :type 'boolean)

(defconst mu4e-avatars--palette
  '("#1f77b4" "#d62728" "#2ca02c" "#9467bd" "#ff7f0e"
    "#17becf" "#8c564b" "#e377c2" "#bcbd22" "#7f7f7f")
  "Background colours for generated initials.")

(defconst mu4e-avatars--placeholder "￼"
  "Object replacement character used as the avatar placeholder.
It is not whitespace, so mu4e's own header alignment leaves it
alone, and it is replaced visually by the image.")

(defvar mu4e-avatars--cache (make-hash-table :test #'equal)
  "In-memory avatar cache.
Maps an address key to a plist with `:state' (`ready', `fetching' or
`missing'), `:image', `:expires' and `:callbacks'.")

(defvar mu4e-avatars--github-message->user (make-hash-table :test #'equal)
  "Map message-id to GitHub actor, learned when a message is viewed.")

;;; Helpers

(defun mu4e-avatars--normalize (email)
  "Return EMAIL lowercased and trimmed."
  (string-trim (downcase email)))

(defun mu4e-avatars--key (email)
  "Return the cache key for EMAIL."
  (md5 (mu4e-avatars--normalize email)))

(defun mu4e-avatars--github-notification-email-p (email)
  "Return non-nil when EMAIL is GitHub's notification sender."
  (and email (string= (downcase email) "notifications@github.com")))

(defun mu4e-avatars--identity-key (identity)
  "Return the cache key for IDENTITY.
GitHub notification actors are keyed by username, so different
commenters on the same repository do not share an avatar."
  (md5 (if-let* ((user (plist-get identity :github)))
           (concat "github:" (downcase user))
         (mu4e-avatars--normalize (or (plist-get identity :email) "")))))

(defun mu4e-avatars--cache-file (key)
  "Return the cache file name for KEY."
  (expand-file-name (concat key ".png") mu4e-avatars-cache-dir))

(defun mu4e-avatars--domain (email)
  "Return the domain part of EMAIL, or nil."
  (let ((domain (cadr (split-string (mu4e-avatars--normalize email) "@"))))
    (and domain (not (string-empty-p domain)) domain)))

(defun mu4e-avatars--favicon-domains (email)
  "Return favicon candidate domains for EMAIL, most specific first.
Sending subdomains such as `send.example.com' usually have no
favicon of their own, so parent domains are included (at most
three candidates)."
  (when-let* ((domain (mu4e-avatars--domain email)))
    (let (domains)
      (let ((parts (split-string domain "\\.")))
        (while (and parts (>= (length parts) 2))
          (push (string-join parts ".") domains)
          (setq parts (cdr parts))))
      (seq-take (nreverse domains) 3))))

(defun mu4e-avatars--message (format-string &rest args)
  "Log a message when `mu4e-avatars-verbose' is set."
  (when mu4e-avatars-verbose
    (apply #'message (concat "mu4e-avatars: " format-string) args)))

(defun mu4e-avatars--request-size ()
  "Return the remote image size to request.
Requesting at least 64 px gets sharper source images; Emacs then
scales them down to the line height."
  (max 64 (* 2 (mu4e-avatars--pixel-size mu4e-avatars-size))))

(defun mu4e-avatars--pixel-size (size)
  "Resolve SIZE to a pixel count.
SIZE is a number or `auto'; `auto' means the current line height."
  (if (numberp size)
      size
    ;; `default-line-height' signals in batch/terminal frames.
    (let ((height (condition-case nil
                      (and (fboundp 'default-line-height)
                           (default-line-height))
                    (error nil))))
      (if (and (integerp height) (> height 1)) height 16))))

(defun mu4e-avatars--load-image (file &optional size)
  "Load FILE as a scaled avatar image, or return nil.
SIZE overrides `mu4e-avatars-size'.  Images are scaled by an
explicit factor rather than `:width'/`:height' so the result is
exactly SIZE pixels high, matching the line height even on frames
with a non-72 DPI where integer sizes are treated as points."
  (when (and file (stringp file) (file-readable-p file))
    (let ((pixels (mu4e-avatars--pixel-size (or size mu4e-avatars-size))))
      (condition-case err
          ;; Cache files are named .png, but servers sometimes serve JPEG
          ;; (GitHub avatars do), so detect the type from the content.
          (let* ((type (condition-case nil
                           (image-type-from-file-header file)
                         (error nil)))
                 (base (create-image file type nil :scale 1.0))
                 ;; `image-size' needs a window system; fall back to the
                 ;; plain pixel dimensions in batch (tests, daemons).
                 (dims (condition-case nil (image-size base t) (error nil))))
            (if (and dims (> (max (car dims) (cdr dims)) 0))
                (let* ((intrinsic (float (max (car dims) (cdr dims))))
                       (scale (/ pixels intrinsic)))
                  (create-image file type nil :scale scale :ascent 'center))
              (create-image file type nil
                            :width pixels :height pixels :ascent 'center)))
        (error
         (mu4e-avatars--message "cannot load %s: %S" file err)
         nil)))))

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

(defun mu4e-avatars-initials (email &optional name size)
  "Return an initials image for EMAIL and optional NAME.
SIZE overrides `mu4e-avatars-size'.  Returns nil when Emacs lacks
SVG support."
  (when (image-type-available-p 'svg)
    (let* ((size (float (mu4e-avatars--pixel-size (or size mu4e-avatars-size))))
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
      (svg-image svg :scale 1.0 :ascent 'center))))

;;; Provider chain

(defun mu4e-avatars--local-image (email &optional size)
  "Return the configured local avatar image for EMAIL, or nil.
SIZE overrides `mu4e-avatars-size'."
  (let* ((address (mu4e-avatars--normalize email))
         (entry (or (assoc address mu4e-avatars-local-avatars)
                    (seq-find
                     (lambda (candidate)
                       (condition-case nil
                           (string-match-p (car candidate) address)
                         (error nil)))
                     mu4e-avatars-local-avatars))))
    (and entry (mu4e-avatars--load-image (cdr entry) size))))

(defun mu4e-avatars--try-favicons (identity key domains next)
  "Try favicons for DOMAINS in order, calling NEXT when all fail.
IDENTITY describes the sender; KEY is the cache entry."
  (if (null domains)
      (funcall next)
    (mu4e-avatars--fetch
     (format mu4e-avatars-favicon-url (car domains)
             (mu4e-avatars--request-size))
     key
     (lambda (file)
       (if-let* ((image (mu4e-avatars--load-image file)))
           (mu4e-avatars--finish key image 'ready)
         (mu4e-avatars--try-favicons identity key (cdr domains) next))))))

(defun mu4e-avatars--try-providers (identity key providers)
  "Try PROVIDERS in order to resolve an avatar for IDENTITY under KEY."
  (if (null providers)
      (mu4e-avatars--finish key nil 'missing)
    (let ((email (plist-get identity :email))
          (name (plist-get identity :name)))
      (pcase (car providers)
        ('local
         (if-let* ((image (mu4e-avatars--local-image email)))
             (mu4e-avatars--finish key image 'ready)
           (mu4e-avatars--try-providers identity key (cdr providers))))
        ('github
         ;; Only GitHub notification mail carries :github in its identity.
         (if-let* ((user (plist-get identity :github)))
             (mu4e-avatars--fetch
              (format mu4e-avatars-github-url (url-hexify-string user)
                      (mu4e-avatars--request-size))
              key
              (lambda (file)
                (if-let* ((image (mu4e-avatars--load-image file)))
                    (mu4e-avatars--finish key image 'ready)
                  (mu4e-avatars--try-providers
                   identity key (cdr providers)))))
           (mu4e-avatars--try-providers identity key (cdr providers))))
        ('initials
         (if-let* ((image (mu4e-avatars-initials email name)))
             (mu4e-avatars--finish key image 'ready)
           (mu4e-avatars--try-providers identity key (cdr providers))))
        ('gravatar
         (mu4e-avatars--fetch
          (format mu4e-avatars-gravatar-url
                  (mu4e-avatars--key email) (mu4e-avatars--request-size))
          key
          (lambda (file)
            (if-let* ((image (mu4e-avatars--load-image file)))
                (mu4e-avatars--finish key image 'ready)
              (mu4e-avatars--try-providers identity key (cdr providers))))))
        ('favicon
         (mu4e-avatars--try-favicons
          identity key (mu4e-avatars--favicon-domains email)
          (lambda ()
            (mu4e-avatars--try-providers identity key (cdr providers)))))
        (_ (mu4e-avatars--try-providers identity key (cdr providers)))))))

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

(defun mu4e-avatars--refresh (identity key callback)
  "Start resolving IDENTITY under KEY, calling CALLBACK when done."
  (puthash key (list :state 'fetching
                     :callbacks (and callback (list callback)))
           mu4e-avatars--cache)
  (mu4e-avatars--try-providers identity key
                               (copy-sequence mu4e-avatars-providers)))

;;; Fetching

(defun mu4e-avatars--http-status ()
  "Return the HTTP status code of the current URL response buffer.
Some Emacs builds do not report 4xx/5xx via the `url-retrieve'
status, so the response line is inspected directly."
  (save-excursion
    (goto-char (point-min))
    (when (looking-at "HTTP/[0-9.]+ +\\([0-9]+\\)")
      (string-to-number (match-string 1)))))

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

(defun mu4e-avatars--fetch-url (url key callback)
  "Fetch URL with `url-retrieve', storing data in KEY's cache file.
CALLBACK receives the file name on success, nil on failure."
  (let ((destination (mu4e-avatars--cache-file key))
        (url-request-extra-headers
         `(("User-Agent" . ,mu4e-avatars-user-agent))))
    (condition-case err
        (url-retrieve
         url
         (lambda (status)
           (let ((file nil)
                 (code (mu4e-avatars--http-status)))
             (unless (or (plist-get status :error)
                         (and code (>= code 400)))
               (setq file (mu4e-avatars--store-response destination)))
             (when (buffer-live-p (current-buffer))
               (kill-buffer (current-buffer)))
             (funcall callback file)))
         nil t)
      (error
       (mu4e-avatars--message "fetch failed for %s: %S" url err)
       (funcall callback nil)))))

(defun mu4e-avatars--fetch-curl (url key callback)
  "Fetch URL with a curl child process, storing data under KEY.
DNS, TLS and HTTP run in the child process, so the Emacs main
thread never blocks.  CALLBACK receives the file name on success,
nil on failure."
  (let* ((destination (mu4e-avatars--cache-file key))
         (temp (concat destination ".part"))
         (buffer (generate-new-buffer " *mu4e-avatars-fetch*")))
    (make-directory (file-name-directory destination) t)
    (ignore-errors (delete-file temp))
    (condition-case err
        (make-process
         :name "mu4e-avatars-fetch"
         :buffer buffer
         :noquery t
         :command (list "curl" "--fail" "--silent" "--show-error"
                        "--location" "--max-time" "20" "--connect-timeout" "10"
                        "--user-agent" mu4e-avatars-user-agent
                        "--output" temp url)
         :sentinel
         (lambda (process _event)
           (when (memq (process-status process) '(exit signal))
             (let* ((size (and (eq (process-status process) 'exit)
                               (zerop (process-exit-status process))
                               (file-exists-p temp)
                               (file-attribute-size (file-attributes temp))))
                    (file nil))
               (if (and size (> size 0))
                   (progn
                     (rename-file temp destination t)
                     (setq file destination))
                 (mu4e-avatars--message
                  "curl failed for %s (status %s): %s"
                  url (process-exit-status process)
                  (if (buffer-live-p buffer)
                      (string-trim (with-current-buffer buffer (buffer-string)))
                    ""))
                 (ignore-errors (delete-file temp)))
               (when (buffer-live-p buffer)
                 (kill-buffer buffer))
               (funcall callback file)))))
      (error
       (mu4e-avatars--message "curl fetch failed for %s: %S" url err)
       (when (buffer-live-p buffer)
         (kill-buffer buffer))
       (funcall callback nil)))))

(defun mu4e-avatars--use-curl-p ()
  "Return non-nil when requests should use a curl child process.
Falls back to `url-retrieve' when curl is not installed."
  (and (memq mu4e-avatars-fetcher '(auto curl))
       (executable-find "curl")
       t))

(defun mu4e-avatars--fetch (url key callback)
  "Fetch URL asynchronously, storing the image in KEY's cache file.
CALLBACK is called with the file name on success, nil on failure.
Uses curl when `mu4e-avatars-fetcher' selects it, else in-process
`url-retrieve'."
  (if (mu4e-avatars--use-curl-p)
      (mu4e-avatars--fetch-curl url key callback)
    (mu4e-avatars--fetch-url url key callback)))

;;; Public API

(defun mu4e-avatars--get (identity &optional callback)
  "Return an avatar image for IDENTITY, or nil.
IDENTITY is a plist with `:email', optional `:name' and `:github'."
  (let ((email (plist-get identity :email)))
    (when (and email (string-match-p "@" email))
      (let* ((key (mu4e-avatars--identity-key identity))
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
             (mu4e-avatars--refresh identity key callback)
             nil))
          (_
           (if-let* ((image (mu4e-avatars--load-image
                             (mu4e-avatars--cache-file key))))
               (progn (puthash key (list :state 'ready :image image)
                               mu4e-avatars--cache)
                      image)
             (mu4e-avatars--refresh identity key callback)
             nil)))))))

(defun mu4e-avatars-get (email &optional callback)
  "Return an avatar image for EMAIL, or nil.

When no image is cached yet, resolution starts in the background and
CALLBACK is called with the resulting image (or nil) when it finishes.
CALLBACK may run in any buffer; guard it with `with-current-buffer'."
  (mu4e-avatars--get (list :email email) callback))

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

(defun mu4e-avatars--buffer-has-avatar-p ()
  "Return non-nil when the current buffer already shows an avatar."
  (seq-some (lambda (overlay) (overlay-get overlay 'mu4e-avatars))
            (overlays-in (point-min) (point-max))))

(defun mu4e-avatars--from-value-start ()
  "Return the position of the From value, or nil.
Skips the `From:' label and any whitespace after it."
  (save-excursion
    (goto-char (point-min))
    (when (re-search-forward "^From:[ \t]*" nil t)
      (point))))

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
  "Return the avatar identity plist for MSG.
Also remembers GitHub actors by message-id so the headers list can
use their avatars after the message has been viewed once."
  (let* ((from (car (mu4e-message-field msg :from)))
         (email (and from (mu4e-contact-email from)))
         (name (and from (mu4e-contact-name from)))
         (github (mu4e-avatars--github-sender msg)))
    (when github
      (when-let* ((id (mu4e-message-field msg :message-id)))
        (puthash id github mu4e-avatars--github-message->user)))
    (list :email email :name name :github github)))

(defun mu4e-avatars--update-headers-rows (identity)
  "Refresh headers-list rows that share IDENTITY's avatar.
Rows are rendered once per search; when a view resolves an avatar
for a sender, update the existing rows in place instead of waiting
for a new search."
  (when-let* ((headers (get-buffer "*mu4e-headers*"))
              (key (mu4e-avatars--identity-key identity)))
    (with-current-buffer headers
      (let ((inhibit-read-only t))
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
                                    mu4e-avatars--github-message->user))))
                (when (equal key
                             (mu4e-avatars--identity-key
                              (list :email email :github github)))
                  (let* ((bol (line-beginning-position))
                         (eol (line-end-position))
                         (pos (save-excursion
                                (goto-char bol)
                                (search-forward mu4e-avatars--placeholder
                                                eol t)))
                         (image (and pos (mu4e-avatars--headers-image
                                          email name github))))
                    (when (and pos image)
                      (put-text-property (1- pos) pos 'display image)))))))
          (forward-line 1)))))))

(defun mu4e-avatars--insert-for-message (msg)
  "Insert a sender avatar for MSG into the From line of the view buffer."
  (let* ((identity (mu4e-avatars--identity-for-message msg))
         (email (plist-get identity :email))
         (name (plist-get identity :name)))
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
        ;; Show initials immediately, then ask the cache/fetcher.  When the
        ;; image is already cached the getter returns it directly (the
        ;; callback is only used for pending resolutions).
        (overlay-put overlay 'display
                     (or (mu4e-avatars-initials email name) ""))
        (setq cached
              (mu4e-avatars--get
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

(defun mu4e-avatars--headers-image (email &optional name github)
  "Return a headers-sized avatar for EMAIL, NAME and optional GITHUB.
Only local and cached images plus generated initials are used; the
headers list never triggers network requests.  For GitHub
notifications without a known actor (GITHUB nil), the email-keyed
cache is skipped: such a file could only be the generic GitHub
favicon and would hide every commenter's initials."
  (or (mu4e-avatars--local-image email mu4e-avatars-headers-size)
      (let ((key (if github
                     (mu4e-avatars--identity-key
                      (list :email email :github github))
                   (mu4e-avatars--key email))))
        (unless (and (null github)
                     (mu4e-avatars--github-notification-email-p email))
          (mu4e-avatars--load-image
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
does not trigger network requests.  Open a message once to fill the
cache for a sender."
  :global t
  :lighter nil
  :group 'mu4e-avatars
  (if mu4e-avatars-headers-mode
      (mu4e-avatars--headers-enable)
    (mu4e-avatars--headers-disable)))

(provide 'mu4e-avatars)
;;; mu4e-avatars.el ends here
