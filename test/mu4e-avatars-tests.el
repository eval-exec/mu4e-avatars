;;; mu4e-avatars-tests.el --- Tests for mu4e-avatars  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Eval Exec

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Tests are grouped by layer: core helpers, providers, cache, fetchers,
;; and mu4e integration.  Run with: make test

;;; Code:

(require 'base64)
(require 'ert)
(require 'image)
(require 'url-util)
(require 'mu4e-avatars)

(defconst mu4e-avatars-test--svg
  (concat "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"10\" height=\"10\">"
          "<rect width=\"10\" height=\"10\" fill=\"red\"/></svg>"))

(defconst mu4e-avatars-test--png
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
  "A 1x1 PNG, used as a cached avatar.")

(defconst mu4e-avatars-test--cache-dir
  (file-name-as-directory (make-temp-file "mu4e-avatars-test-cache-" t))
  "Isolated cache directory for the test session.")

(setq mu4e-avatars-cache-dir mu4e-avatars-test--cache-dir)

(add-hook 'kill-emacs-hook
          (lambda ()
            (ignore-errors
              (delete-directory mu4e-avatars-test--cache-dir t))))

(defun mu4e-avatars-test--reset ()
  "Reset caches before each test."
  (clrhash mu4e-avatars--cache)
  (clrhash mu4e-avatars--github-message->user)
  (setq mu4e-avatars--prefetch-queue nil
        mu4e-avatars--prefetch-active 0)
  (clrhash mu4e-avatars--prefetch-queued)
  (when (file-directory-p mu4e-avatars-cache-dir)
    (dolist (file (directory-files mu4e-avatars-cache-dir t
                                   "\\`[0-9a-f]+\\.[a-z]+\\'"))
      (ignore-errors (delete-file file)))))

(defun mu4e-avatars-test--image-p (object)
  "Non-nil when OBJECT is an Emacs image."
  (and (consp object) (eq (car object) 'image)))

(defun mu4e-avatars-test--identity (email &optional name github)
  "Create a test identity."
  (mu4e-avatars-identity-create email name github))

(defun mu4e-avatars-test--write-image (file base64)
  "Write the BASE64 image to FILE."
  (let ((coding-system-for-write 'no-conversion))
    (with-temp-file file
      (set-buffer-multibyte nil)
      (insert (base64-decode-string base64)))))

(defun mu4e-avatars-test--entry (key)
  "Return the cache entry for KEY."
  (gethash key mu4e-avatars--cache))

;;; Core helpers

(ert-deftest mu4e-avatars-test-normalize-and-key ()
  (should (equal (mu4e-avatars--normalize "  Foo@Example.COM ") "foo@example.com"))
  (should (equal (mu4e-avatars--key "Foo@Example.COM") (md5 "foo@example.com"))))

(ert-deftest mu4e-avatars-test-identity-key ()
  (should (equal (mu4e-avatars-identity-key
                  (mu4e-avatars-test--identity "A@B.com"))
                 (md5 "a@b.com")))
  (should (equal (mu4e-avatars-identity-key
                  (mu4e-avatars-test--identity
                   "notifications@github.com" "Nik" "zzkt"))
                 (md5 "github:zzkt")))
  (should (equal (mu4e-avatars-identity-key
                  (mu4e-avatars-test--identity
                   "notifications@github.com" "Bot" "coderabbitai[bot]"))
                 (md5 "github-bot:coderabbitai[bot]"))))

(ert-deftest mu4e-avatars-test-identity-accessors ()
  (let ((identity (mu4e-avatars-test--identity "a@b.com" "Alice" "alice")))
    (should (equal (mu4e-avatars-identity-email identity) "a@b.com"))
    (should (equal (mu4e-avatars-identity-name identity) "Alice"))
    (should (equal (mu4e-avatars-identity-github identity) "alice"))))

(ert-deftest mu4e-avatars-test-domain ()
  (should (equal (mu4e-avatars--domain "Foo@Example.COM") "example.com"))
  (should-not (mu4e-avatars--domain "nodomain")))

(ert-deftest mu4e-avatars-test-favicon-domains ()
  (should (equal (mu4e-avatars--favicon-domains "x@send.example.com")
                 '("send.example.com" "example.com")))
  (should (equal (mu4e-avatars--favicon-domains "x@github.com")
                 '("github.com")))
  (should-not (mu4e-avatars--favicon-domains "no-domain")))

(ert-deftest mu4e-avatars-test-initials-text ()
  (should (equal (mu4e-avatars--initials-text "x@example.com" "Eval Exec") "EE"))
  (should (equal (mu4e-avatars--initials-text "x@example.com" "Eval") "E"))
  (should (equal (mu4e-avatars--initials-text "x@example.com" "  ") "X"))
  (should (equal (mu4e-avatars--initials-text "x@example.com" nil) "X")))

(ert-deftest mu4e-avatars-test-color-is-stable ()
  (should (equal (mu4e-avatars--color "A@B.com")
                 (mu4e-avatars--color "a@b.com"))))

(ert-deftest mu4e-avatars-test-pixel-size ()
  (should (= (mu4e-avatars--pixel-size 32) 32))
  (should (integerp (mu4e-avatars--pixel-size 'auto))))

(ert-deftest mu4e-avatars-test-http-status ()
  (with-temp-buffer
    (insert "HTTP/1.1 200 OK\r\n\r\n")
    (should (= (mu4e-avatars--http-status) 200)))
  (with-temp-buffer
    (insert "HTTP/2 404 Not Found\r\n\r\n")
    (should (= (mu4e-avatars--http-status) 404))))

(ert-deftest mu4e-avatars-test-initials-image ()
  (skip-unless (image-type-available-p 'svg))
  (should (mu4e-avatars-test--image-p
           (mu4e-avatars-initials "x@example.com" "Eval Exec"))))

(ert-deftest mu4e-avatars-test-image-from-file ()
  (skip-unless (image-type-available-p 'png))
  (let ((file (make-temp-file "mu4e-avatar" nil ".png")))
    (unwind-protect
        (progn
          (mu4e-avatars-test--write-image file mu4e-avatars-test--png)
          (let ((image (mu4e-avatars-image-from-file file)))
            (should (mu4e-avatars-test--image-p image))
            (should (eq (plist-get (cdr image) :type) 'png))))
      (delete-file file))))

;;; Cache

(ert-deftest mu4e-avatars-test-cache-hit ()
  (mu4e-avatars-test--reset)
  (let* ((identity (mu4e-avatars-test--identity "cached@example.com"))
         (key (mu4e-avatars-identity-key identity))
         (image 'fake-image)
         (callback-called nil))
    (puthash key (mu4e-avatars--cache-entry-create :state 'ready :image image)
             mu4e-avatars--cache)
    (should (eq (mu4e-avatars-resolve
                 identity (lambda (_image) (setq callback-called t)))
                image))
    (should-not callback-called)))

(ert-deftest mu4e-avatars-test-cache-file-hit ()
  (skip-unless (image-type-available-p 'png))
  (mu4e-avatars-test--reset)
  (let* ((dir (make-temp-file "mu4e-avatars-cache-" t))
         (mu4e-avatars-cache-dir (file-name-as-directory dir))
         (identity (mu4e-avatars-test--identity "disk@example.com"))
         (key (mu4e-avatars-identity-key identity)))
    (unwind-protect
        (progn
          (mu4e-avatars-test--write-image
           (mu4e-avatars--cache-file key) mu4e-avatars-test--png)
          (let ((image (mu4e-avatars-resolve identity)))
            (should (mu4e-avatars-test--image-p image))
            (should (eq (mu4e-avatars--cache-entry-state
                         (mu4e-avatars-test--entry key))
                        'ready))))
      (delete-directory dir t))))

(ert-deftest mu4e-avatars-test-negative-cache ()
  (mu4e-avatars-test--reset)
  (let* ((identity (mu4e-avatars-test--identity "missing@example.com"))
         (key (mu4e-avatars-identity-key identity))
         (fetched nil))
    (puthash key
             (mu4e-avatars--cache-entry-create
              :state 'missing :expires (+ (float-time) 3600))
             mu4e-avatars--cache)
    (cl-letf (((symbol-function 'mu4e-avatars-fetch)
               (lambda (&rest _) (setq fetched t))))
      (should-not (mu4e-avatars-resolve identity))
      (should-not fetched))))

(ert-deftest mu4e-avatars-test-negative-cache-persists ()
  (mu4e-avatars-test--reset)
  (let* ((dir (make-temp-file "mu4e-avatars-cache-" t))
         (mu4e-avatars-cache-dir (file-name-as-directory dir))
         (identity (mu4e-avatars-test--identity "gone@example.com"))
         (key (mu4e-avatars-identity-key identity))
         (fetched nil))
    (unwind-protect
        (progn
          ;; Record a negative result, then simulate a restart.
          (mu4e-avatars--finish key nil 'missing)
          (clrhash mu4e-avatars--cache)
          (should (file-exists-p (mu4e-avatars--negative-file key)))
          (cl-letf (((symbol-function 'mu4e-avatars-fetch)
                     (lambda (&rest _) (setq fetched t))))
            (should-not (mu4e-avatars-resolve identity))
            (should-not fetched)
            (should (eq (mu4e-avatars--cache-entry-state
                         (mu4e-avatars-test--entry key))
                        'missing))))
      (delete-directory dir t))))

(ert-deftest mu4e-avatars-test-negative-cache-expires ()
  (mu4e-avatars-test--reset)
  (let* ((dir (make-temp-file "mu4e-avatars-cache-" t))
         (mu4e-avatars-cache-dir (file-name-as-directory dir))
         (identity (mu4e-avatars-test--identity "retry@example.com"))
         (key (mu4e-avatars-identity-key identity))
         (fetched nil))
    (unwind-protect
        (progn
          (mu4e-avatars--write-negative key (- (float-time) 10))
          (cl-letf (((symbol-function 'mu4e-avatars-fetch)
                     (lambda (&rest _) (setq fetched t))))
            (mu4e-avatars-resolve identity)
            (should fetched)))
      (delete-directory dir t))))

(ert-deftest mu4e-avatars-test-ready-deletes-negative-marker ()
  (skip-unless (image-type-available-p 'png))
  (mu4e-avatars-test--reset)
  (let* ((dir (make-temp-file "mu4e-avatars-cache-" t))
         (mu4e-avatars-cache-dir (file-name-as-directory dir))
         (identity (mu4e-avatars-test--identity "back@example.com"))
         (key (mu4e-avatars-identity-key identity))
         (image-file (mu4e-avatars--cache-file key)))
    (unwind-protect
        (progn
          (mu4e-avatars-test--write-image image-file mu4e-avatars-test--png)
          (mu4e-avatars--write-negative key (+ (float-time) 3600))
          (should (mu4e-avatars-test--image-p
                   (mu4e-avatars-resolve identity)))
          (should-not (file-exists-p (mu4e-avatars--negative-file key))))
      (delete-directory dir t))))

(ert-deftest mu4e-avatars-test-content-addressed-cache ()
  (skip-unless (image-type-available-p 'png))
  (let* ((dir (make-temp-file "mu4e-avatars-cache-" t))
         (mu4e-avatars-cache-dir (file-name-as-directory dir))
         (key (md5 "content@example.com"))
         (src1 (make-temp-file "src1" nil ".png"))
         (src2 (make-temp-file "src2" nil ".png")))
    (unwind-protect
        (progn
          (mu4e-avatars-test--write-image src1 mu4e-avatars-test--png)
          ;; Same content with a trailing byte: different hash.
          (let ((coding-system-for-write 'no-conversion))
            (with-temp-file src2
              (set-buffer-multibyte nil)
              (insert (base64-decode-string mu4e-avatars-test--png))
              (insert "x")))
          (let ((first (mu4e-avatars--adopt-download src1 key))
                (second (mu4e-avatars--adopt-download src2 key)))
            (should (not (equal first second)))
            (should (file-exists-p first))
            (should (file-exists-p second))
            (should (equal (mu4e-avatars--read-pointer key) second))
            (should (equal (mu4e-avatars--cache-file key) second))))
      (delete-directory dir t)
      (delete-file src1)
      (delete-file src2))))

(ert-deftest mu4e-avatars-test-legacy-cache-is-migrated ()
  (skip-unless (image-type-available-p 'png))
  (let* ((dir (make-temp-file "mu4e-avatars-cache-" t))
         (mu4e-avatars-cache-dir (file-name-as-directory dir))
         (key (md5 "legacy@example.com"))
         (legacy (mu4e-avatars--legacy-file key)))
    (unwind-protect
        (progn
          (mu4e-avatars-test--write-image legacy mu4e-avatars-test--png)
          (let ((current (mu4e-avatars--cache-file key)))
            (should (not (equal current legacy)))
            (should (file-exists-p current))
            (should (mu4e-avatars--read-pointer key))))
      (delete-directory dir t))))

;;; Providers

(ert-deftest mu4e-avatars-test-chain-falls-through-to-missing ()
  (mu4e-avatars-test--reset)
  (let ((mu4e-avatars-providers '(gravatar favicon)))
    (cl-letf (((symbol-function 'mu4e-avatars-fetch)
               (lambda (_url _key callback) (funcall callback nil))))
      (let* ((identity (mu4e-avatars-test--identity "a@example.com"))
             (key (mu4e-avatars-identity-key identity)))
        (mu4e-avatars-resolve identity)
        (should (eq (mu4e-avatars--cache-entry-state
                     (mu4e-avatars-test--entry key))
                    'missing))))))

(ert-deftest mu4e-avatars-test-chain-falls-through-to-initials ()
  (skip-unless (image-type-available-p 'svg))
  (mu4e-avatars-test--reset)
  (let ((mu4e-avatars-providers '(gravatar initials)))
    (cl-letf (((symbol-function 'mu4e-avatars-fetch)
               (lambda (_url _key callback) (funcall callback nil))))
      (let* ((identity (mu4e-avatars-test--identity "a@example.com"))
             (key (mu4e-avatars-identity-key identity)))
        (mu4e-avatars-resolve identity)
        (let ((entry (mu4e-avatars-test--entry key)))
          (should (eq (mu4e-avatars--cache-entry-state entry) 'ready))
          (should (mu4e-avatars-test--image-p
                   (mu4e-avatars--cache-entry-image entry))))))))

(ert-deftest mu4e-avatars-test-provider-error-is-isolated ()
  (skip-unless (image-type-available-p 'svg))
  (mu4e-avatars-test--reset)
  (mu4e-avatars-register-provider
   'test-broken (lambda (_identity _done) (error "boom")))
  (unwind-protect
      (let ((mu4e-avatars-providers '(test-broken initials)))
        (let* ((identity (mu4e-avatars-test--identity "a@example.com"))
               (key (mu4e-avatars-identity-key identity)))
          (mu4e-avatars-resolve identity)
          (should (eq (mu4e-avatars--cache-entry-state
                       (mu4e-avatars-test--entry key))
                      'ready))))
    (setf (alist-get 'test-broken mu4e-avatars-provider-alist) nil)))

(ert-deftest mu4e-avatars-test-provider-calls-done-once ()
  (skip-unless (image-type-available-p 'svg))
  (mu4e-avatars-test--reset)
  (let ((first (mu4e-avatars-initials "first@example.com"))
        (second (mu4e-avatars-initials "second@example.com")))
    (mu4e-avatars-register-provider
     'test-double
     (lambda (_identity done)
       (funcall done first)
       (funcall done second)))
    (unwind-protect
        (let ((mu4e-avatars-providers '(test-double)))
          (let* ((identity (mu4e-avatars-test--identity "a@example.com"))
                 (key (mu4e-avatars-identity-key identity)))
            (mu4e-avatars-resolve identity)
            (should (eq (mu4e-avatars--cache-entry-image
                         (mu4e-avatars-test--entry key))
                        first))))
      (setf (alist-get 'test-double mu4e-avatars-provider-alist) nil))))

(ert-deftest mu4e-avatars-test-local-provider ()
  (skip-unless (image-type-available-p 'svg))
  (mu4e-avatars-test--reset)
  (let* ((file (make-temp-file "mu4e-avatar" nil ".svg"))
         (email "local@example.com")
         (identity (mu4e-avatars-test--identity email))
         (key (mu4e-avatars-identity-key identity)))
    (unwind-protect
        (progn
          (with-temp-file file (insert mu4e-avatars-test--svg))
          (let ((mu4e-avatars-local-avatars `((,email . ,file)))
                (mu4e-avatars-providers '(local initials)))
            (mu4e-avatars-resolve identity)
            (let ((entry (mu4e-avatars-test--entry key)))
              (should (eq (mu4e-avatars--cache-entry-state entry) 'ready))
              (should (mu4e-avatars-test--image-p
                       (mu4e-avatars--cache-entry-image entry))))))
      (delete-file file))))

(ert-deftest mu4e-avatars-test-regexp-local-provider ()
  (skip-unless (image-type-available-p 'svg))
  (let* ((file (make-temp-file "mu4e-avatar" nil ".svg")))
    (unwind-protect
        (progn
          (with-temp-file file (insert mu4e-avatars-test--svg))
          (let ((mu4e-avatars-local-avatars `(("@example\\.com$" . ,file))))
            (should (mu4e-avatars-test--image-p
                     (mu4e-avatars--local-image "someone@example.com")))))
      (delete-file file))))

(ert-deftest mu4e-avatars-test-favicon-falls-back-to-parent-domain ()
  (skip-unless (image-type-available-p 'svg))
  (mu4e-avatars-test--reset)
  (let* ((file (make-temp-file "mu4e-avatar-parent" nil ".svg"))
         (identity (mu4e-avatars-test--identity "x@send.example.com"))
         (key (mu4e-avatars-identity-key identity)))
    (unwind-protect
        (progn
          (with-temp-file file (insert mu4e-avatars-test--svg))
          (let ((mu4e-avatars-providers '(favicon)))
            (cl-letf (((symbol-function 'mu4e-avatars-fetch)
                       (lambda (url _key callback)
                         (funcall callback
                                  (if (string-match-p "send\\.example\\.com" url)
                                      nil
                                    file)))))
              (mu4e-avatars-resolve identity)
              (let ((entry (mu4e-avatars-test--entry key)))
                (should (eq (mu4e-avatars--cache-entry-state entry) 'ready))
                (should (mu4e-avatars-test--image-p
                         (mu4e-avatars--cache-entry-image entry)))))))
      (delete-file file))))

(ert-deftest mu4e-avatars-test-github-provider ()
  (skip-unless (image-type-available-p 'svg))
  (mu4e-avatars-test--reset)
  (let* ((file (make-temp-file "mu4e-avatar-gh" nil ".svg"))
         (dir (make-temp-file "mu4e-avatars-cache-" t))
         (mu4e-avatars-cache-dir (file-name-as-directory dir))
         (identity (mu4e-avatars-test--identity
                    "notifications@github.com" "nik gaffney" "zzkt"))
         (key (mu4e-avatars-identity-key identity))
         (seen-url nil))
    (unwind-protect
        (progn
          (with-temp-file file (insert mu4e-avatars-test--svg))
          (let ((mu4e-avatars-providers '(github)))
            (cl-letf (((symbol-function 'mu4e-avatars-fetch)
                       (lambda (url _key callback)
                         (setq seen-url url)
                         (funcall callback file))))
              (mu4e-avatars-resolve identity)
              (should (string-match-p
                       "avatars\\.githubusercontent\\.com/zzkt" seen-url))
              (let ((entry (mu4e-avatars-test--entry key)))
                (should (eq (mu4e-avatars--cache-entry-state entry) 'ready))
                (should (mu4e-avatars-test--image-p
                         (mu4e-avatars--cache-entry-image entry)))))))
      (delete-directory dir t)
      (delete-file file))))

;;; Prefetching

(ert-deftest mu4e-avatars-test-prefetch-concurrency ()
  (mu4e-avatars-test--reset)
  (let* ((mu4e-avatars-prefetch-concurrency 2)
         (started nil)
         (callbacks nil)
         (identities
          (cl-loop for i below 5
                   collect (mu4e-avatars-test--identity
                            (format "u%d@example.com" i)))))
    (cl-letf (((symbol-function 'mu4e-avatars-resolve)
               (lambda (identity callback)
                 (push identity started)
                 (push callback callbacks)
                 nil)))
      (mu4e-avatars-prefetch identities)
      (should (= (length started) 2))
      (should (= mu4e-avatars--prefetch-active 2))
      ;; Completing one starts exactly one more.
      (funcall (pop callbacks) nil)
      (should (= (length started) 3))
      (while callbacks
        (funcall (pop callbacks) nil))
      (should (= (length started) 5))
      (should (= mu4e-avatars--prefetch-active 0)))))

(ert-deftest mu4e-avatars-test-prefetch-skips-ready ()
  (mu4e-avatars-test--reset)
  (let* ((identity (mu4e-avatars-test--identity "ready@example.com"))
         (key (mu4e-avatars-identity-key identity))
         (mu4e-avatars-prefetch-concurrency 2))
    (puthash key (mu4e-avatars--cache-entry-create
                  :state 'ready :image 'fake)
             mu4e-avatars--cache)
    (cl-letf (((symbol-function 'mu4e-avatars-resolve)
               (lambda (&rest _) (error "must not resolve"))))
      (mu4e-avatars-prefetch (list identity))
      (should (= mu4e-avatars--prefetch-active 0)))))

(ert-deftest mu4e-avatars-test-prefetch-calls-callback ()
  (mu4e-avatars-test--reset)
  (let* ((identity (mu4e-avatars-test--identity "cb@example.com"))
         (mu4e-avatars-prefetch-concurrency 1)
         (seen nil))
    (cl-letf (((symbol-function 'mu4e-avatars-resolve)
               (lambda (identity callback)
                 (funcall callback 'image)
                 nil)))
      (mu4e-avatars-prefetch
       (list identity)
       (lambda (id image) (setq seen (list id image))))
      (should (equal seen (list identity 'image))))))

(ert-deftest mu4e-avatars-test-github-bot-provider-uses-api ()
  (skip-unless (image-type-available-p 'svg))
  (mu4e-avatars-test--reset)
  (let* ((file (make-temp-file "mu4e-avatar-bot" nil ".svg"))
         (dir (make-temp-file "mu4e-avatars-cache-" t))
         (mu4e-avatars-cache-dir (file-name-as-directory dir))
         (identity (mu4e-avatars-test--identity
                    "notifications@github.com" "coderabbitai[bot]"
                    "coderabbitai[bot]"))
         (key (mu4e-avatars-identity-key identity))
         (api-url nil)
         (image-url nil))
    (unwind-protect
        (progn
          (with-temp-file file (insert mu4e-avatars-test--svg))
          (let ((mu4e-avatars-providers '(github)))
            (cl-letf (((symbol-function 'mu4e-avatars--fetch-json)
                       (lambda (url callback)
                         (setq api-url url)
                         (funcall callback
                                  '((avatar_url
                                     . "https://avatars.githubusercontent.com/in/347564?v=4")))))
                      ((symbol-function 'mu4e-avatars-fetch)
                       (lambda (url _key callback)
                         (setq image-url url)
                         (funcall callback file))))
              (mu4e-avatars-resolve identity)
              (should (string-match-p
                       "api\\.github\\.com/users/coderabbitai%5Bbot%5D"
                       api-url))
              (should (equal image-url
                             "https://avatars.githubusercontent.com/in/347564?v=4"))
              (should (eq (mu4e-avatars--cache-entry-state
                           (mu4e-avatars-test--entry key))
                          'ready)))))
      (delete-directory dir t)
      (delete-file file))))

(ert-deftest mu4e-avatars-test-github-human-does-not-use-api ()
  (skip-unless (image-type-available-p 'svg))
  (mu4e-avatars-test--reset)
  (let* ((file (make-temp-file "mu4e-avatar-human" nil ".svg"))
         (dir (make-temp-file "mu4e-avatars-cache-" t))
         (mu4e-avatars-cache-dir (file-name-as-directory dir))
         (identity (mu4e-avatars-test--identity
                    "notifications@github.com" "Nik" "zzkt"))
         (api-called nil)
         (image-url nil))
    (unwind-protect
        (progn
          (with-temp-file file (insert mu4e-avatars-test--svg))
          (let ((mu4e-avatars-providers '(github)))
            (cl-letf (((symbol-function 'mu4e-avatars--fetch-json)
                       (lambda (&rest _) (setq api-called t)))
                      ((symbol-function 'mu4e-avatars-fetch)
                       (lambda (url _key callback)
                         (setq image-url url)
                         (funcall callback file))))
              (mu4e-avatars-resolve identity)
              (should-not api-called)
              (should (string-match-p
                       "avatars\\.githubusercontent\\.com/zzkt" image-url)))))
      (delete-directory dir t)
      (delete-file file))))

;;; Fetchers

(ert-deftest mu4e-avatars-test-curl-fetcher ()
  (skip-unless (executable-find "curl"))
  (skip-unless (image-type-available-p 'png))
  (let* ((src (make-temp-file "mu4e-avatar-src" nil ".png"))
         (dir (make-temp-file "mu4e-avatars-cache-" t))
         (mu4e-avatars-cache-dir (file-name-as-directory dir))
         (key "curl-fetcher-test")
         (done nil)
         (result :unset))
    (unwind-protect
        (progn
          (mu4e-avatars-test--write-image src mu4e-avatars-test--png)
          (mu4e-avatars--fetch-curl (concat "file://" src) key
                                    (lambda (file)
                                      (setq result file done t)))
          (let ((deadline (+ (float-time) 10)))
            (while (and (not done) (< (float-time) deadline))
              (accept-process-output nil 0.05)))
          (should done)
          (should (stringp result))
          (should (file-exists-p result))
          (should (equal (file-attribute-size (file-attributes result))
                         (file-attribute-size (file-attributes src)))))
      (delete-directory dir t)
      (delete-file src))))

(ert-deftest mu4e-avatars-test-fetcher-function-selection ()
  (let ((mu4e-avatars-fetcher #'ignore))
    (should (eq (mu4e-avatars-fetcher-function) #'ignore)))
  (skip-unless (executable-find "curl"))
  (let ((mu4e-avatars-fetcher 'curl))
    (should (eq (mu4e-avatars-fetcher-function) #'mu4e-avatars--fetch-curl))))

;;; mu4e integration: GitHub identity

(ert-deftest mu4e-avatars-test-github-sender-from-file ()
  (mu4e-avatars-test--reset)
  (let ((file (make-temp-file "mu4e-github-mail" nil ".eml")))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "From: \"nik gaffney\" <notifications@github.com>\n"
                    "X-Github-Sender: zzkt\n"
                    "\nBody\n"))
          (cl-letf (((symbol-function 'mu4e-message-field)
                     (lambda (_msg field)
                       (pcase field
                         (:from (list (list :name "nik gaffney"
                                            :email "notifications@github.com")))
                         (:message-id "id-123")
                         (:path file))))
                    ((symbol-function 'mu4e-contact-name)
                     (lambda (contact) (plist-get contact :name)))
                    ((symbol-function 'mu4e-contact-email)
                     (lambda (contact) (plist-get contact :email))))
            (should (equal (mu4e-avatars--github-sender 'msg) "zzkt"))
            (let ((identity (mu4e-avatars--identity-for-message 'msg)))
              (should (equal (mu4e-avatars-identity-email identity)
                             "notifications@github.com"))
              (should (equal (mu4e-avatars-identity-name identity) "nik gaffney"))
              (should (equal (mu4e-avatars-identity-github identity) "zzkt")))
            (should (equal (gethash "id-123"
                                    mu4e-avatars--github-message->user)
                           "zzkt"))))
      (delete-file file))))

(ert-deftest mu4e-avatars-test-github-bot-sender ()
  (let ((file (make-temp-file "mu4e-github-bot" nil ".eml")))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "From: \"cubic-dev-ai[bot]\" <notifications@github.com>\n"
                    "X-Github-Sender: cubic-dev-ai[bot]\n"
                    "\nBody\n"))
          (cl-letf (((symbol-function 'mu4e-message-field)
                     (lambda (_msg field)
                       (pcase field
                         (:from (list (list :name "cubic-dev-ai[bot]"
                                            :email "notifications@github.com")))
                         (:path file))))
                    ((symbol-function 'mu4e-contact-name)
                     (lambda (contact) (plist-get contact :name)))
                    ((symbol-function 'mu4e-contact-email)
                     (lambda (contact) (plist-get contact :email))))
            (should (equal (mu4e-avatars--github-sender 'msg)
                           "cubic-dev-ai[bot]"))
            (should (equal (url-hexify-string "cubic-dev-ai[bot]")
                           "cubic-dev-ai%5Bbot%5D"))))
      (delete-file file))))

;;; mu4e integration: view

(ert-deftest mu4e-avatars-test-view-inserts-into-from-line ()
  (skip-unless (image-type-available-p 'svg))
  (mu4e-avatars-test--reset)
  (let ((mu4e-avatars-providers '(initials)))
    (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _) t))
              ((symbol-function 'mu4e-message-field)
               (lambda (_msg _field)
                 (list (list :name "Alice" :email "alice@example.com"))))
              ((symbol-function 'mu4e-contact-name)
               (lambda (contact) (plist-get contact :name)))
              ((symbol-function 'mu4e-contact-email)
               (lambda (contact) (plist-get contact :email))))
      (with-temp-buffer
        (insert "From: Alice <alice@example.com>\nSubject: X\n\nBody\n")
        (mu4e-avatars--insert-for-message 'msg)
        (should (string-match-p
                 (regexp-quote (concat "From: " mu4e-avatars--placeholder " Alice"))
                 (buffer-string)))
        (should (seq-some (lambda (overlay)
                            (overlay-get overlay 'mu4e-avatars))
                          (overlays-in (point-min) (point-max))))))))

(ert-deftest mu4e-avatars-test-view-uses-cached-image ()
  (skip-unless (image-type-available-p 'svg))
  (mu4e-avatars-test--reset)
  (let* ((identity (mu4e-avatars-test--identity
                    "cached-view@example.com" "Cached"))
         (key (mu4e-avatars-identity-key identity))
         (image (create-image mu4e-avatars-test--svg 'svg t)))
    (puthash key (mu4e-avatars--cache-entry-create :state 'ready :image image)
             mu4e-avatars--cache)
    (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _) t))
              ((symbol-function 'mu4e-message-field)
               (lambda (_msg _field)
                 (list (list :name "Cached" :email "cached-view@example.com"))))
              ((symbol-function 'mu4e-contact-name)
               (lambda (contact) (plist-get contact :name)))
              ((symbol-function 'mu4e-contact-email)
               (lambda (contact) (plist-get contact :email))))
      (with-temp-buffer
        (insert "From: Cached <cached-view@example.com>\nSubject: X\n\nBody\n")
        (mu4e-avatars--insert-for-message 'msg)
        (let ((overlay (seq-find (lambda (o) (overlay-get o 'mu4e-avatars))
                                 (overlays-in (point-min) (point-max)))))
          (should overlay)
          ;; A warm cache must replace the initials immediately.
          (should (eq (overlay-get overlay 'display) image)))))))

;;; mu4e integration: headers

(ert-deftest mu4e-avatars-test-headers-image-from-cache ()
  (skip-unless (image-type-available-p 'png))
  (let* ((dir (make-temp-file "mu4e-avatars-cache-" t))
         (mu4e-avatars-cache-dir (file-name-as-directory dir))
         (mu4e-avatars-headers-size 16)
         (email "cached@example.com")
         (file (mu4e-avatars--cache-file (mu4e-avatars--key email))))
    (unwind-protect
        (progn
          (mu4e-avatars-test--write-image file mu4e-avatars-test--png)
          (should (mu4e-avatars-test--image-p
                   (mu4e-avatars--headers-image email))))
      (delete-directory dir t))))

(ert-deftest mu4e-avatars-test-headers-image-skips-github-email-cache ()
  (skip-unless (image-type-available-p 'svg))
  (skip-unless (image-type-available-p 'png))
  (let* ((dir (make-temp-file "mu4e-avatars-cache-" t))
         (mu4e-avatars-cache-dir (file-name-as-directory dir))
         (mu4e-avatars-headers-size 16)
         (email "notifications@github.com")
         (file (mu4e-avatars--cache-file (mu4e-avatars--key email))))
    (unwind-protect
        (progn
          (mu4e-avatars-test--write-image file mu4e-avatars-test--png)
          ;; Without an actor the stale favicon is ignored: initials.
          (let ((image (mu4e-avatars--headers-image email "nik gaffney")))
            (should (mu4e-avatars-test--image-p image))
            (should (eq (plist-get (cdr image) :type) 'svg)))
          ;; With an actor, the actor-keyed cache is used.
          (let* ((gh (mu4e-avatars-identity-key
                      (mu4e-avatars-test--identity email nil "zzkt")))
                 (gh-file (mu4e-avatars--cache-file gh)))
            (mu4e-avatars-test--write-image gh-file mu4e-avatars-test--png)
            (should (eq (plist-get
                         (cdr (mu4e-avatars--headers-image
                               email "nik gaffney" "zzkt"))
                         :type)
                        'png))))
      (delete-directory dir t))))

(ert-deftest mu4e-avatars-test-headers-from-value ()
  (skip-unless (image-type-available-p 'svg))
  (mu4e-avatars-test--reset)
  (let ((mu4e-avatars-headers-size 16))
    (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _) t))
              ((symbol-function 'mu4e-message-field)
               (lambda (_msg _field)
                 (list (list :name "Alice" :email "alice@example.com"))))
              ((symbol-function 'mu4e-contact-email)
               (lambda (contact) (plist-get contact :email)))
              ((symbol-function 'mu4e-contact-name)
               (lambda (contact) (plist-get contact :name))))
      (let ((value (mu4e-avatars--headers-from-value
                    (lambda (_msg _field) "Alice") 'msg :from)))
        (should (string-prefix-p mu4e-avatars--placeholder value))
        (should (mu4e-avatars-test--image-p
                 (get-text-property 0 'display value)))
        (should (equal (mu4e-avatars--headers-from-value
                        (lambda (_msg _field) "subj") 'msg :subject)
                       "subj"))))))

(ert-deftest mu4e-avatars-test-updates-headers-row-in-place ()
  (skip-unless (image-type-available-p 'png))
  (let* ((dir (make-temp-file "mu4e-avatars-cache-" t))
         (mu4e-avatars-cache-dir (file-name-as-directory dir))
         (mu4e-avatars-headers-size 16)
         (email "row@example.com")
         (file (mu4e-avatars--cache-file (mu4e-avatars--key email)))
         (msg (list :message-id "row-1"
                    :from (list (list :name "Row" :email email)))))
    (unwind-protect
        (progn
          (mu4e-avatars-test--write-image file mu4e-avatars-test--png)
          (let ((headers (get-buffer-create "*mu4e-headers*")))
            (unwind-protect
                (with-current-buffer headers
                  (erase-buffer)
                  (insert (propertize
                           (concat "From " mu4e-avatars--placeholder " Row\n")
                           'msg msg))
                  (cl-letf (((symbol-function 'mu4e-message-field)
                             (lambda (m field) (plist-get m field)))
                            ((symbol-function 'mu4e-contact-email)
                             (lambda (contact) (plist-get contact :email)))
                            ((symbol-function 'mu4e-contact-name)
                             (lambda (contact) (plist-get contact :name))))
                    (mu4e-avatars--update-headers-rows
                     (mu4e-avatars-test--identity email "Row"))
                    (goto-char (point-min))
                    (search-forward mu4e-avatars--placeholder)
                    (let ((image (get-text-property (1- (point)) 'display)))
                      (should (mu4e-avatars-test--image-p image))
                      (should (eq (plist-get (cdr image) :type) 'png)))))
              (kill-buffer headers))))
      (delete-directory dir t))))

;;; mu4e integration: actor scanning and prefetch

(ert-deftest mu4e-avatars-test-apply-actor-scan ()
  (mu4e-avatars-test--reset)
  (let* ((path "/mail/cur/1:2,S")
         (id "id-1")
         (info (let ((table (make-hash-table :test #'equal)))
                 (puthash path (list path id "Nik") table)
                 table))
         (buffer (generate-new-buffer " *actor-scan*"))
         (prefetched nil))
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (insert path ":X-GitHub-Sender: zzkt\n"))
          (cl-letf (((symbol-function 'mu4e-avatars-prefetch)
                     (lambda (identities _callback)
                       (setq prefetched identities)))
                    ((symbol-function 'mu4e-avatars--update-headers-rows)
                     (lambda (_identity) nil)))
            (mu4e-avatars--apply-actor-scan buffer info)
            (should (equal (gethash id mu4e-avatars--github-message->user)
                           "zzkt"))
            (should (= (length prefetched) 1))
            (should (equal (mu4e-avatars-identity-github (car prefetched))
                           "zzkt"))))
      (kill-buffer buffer))))

(ert-deftest mu4e-avatars-test-headers-scan-collects-senders ()
  (mu4e-avatars-test--reset)
  (let ((mu4e-avatars-headers-mode t)
        (prefetched nil)
        (scanned nil)
        (headers (get-buffer-create "*mu4e-headers*")))
    (unwind-protect
        (progn
          (puthash "gh-known" "zzkt" mu4e-avatars--github-message->user)
          (with-current-buffer headers
            (erase-buffer)
            (insert
             (propertize
              "gh\n" 'msg (list :from '((:name "Nik" :email "notifications@github.com"))
                                :message-id "gh-1" :path "/mail/gh"))
             (propertize
              "gh-known\n" 'msg (list :from '((:name "Nik" :email "notifications@github.com"))
                                      :message-id "gh-known" :path "/mail/gh2"))
             (propertize
              "plain\n" 'msg (list :from '((:name "Alice" :email "alice@example.com"))
                                   :message-id "plain-1" :path "/mail/plain"))))
          (cl-letf (((symbol-function 'mu4e-message-field)
                     (lambda (msg field) (plist-get msg field)))
                    ((symbol-function 'mu4e-contact-name)
                     (lambda (contact) (plist-get contact :name)))
                    ((symbol-function 'mu4e-contact-email)
                     (lambda (contact) (plist-get contact :email)))
                    ((symbol-function 'mu4e-avatars-prefetch)
                     (lambda (identities _callback)
                       (setq prefetched identities)))
                    ((symbol-function 'mu4e-avatars--start-actor-scan)
                     (lambda (rows) (setq scanned rows))))
            (mu4e-avatars--headers-scan-actors)
            (should (= (length scanned) 1))
            (should (= (length prefetched) 2))
            (should (seq-some
                     (lambda (identity)
                       (equal (mu4e-avatars-identity-github identity) "zzkt"))
                     prefetched))
            (should (seq-some
                     (lambda (identity)
                       (equal (mu4e-avatars-identity-email identity)
                              "alice@example.com"))
                     prefetched))))
      (kill-buffer headers))))

(ert-deftest mu4e-avatars-test-updates-all-rows-of-same-actor ()
  (skip-unless (image-type-available-p 'png))
  (mu4e-avatars-test--reset)
  (let* ((dir (make-temp-file "mu4e-avatars-cache-" t))
         (mu4e-avatars-cache-dir (file-name-as-directory dir))
         (mu4e-avatars-headers-size 16)
         (identity (mu4e-avatars-test--identity
                    "notifications@github.com" "Nik" "zzkt"))
         (file (mu4e-avatars--cache-file
                (mu4e-avatars-identity-key identity)))
         (headers (get-buffer-create "*mu4e-headers*")))
    (unwind-protect
        (progn
          (mu4e-avatars-test--write-image file mu4e-avatars-test--png)
          (puthash "gh-a" "zzkt" mu4e-avatars--github-message->user)
          (puthash "gh-b" "zzkt" mu4e-avatars--github-message->user)
          (with-current-buffer headers
            (erase-buffer)
            (dolist (id '("gh-a" "gh-b"))
              (insert
               (propertize
                (concat "From " mu4e-avatars--placeholder " Nik\n")
                'msg (list :message-id id
                           :from '((:name "Nik"
                                    :email "notifications@github.com"))))))
            (cl-letf (((symbol-function 'mu4e-message-field)
                       (lambda (msg field) (plist-get msg field)))
                      ((symbol-function 'mu4e-contact-email)
                       (lambda (contact) (plist-get contact :email)))
                      ((symbol-function 'mu4e-contact-name)
                       (lambda (contact) (plist-get contact :name))))
              (mu4e-avatars--update-headers-rows identity))
            (goto-char (point-min))
            (let ((images 0))
              (while (search-forward mu4e-avatars--placeholder nil t)
                (let ((image (get-text-property (1- (point)) 'display)))
                  (when (eq (plist-get (cdr image) :type) 'png)
                    (setq images (1+ images)))))
              (should (= images 2)))))
      (when (buffer-live-p headers)
        (kill-buffer headers))
      (delete-directory dir t))))

(provide 'mu4e-avatars-tests)
;;; mu4e-avatars-tests.el ends here
