;;; mu4e-avatars-core.el --- Core avatar resolution  -*- lexical-binding: t; -*-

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

;; Core of mu4e-avatars, independent of mu4e:
;;
;; - `mu4e-avatars-identity' names the sender to resolve.
;; - `mu4e-avatars-resolve' is the single cache-aware entry point.
;; - Providers implement a one-function protocol (IDENTITY DONE) and are
;;   registered in `mu4e-avatars-provider-alist', so third parties can add
;;   sources without touching the resolver.
;; - Fetchers implement (URL KEY CALLBACK); the default shells out to curl
;;   so DNS and HTTP never run on the Emacs main thread.

;;; Code:

(require 'cl-lib)
(require 'image)
(require 'seq)
(require 'subr-x)
(require 'url)
(require 'url-util)
(require 'svg)

(defgroup mu4e-avatars nil
  "Sender avatars for mu4e."
  :group 'mail
  :prefix "mu4e-avatars-")

;;; Identity

(cl-defstruct (mu4e-avatars-identity
               (:constructor mu4e-avatars-identity-create
                             (email &optional name github)))
  "A sender whose avatar should be resolved.
EMAIL is the address, NAME the display name, and GITHUB the actor
login of a GitHub notification (nil otherwise)."
  email name github)

(defun mu4e-avatars--normalize (email)
  "Return EMAIL lowercased and trimmed."
  (string-trim (downcase (or email ""))))

(defun mu4e-avatars--key (email)
  "Return the cache key for EMAIL."
  (md5 (mu4e-avatars--normalize email)))

(defun mu4e-avatars-identity-key (identity)
  "Return the cache key for IDENTITY.
GitHub notification actors are keyed by login, so different
commenters on the same repository do not share an avatar.  App
bots use a separate `github-bot:' namespace: their canonical
avatars come from the API, so caches written by earlier versions
from login-constructed URLs must not be reused."
  (if-let* ((user (mu4e-avatars-identity-github identity)))
      (md5 (concat (if (string-suffix-p "[bot]" user)
                       "github-bot:" "github:")
                   (downcase user)))
    (mu4e-avatars--key (mu4e-avatars-identity-email identity))))

;;; Customization

(defcustom mu4e-avatars-size 'auto
  "Avatar width and height, in pixels, or `auto' for the line height."
  :type '(choice integer (const :tag "Match line height" auto)))

(defcustom mu4e-avatars-providers '(local github gravatar favicon initials)
  "Ordered list of provider symbols.
Each provider is tried until one yields an image.  Built-in
providers:

  `local'    `mu4e-avatars-local-avatars' (no network)
  `github'   GitHub notification actors, by `X-GitHub-Sender'
  `gravatar' gravatar.com, by MD5 of the address
  `favicon'  the sender's domain, via `mu4e-avatars-favicon-url'
  `initials' generated monogram (no network)

Add your own with `mu4e-avatars-register-provider'."
  :type '(repeat symbol))

(defcustom mu4e-avatars-local-avatars nil
  "Alist of sender addresses (or regexps) to local image files."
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
The first %s is the email domain, the %d the requested size."
  :type 'string)

(defcustom mu4e-avatars-github-url
  "https://avatars.githubusercontent.com/%s?v=4&s=%d"
  "URL template for GitHub avatars.
The first %s is the URL-encoded login, the %d the requested
size.  The avatars host also serves app bots whose login ends in
`[bot]', but for those the API's canonical `avatar_url' is
preferred (see `mu4e-avatars-github-api-url')."
  :type 'string)

(defcustom mu4e-avatars-github-api-url
  "https://api.github.com/users/%s"
  "URL template for the GitHub user API.
The %s is the URL-encoded login.  Used to obtain the canonical
`avatar_url' for app bots, whose login-based avatar URL may differ.
Unauthenticated requests are limited to 60 per hour; results are
cached as avatars, so each bot is looked up at most once."
  :type 'string)

(defcustom mu4e-avatars-cache-dir
  (expand-file-name "mu4e-avatars/" (or (bound-and-true-p user-cache-directory)
                                        (locate-user-emacs-file "cache/")))
  "Directory where downloaded avatars are cached."
  :type 'directory)

(defcustom mu4e-avatars-negative-cache-ttl 86400
  "Seconds to remember that no avatar was found for an identity.
Set to nil to retry on every lookup."
  :type '(choice (const :tag "Always retry" nil) integer))

(defcustom mu4e-avatars-user-agent "mu4e-avatars/0.6.5"
  "User-Agent header sent with avatar requests."
  :type 'string)

(defcustom mu4e-avatars-fetcher 'auto
  "How avatar requests are performed.

`auto'    use curl when available, otherwise `url-retrieve'
`curl'    run curl as a child process: DNS, TLS and HTTP happen
          outside Emacs, so the main thread never blocks
`url'     use `url-retrieve' in-process
a function is called as (URL KEY CALLBACK) and must follow the
          same contract as the built-in fetchers"
  :type '(choice (const :tag "Prefer curl" auto)
                 (const :tag "curl child process" curl)
                 (const :tag "url-retrieve in-process" url)
                 function))

(defcustom mu4e-avatars-prefetch-concurrency 2
  "Maximum number of avatars resolved in parallel by prefetching.
Each resolution may perform one or more sequential HTTP requests."
  :type 'integer)

(defcustom mu4e-avatars-verbose nil
  "When non-nil, log avatar resolution errors."
  :type 'boolean)

(defconst mu4e-avatars--palette
  '("#1f77b4" "#d62728" "#2ca02c" "#9467bd" "#ff7f0e"
    "#17becf" "#8c564b" "#e377c2" "#bcbd22" "#7f7f7f")
  "Background colours for generated initials.")

(defconst mu4e-avatars--placeholder "￼"
  "Object replacement character used for inline avatars.")

;;; Cache

(cl-defstruct (mu4e-avatars--cache-entry
               (:constructor mu4e-avatars--cache-entry-create
                             (&key state image expires callbacks)))
  "State of one identity's avatar.
STATE is `fetching', `ready', or `missing'."
  (state 'idle) image expires callbacks)

(defvar mu4e-avatars--cache (make-hash-table :test #'equal)
  "In-memory cache mapping identity keys to cache entries.")

(defun mu4e-avatars--legacy-file (key)
  "Return the pre-0.6 cache file name for KEY."
  (expand-file-name (concat key ".png") mu4e-avatars-cache-dir))

(defun mu4e-avatars--pointer-file (key)
  "Return the pointer file storing KEY's current image."
  (expand-file-name (concat key ".path") mu4e-avatars-cache-dir))

(defun mu4e-avatars--read-pointer (key)
  "Return the current cache image for KEY, or nil."
  (let ((pointer (mu4e-avatars--pointer-file key)))
    (when (file-readable-p pointer)
      (let ((name (string-trim
                   (with-temp-buffer
                     (insert-file-contents pointer)
                     (buffer-string)))))
        (when (not (string-empty-p name))
          (let ((file (expand-file-name name mu4e-avatars-cache-dir)))
            (and (file-readable-p file) file)))))))

(defun mu4e-avatars--write-pointer (key file)
  "Point KEY's cache entry at FILE."
  (let ((pointer (mu4e-avatars--pointer-file key)))
    (make-directory (file-name-directory pointer) t)
    (with-temp-file pointer
      (insert (file-name-nondirectory file)))))

(defun mu4e-avatars--adopt-download (temp key)
  "Move downloaded TEMP into a content-addressed file for KEY.
A cache path therefore never changes content, which matters on
Emacsen that cache decoded images by file name.  Returns the new
file name, or nil."
  (when (and temp (file-exists-p temp))
    (condition-case nil
        (let* ((type (image-type-from-file-header temp))
               (ext (pcase type
                      ('png "png") ('jpeg "jpg") ('svg "svg")
                      ('gif "gif") ('webp "webp") (_ "img")))
               (sum (with-temp-buffer
                      (set-buffer-multibyte nil)
                      (insert-file-contents-literally temp)
                      (md5 (buffer-string))))
               (final (expand-file-name (format "%s-%s.%s" key sum ext)
                                        mu4e-avatars-cache-dir)))
          (make-directory (file-name-directory final) t)
          (if (file-exists-p final)
              (unless (equal (file-truename temp) (file-truename final))
                (ignore-errors (delete-file temp)))
            (rename-file temp final))
          (mu4e-avatars--write-pointer key final)
          final)
      (error nil))))

(defun mu4e-avatars--cache-file (key)
  "Return the current cache image file for KEY, or its conventional path.
Legacy `<key>.png' files are migrated to content-addressed names on
first use."
  (or (mu4e-avatars--read-pointer key)
      (let ((legacy (mu4e-avatars--legacy-file key)))
        (if (file-readable-p legacy)
            (or (mu4e-avatars--adopt-download legacy key) legacy)
          legacy))))

(defun mu4e-avatars--negative-file (key)
  "Return the negative-cache marker file for KEY."
  (expand-file-name (concat key ".missing") mu4e-avatars-cache-dir))

(defun mu4e-avatars--read-negative (key)
  "Return the persisted negative expiry for KEY, or nil."
  (let ((file (mu4e-avatars--negative-file key)))
    (when (file-readable-p file)
      (condition-case nil
          (with-temp-buffer
            (insert-file-contents file)
            (string-to-number (buffer-string)))
        (error nil)))))

(defun mu4e-avatars--write-negative (key expires)
  "Persist EXPIRES for KEY, or delete the marker when EXPIRES is nil."
  (let ((file (mu4e-avatars--negative-file key)))
    (if expires
        (progn
          (make-directory (file-name-directory file) t)
          (with-temp-file file
            (insert (number-to-string expires))))
      (ignore-errors (delete-file file)))))

(defun mu4e-avatars--message (format-string &rest args)
  "Log a message when `mu4e-avatars-verbose' is set."
  (when mu4e-avatars-verbose
    (apply #'message (concat "mu4e-avatars: " format-string) args)))

(defun mu4e-avatars--pixel-size (size)
  "Resolve SIZE to a pixel count; `auto' means the line height."
  (if (numberp size)
      size
    ;; `default-line-height' signals in batch/terminal frames.
    (let ((height (condition-case nil
                      (and (fboundp 'default-line-height)
                           (default-line-height))
                    (error nil))))
      (if (and (integerp height) (> height 1)) height 16))))

(defun mu4e-avatars--request-size ()
  "Return the remote image size to request.
At least 64 px keeps favicons sharp; Emacs scales down on display."
  (max 64 (* 2 (mu4e-avatars--pixel-size mu4e-avatars-size))))

(defun mu4e-avatars-image-from-file (file &optional size)
  "Load FILE as an avatar image scaled to SIZE pixels, or nil.
SIZE defaults to `mu4e-avatars-size'.  The image type is sniffed
from the content because servers sometimes serve JPEG from a
`.png' URL."
  (when (and file (stringp file) (file-readable-p file))
    (let ((pixels (mu4e-avatars--pixel-size (or size mu4e-avatars-size))))
      (condition-case err
          (let* ((type (condition-case nil
                           (image-type-from-file-header file)
                         (error nil)))
                 (base (create-image file type nil :scale 1.0))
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

(defun mu4e-avatars--cached-image (key)
  "Return the cached image for KEY, or nil."
  (mu4e-avatars-image-from-file (mu4e-avatars--cache-file key)))

(defun mu4e-avatars--finish (key image state)
  "Store IMAGE for KEY as STATE and run pending callbacks once.
Negative results are persisted so a restart does not retry them."
  (let* ((entry (gethash key mu4e-avatars--cache))
         (callbacks (and entry (mu4e-avatars--cache-entry-callbacks entry)))
         (expires (and (eq state 'missing)
                       mu4e-avatars-negative-cache-ttl
                       (+ (float-time) mu4e-avatars-negative-cache-ttl))))
    (when (eq state 'missing)
      (mu4e-avatars--write-negative key expires))
    (when (eq state 'ready)
      (mu4e-avatars--write-negative key nil))
    (puthash key
             (mu4e-avatars--cache-entry-create
              :state state :image image :expires expires)
             mu4e-avatars--cache)
    (dolist (callback callbacks)
      (condition-case err
          (funcall callback image)
        (error (mu4e-avatars--message "callback failed: %S" err))))))

;;; Providers

(defvar mu4e-avatars-provider-alist nil
  "Alist mapping provider symbols to functions.
A provider function is called with (IDENTITY DONE) and must call
DONE exactly once with an image or nil.")

(defun mu4e-avatars-register-provider (symbol function)
  "Register FUNCTION as the provider named SYMBOL.
FUNCTION is called as (IDENTITY DONE) and must call DONE exactly
once with an image or nil."
  (setf (alist-get symbol mu4e-avatars-provider-alist) function))

(defun mu4e-avatars-provider (symbol)
  "Return the provider function for SYMBOL, or nil."
  (alist-get symbol mu4e-avatars-provider-alist))

(defun mu4e-avatars--resolve-with-providers (identity providers done)
  "Try PROVIDERS in order for IDENTITY, calling DONE once."
  (if (null providers)
      (funcall done nil)
    (let ((finished nil)
          (provider (mu4e-avatars-provider (car providers))))
      (if (not provider)
          (mu4e-avatars--resolve-with-providers identity (cdr providers) done)
        (condition-case err
            (funcall provider
                     identity
                     (lambda (image)
                       (unless finished
                         (setq finished t)
                         (if image
                             (funcall done image)
                           (mu4e-avatars--resolve-with-providers
                            identity (cdr providers) done)))))
          (error
           (unless finished
             (setq finished t)
             (mu4e-avatars--message "provider %s failed: %S"
                                    (car providers) err)
             (mu4e-avatars--resolve-with-providers
              identity (cdr providers) done))))))))

(defun mu4e-avatars--provider-fetch (identity url done)
  "Fetch URL for IDENTITY and call DONE with the image or nil."
  (mu4e-avatars-fetch
   url (mu4e-avatars-identity-key identity)
   (lambda (file)
     (funcall done (and file (mu4e-avatars-image-from-file file))))))

;;; Built-in providers

(defun mu4e-avatars--local-image (email &optional size)
  "Return the configured local avatar image for EMAIL, or nil."
  (let* ((address (mu4e-avatars--normalize email))
         (entry (or (assoc address mu4e-avatars-local-avatars)
                    (seq-find
                     (lambda (candidate)
                       (condition-case nil
                           (string-match-p (car candidate) address)
                         (error nil)))
                     mu4e-avatars-local-avatars))))
    (and entry (mu4e-avatars-image-from-file (cdr entry) size))))

(defun mu4e-avatars--domain (email)
  "Return the domain part of EMAIL, or nil."
  (let ((domain (cadr (split-string (mu4e-avatars--normalize email) "@"))))
    (and domain (not (string-empty-p domain)) domain)))

(defun mu4e-avatars--favicon-domains (email)
  "Return favicon candidate domains for EMAIL, most specific first."
  (when-let* ((domain (mu4e-avatars--domain email)))
    (let (domains)
      (let ((parts (split-string domain "\\.")))
        (while (and parts (>= (length parts) 2))
          (push (string-join parts ".") domains)
          (setq parts (cdr parts))))
      (seq-take (nreverse domains) 3))))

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
SIZE overrides `mu4e-avatars-size'.  Returns nil without SVG."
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

(defun mu4e-avatars-provider-local (identity done)
  "Provider: local image configured for IDENTITY."
  (funcall done (mu4e-avatars--local-image
                 (mu4e-avatars-identity-email identity))))

(defun mu4e-avatars--fetch-json (url callback)
  "Fetch URL as JSON with curl and call CALLBACK with an alist or nil.
Uses a child process so DNS/HTTP stay off the main thread.  Without
curl this simply reports nil."
  (if (not (executable-find "curl"))
      (funcall callback nil)
    (let* ((temp (make-temp-file "mu4e-avatars-json-" nil ".json"))
           (buffer (generate-new-buffer " *mu4e-avatars-json*")))
      (condition-case nil
          (make-process
           :name "mu4e-avatars-json"
           :buffer buffer
           :noquery t
           :command (list "curl" "--fail" "--silent" "--show-error"
                          "--location" "--max-time" "20" "--connect-timeout" "10"
                          "--user-agent" mu4e-avatars-user-agent
                          "--header" "Accept: application/vnd.github+json"
                          "--output" temp url)
           :sentinel
           (lambda (process _event)
             (when (memq (process-status process) '(exit signal))
               (let ((json nil))
                 (when (and (eq (process-status process) 'exit)
                            (zerop (process-exit-status process))
                            (file-exists-p temp))
                   (condition-case nil
                       (with-temp-buffer
                         (insert-file-contents temp)
                         (setq json (json-parse-buffer :object-type 'alist)))
                     (error nil)))
                 (ignore-errors (delete-file temp))
                 (when (buffer-live-p buffer)
                   (kill-buffer buffer))
                 (funcall callback json)))))
        (error
         (ignore-errors (delete-file temp))
         (when (buffer-live-p buffer)
           (kill-buffer buffer))
         (funcall callback nil))))))

(defun mu4e-avatars--github-direct-url (user)
  "Return the direct avatar URL for GitHub USER."
  (format mu4e-avatars-github-url (url-hexify-string user)
          (mu4e-avatars--request-size)))

(defun mu4e-avatars-provider-github (identity done)
  "Provider: GitHub actor avatar for IDENTITY.
Human logins use the direct avatars URL.  App bots (`[bot]'
suffix) first ask the API for the canonical `avatar_url', since
the login-based URL can point at a different image."
  (if-let* ((user (mu4e-avatars-identity-github identity)))
      (if (string-suffix-p "[bot]" user)
          (mu4e-avatars--fetch-json
           (format mu4e-avatars-github-api-url (url-hexify-string user))
           (lambda (json)
             (let ((avatar (and json (alist-get 'avatar_url json))))
               (mu4e-avatars--provider-fetch
                identity
                (if (and (stringp avatar)
                         (string-prefix-p
                          "https://avatars.githubusercontent.com/" avatar))
                    avatar
                  (mu4e-avatars--github-direct-url user))
                done))))
        (mu4e-avatars--provider-fetch
         identity (mu4e-avatars--github-direct-url user) done))
    (funcall done nil)))

(defun mu4e-avatars-provider-gravatar (identity done)
  "Provider: Gravatar for IDENTITY."
  (mu4e-avatars--provider-fetch
   identity
   (format mu4e-avatars-gravatar-url
           (md5 (mu4e-avatars--normalize (mu4e-avatars-identity-email identity)))
           (mu4e-avatars--request-size))
   done))

(defun mu4e-avatars--favicon-try (identity domains done)
  "Try favicons for DOMAINS in order, then call DONE with nil."
  (if (null domains)
      (funcall done nil)
    (mu4e-avatars--provider-fetch
     identity
     (format mu4e-avatars-favicon-url (car domains)
             (mu4e-avatars--request-size))
     (lambda (image)
       (if image
           (funcall done image)
         (mu4e-avatars--favicon-try identity (cdr domains) done))))))

(defun mu4e-avatars-provider-favicon (identity done)
  "Provider: favicon of IDENTITY's domain or a parent domain."
  (mu4e-avatars--favicon-try
   identity
   (mu4e-avatars--favicon-domains (mu4e-avatars-identity-email identity))
   done))

(defun mu4e-avatars-provider-initials (identity done)
  "Provider: generated initials for IDENTITY."
  (funcall done
           (mu4e-avatars-initials (mu4e-avatars-identity-email identity)
                                  (mu4e-avatars-identity-name identity))))

(mu4e-avatars-register-provider 'local #'mu4e-avatars-provider-local)
(mu4e-avatars-register-provider 'github #'mu4e-avatars-provider-github)
(mu4e-avatars-register-provider 'gravatar #'mu4e-avatars-provider-gravatar)
(mu4e-avatars-register-provider 'favicon #'mu4e-avatars-provider-favicon)
(mu4e-avatars-register-provider 'initials #'mu4e-avatars-provider-initials)

;;; Fetchers

(defun mu4e-avatars--http-status ()
  "Return the HTTP status code of the current URL response buffer."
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
  (let ((temp (expand-file-name (concat key ".part") mu4e-avatars-cache-dir))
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
               (setq file (and (mu4e-avatars--store-response temp)
                               (mu4e-avatars--adopt-download temp key))))
             (when (buffer-live-p (current-buffer))
               (kill-buffer (current-buffer)))
             (funcall callback file)))
         nil t)
      (error
       (mu4e-avatars--message "fetch failed for %s: %S" url err)
       (funcall callback nil)))))

(defun mu4e-avatars--fetch-curl (url key callback)
  "Fetch URL with a curl child process, storing data under KEY.
CALLBACK receives the file name on success, nil on failure."
  (let* ((temp (expand-file-name (concat key ".part")
                                 mu4e-avatars-cache-dir))
         (buffer (generate-new-buffer " *mu4e-avatars-fetch*")))
    (make-directory (file-name-directory temp) t)
    (ignore-errors (delete-file temp))
    (condition-case err
        (make-process
         :name "mu4e-avatars-fetch"
         :buffer buffer
         :noquery t
         :command (list "curl" "--fail" "--silent" "--show-error"
                        "--location" "--max-time" "20" "--connect-timeout" "10"
                        "--user-agent" mu4e-avatars-user-agent
                        "--write-out" "%{http_code}"
                        "--output" temp url)
         :sentinel
         (lambda (process _event)
           (when (memq (process-status process) '(exit signal))
             (let* ((size (and (eq (process-status process) 'exit)
                               (zerop (process-exit-status process))
                               (file-exists-p temp)
                               (file-attribute-size (file-attributes temp))))
                    (output (and (buffer-live-p buffer)
                                 (string-trim
                                  (with-current-buffer buffer (buffer-string)))))
                    ;; curl --write-out appends the HTTP code; stderr may
                    ;; precede it, so take the last line.
                    (code (and output
                               (car (last (split-string output "[\r\n]+" t)))))
                    (file nil))
               (if (and size (> size 0))
                   (setq file (mu4e-avatars--adopt-download temp key))
                 ;; A 404 is the expected "no avatar" answer (Gravatar is
                 ;; queried with d=404); only log real failures.
                 (unless (equal code "404")
                   (mu4e-avatars--message
                    "curl failed for %s (status %s, http %s): %s"
                    url (process-exit-status process) code
                    (if (buffer-live-p buffer)
                        (string-trim
                         (with-current-buffer buffer (buffer-string)))
                      "")))
                 (ignore-errors (delete-file temp)))
               (when (buffer-live-p buffer)
                 (kill-buffer buffer))
               (funcall callback file)))))
      (error
       (mu4e-avatars--message "curl fetch failed for %s: %S" url err)
       (when (buffer-live-p buffer)
         (kill-buffer buffer))
       (funcall callback nil)))))

(defun mu4e-avatars-fetcher-function ()
  "Return the fetcher function selected by `mu4e-avatars-fetcher'."
  (pcase mu4e-avatars-fetcher
    ((pred functionp) mu4e-avatars-fetcher)
    ((or 'auto 'curl)
     (if (executable-find "curl")
         #'mu4e-avatars--fetch-curl
       #'mu4e-avatars--fetch-url))
    (_ #'mu4e-avatars--fetch-url)))

(defun mu4e-avatars-fetch (url key callback)
  "Fetch URL asynchronously into KEY's cache file.
CALLBACK is called exactly once with the file name or nil."
  (funcall (mu4e-avatars-fetcher-function) url key callback))

;;; Resolution

(defun mu4e-avatars--start (identity key callback)
  "Start resolving IDENTITY under KEY, calling CALLBACK when done."
  (puthash key
           (mu4e-avatars--cache-entry-create
            :state 'fetching
            :callbacks (and callback (list callback)))
           mu4e-avatars--cache)
  (mu4e-avatars--resolve-with-providers
   identity (copy-sequence mu4e-avatars-providers)
   (lambda (image)
     (mu4e-avatars--finish key image (if image 'ready 'missing)))))

(defun mu4e-avatars-resolve (identity &optional callback)
  "Return a cached avatar for IDENTITY, or nil.

When no image is cached, resolution starts in the background and
CALLBACK is called once with the resulting image (or nil).  A
callback is not called when an image is already cached."
  (let ((email (mu4e-avatars-identity-email identity)))
    (when (and email (string-match-p "@" email))
      (let* ((key (mu4e-avatars-identity-key identity))
             (entry (gethash key mu4e-avatars--cache))
             (state (and entry (mu4e-avatars--cache-entry-state entry))))
        (pcase state
          ('ready (mu4e-avatars--cache-entry-image entry))
          ('fetching
           (when callback
             (setf (mu4e-avatars--cache-entry-callbacks entry)
                   (append (mu4e-avatars--cache-entry-callbacks entry)
                           (list callback))))
           nil)
          ('missing
           (if (and (mu4e-avatars--cache-entry-expires entry)
                    (< (float-time)
                       (mu4e-avatars--cache-entry-expires entry)))
               nil
             (mu4e-avatars--start identity key callback)
             nil))
          (_
           (if-let* ((image (mu4e-avatars--cached-image key)))
               (progn
                 (mu4e-avatars--write-negative key nil)
                 (puthash key
                          (mu4e-avatars--cache-entry-create
                           :state 'ready :image image)
                          mu4e-avatars--cache)
                 image)
             ;; Survive restarts: a fresh negative marker means this
             ;; sender had no avatar, so do not hit the network again.
             (let ((expires (mu4e-avatars--read-negative key)))
               (if (and expires (> expires (float-time)))
                   (progn
                     (puthash key
                              (mu4e-avatars--cache-entry-create
                               :state 'missing :expires expires)
                              mu4e-avatars--cache)
                     nil)
                 (when expires
                   (mu4e-avatars--write-negative key nil))
                 (mu4e-avatars--start identity key callback)
                 nil)))))))))

;;; Prefetching

(defvar mu4e-avatars--prefetch-queue nil
  "Queue of (IDENTITY . CALLBACK) pending prefetch.")

(defvar mu4e-avatars--prefetch-active 0
  "Number of prefetch resolutions currently in flight.")

(defvar mu4e-avatars--prefetch-queued (make-hash-table :test #'equal)
  "Identity keys already enqueued for prefetch.")

(defun mu4e-avatars-prefetch (identities &optional callback)
  "Resolve IDENTITIES in the background with limited concurrency.
Resolutions run at most `mu4e-avatars-prefetch-concurrency' at a
time, across all callers.  CALLBACK, if non-nil, is called as
\(IDENTITY IMAGE) for identities that had to be resolved; cached
and already-in-flight identities are skipped."
  (dolist (identity identities)
    (let ((key (mu4e-avatars-identity-key identity)))
      (unless (gethash key mu4e-avatars--prefetch-queued)
        (puthash key t mu4e-avatars--prefetch-queued)
        (setq mu4e-avatars--prefetch-queue
              (append mu4e-avatars--prefetch-queue
                      (list (cons identity callback)))))))
  (mu4e-avatars--prefetch-next))

(defun mu4e-avatars--prefetch-next ()
  "Start queued prefetches up to the concurrency limit."
  (while (and mu4e-avatars--prefetch-queue
              (< mu4e-avatars--prefetch-active
                 (max 1 mu4e-avatars-prefetch-concurrency)))
    (let* ((item (pop mu4e-avatars--prefetch-queue))
           (identity (car item))
           (callback (cdr item))
           (key (mu4e-avatars-identity-key identity))
           (entry (gethash key mu4e-avatars--cache))
           (state (and entry (mu4e-avatars--cache-entry-state entry))))
      (remhash key mu4e-avatars--prefetch-queued)
      (cond
       ;; Already available or in flight; nothing to start.
       ((memq state '(ready fetching)) nil)
       ;; Fresh negative result; do not retry yet.
       ((and (eq state 'missing)
             (mu4e-avatars--cache-entry-expires entry)
             (< (float-time) (mu4e-avatars--cache-entry-expires entry)))
        nil)
       (t
        (cl-incf mu4e-avatars--prefetch-active)
        (let ((image
               (mu4e-avatars-resolve
                identity
                (lambda (image)
                  (cl-decf mu4e-avatars--prefetch-active)
                  (when callback (funcall callback identity image))
                  (mu4e-avatars--prefetch-next)))))
          (when image
            (cl-decf mu4e-avatars--prefetch-active)
            (when callback (funcall callback identity image))
            (mu4e-avatars--prefetch-next))))))))

(defun mu4e-avatars-cancel-prefetch ()
  "Discard queued prefetch requests; in-flight ones still finish."
  (setq mu4e-avatars--prefetch-queue nil)
  (clrhash mu4e-avatars--prefetch-queued))

(defun mu4e-avatars-get (email &optional callback)
  "Return an avatar image for EMAIL, or nil.
CALLBACK is called once when a background lookup finishes."
  (mu4e-avatars-resolve (mu4e-avatars-identity-create email) callback))

(defun mu4e-avatars-clear-cache ()
  "Forget all cached avatars."
  (interactive)
  (clrhash mu4e-avatars--cache)
  (when (file-directory-p mu4e-avatars-cache-dir)
    (dolist (file (directory-files mu4e-avatars-cache-dir t "\\`[^.]"))
      (when (file-regular-p file)
        (ignore-errors (delete-file file)))))
  (when (called-interactively-p 'interactive)
    (message "mu4e-avatars: cache cleared")))

(provide 'mu4e-avatars-core)
;;; mu4e-avatars-core.el ends here
