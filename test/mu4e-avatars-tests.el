;;; mu4e-avatars-tests.el --- Tests for mu4e-avatars  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Eval Exec

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Run with: make test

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

(defun mu4e-avatars-test--reset ()
  "Reset the in-memory cache before each test."
  (clrhash mu4e-avatars--cache))

(defun mu4e-avatars-test--image-p (object)
  "Non-nil when OBJECT is an Emacs image.
Older Emacsen in CI may lack `imagep'."
  (and (consp object) (eq (car object) 'image)))

;;; Pure helpers

(ert-deftest mu4e-avatars-test-normalize-and-key ()
  (mu4e-avatars-test--reset)
  (should (equal (mu4e-avatars--normalize "  Foo@Example.COM ") "foo@example.com"))
  (should (equal (mu4e-avatars--key "Foo@Example.COM")
                 (md5 "foo@example.com"))))

(ert-deftest mu4e-avatars-test-domain ()
  (mu4e-avatars-test--reset)
  (should (equal (mu4e-avatars--domain "Foo@Example.COM") "example.com"))
  (should-not (mu4e-avatars--domain "nodomain")))

(ert-deftest mu4e-avatars-test-initials-text ()
  (mu4e-avatars-test--reset)
  (should (equal (mu4e-avatars--initials-text "x@example.com" "Eval Exec") "EE"))
  (should (equal (mu4e-avatars--initials-text "x@example.com" "Eval") "E"))
  (should (equal (mu4e-avatars--initials-text "x@example.com" "  ") "X"))
  (should (equal (mu4e-avatars--initials-text "x@example.com" nil) "X")))

(ert-deftest mu4e-avatars-test-color-is-stable ()
  (mu4e-avatars-test--reset)
  (should (equal (mu4e-avatars--color "A@B.com")
                 (mu4e-avatars--color "a@b.com"))))

(ert-deftest mu4e-avatars-test-initials-image ()
  (skip-unless (image-type-available-p 'svg))
  (mu4e-avatars-test--reset)
  (should (mu4e-avatars-test--image-p (mu4e-avatars-initials "x@example.com" "Eval Exec"))))

(ert-deftest mu4e-avatars-test-http-status ()
  (with-temp-buffer
    (insert "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\n\r\n")
    (should (= (mu4e-avatars--http-status) 200)))
  (with-temp-buffer
    (insert "HTTP/2 404 Not Found\r\n\r\n")
    (should (= (mu4e-avatars--http-status) 404))))

(ert-deftest mu4e-avatars-test-favicon-domains ()
  (should (equal (mu4e-avatars--favicon-domains "x@send.example.com")
                 '("send.example.com" "example.com")))
  (should (equal (mu4e-avatars--favicon-domains "x@github.com")
                 '("github.com")))
  (should-not (mu4e-avatars--favicon-domains "no-domain")))

;;; Provider chain

(ert-deftest mu4e-avatars-test-chain-falls-through-to-missing ()
  (mu4e-avatars-test--reset)
  (let ((mu4e-avatars-providers '(gravatar favicon)))
    (cl-letf (((symbol-function 'mu4e-avatars--fetch)
               (lambda (_url _key callback) (funcall callback nil))))
      (let* ((email "a@b.com") (key (mu4e-avatars--key email)))
        (mu4e-avatars--refresh (list :email email) key nil)
        (should (eq (plist-get (gethash key mu4e-avatars--cache) :state)
                    'missing))))))

(ert-deftest mu4e-avatars-test-chain-falls-through-to-initials ()
  (skip-unless (image-type-available-p 'svg))
  (mu4e-avatars-test--reset)
  (let ((mu4e-avatars-providers '(gravatar initials)))
    (cl-letf (((symbol-function 'mu4e-avatars--fetch)
               (lambda (_url _key callback) (funcall callback nil))))
      (let* ((email "a@b.com") (key (mu4e-avatars--key email)))
        (mu4e-avatars--refresh (list :email email) key nil)
        (let ((entry (gethash key mu4e-avatars--cache)))
          (should (eq (plist-get entry :state) 'ready))
          (should (mu4e-avatars-test--image-p (plist-get entry :image))))))))

(ert-deftest mu4e-avatars-test-favicon-falls-back-to-parent-domain ()
  (skip-unless (image-type-available-p 'svg))
  (mu4e-avatars-test--reset)
  (let* ((file (make-temp-file "mu4e-avatar-parent" nil ".svg"))
         (email "x@send.example.com")
         (key (mu4e-avatars--key email)))
    (unwind-protect
        (progn
          (with-temp-file file (insert mu4e-avatars-test--svg))
          (let ((mu4e-avatars-providers '(favicon)))
            (cl-letf (((symbol-function 'mu4e-avatars--fetch)
                       (lambda (url _key callback)
                         ;; The sending subdomain has no favicon; the parent
                         ;; domain does.
                         (funcall callback
                                  (if (string-match-p "send\\.example\\.com" url)
                                      nil
                                    file)))))
              (mu4e-avatars--refresh (list :email email) key nil)
              (let ((entry (gethash key mu4e-avatars--cache)))
                (should (eq (plist-get entry :state) 'ready))
                (should (mu4e-avatars-test--image-p
                         (plist-get entry :image)))))))
      (delete-file file))))

(ert-deftest mu4e-avatars-test-local-provider ()
  (skip-unless (image-type-available-p 'svg))
  (mu4e-avatars-test--reset)
  (let* ((file (make-temp-file "mu4e-avatar" nil ".svg"))
         (email "local@example.com")
         (key (mu4e-avatars--key email)))
    (unwind-protect
        (progn
          (with-temp-file file (insert mu4e-avatars-test--svg))
          (let ((mu4e-avatars-local-avatars `((,email . ,file)))
                (mu4e-avatars-providers '(local initials)))
            (mu4e-avatars--refresh (list :email email) key nil)
            (let ((entry (gethash key mu4e-avatars--cache)))
              (should (eq (plist-get entry :state) 'ready))
              (should (mu4e-avatars-test--image-p (plist-get entry :image))))))
      (delete-file file))))

(ert-deftest mu4e-avatars-test-regexp-local-provider ()
  (skip-unless (image-type-available-p 'svg))
  (mu4e-avatars-test--reset)
  (let* ((file (make-temp-file "mu4e-avatar" nil ".svg"))
         (email "someone@example.com"))
    (unwind-protect
        (progn
          (with-temp-file file (insert mu4e-avatars-test--svg))
          (let ((mu4e-avatars-local-avatars `(("@example\\.com$" . ,file))))
            (should (mu4e-avatars-test--image-p (mu4e-avatars--local-image email)))))
      (delete-file file))))

;;; Public API

(ert-deftest mu4e-avatars-test-cache-hit ()
  (mu4e-avatars-test--reset)
  (let* ((email "cached@example.com")
         (key (mu4e-avatars--key email))
         ;; A plain marker is enough: `mu4e-avatars-get' returns the cached
         ;; object unchanged, and this keeps the test independent of SVG.
         (image 'fake-image))
    (puthash key (list :state 'ready :image image) mu4e-avatars--cache)
    (should (eq (mu4e-avatars-get email) image))))

(ert-deftest mu4e-avatars-test-get-rejects-non-address ()
  (mu4e-avatars-test--reset)
  (should-not (mu4e-avatars-get "not-an-address"))
  (should-not (mu4e-avatars-get nil)))

(ert-deftest mu4e-avatars-test-negative-cache ()
  (mu4e-avatars-test--reset)
  (let* ((email "missing@example.com")
         (key (mu4e-avatars--key email))
         (fetched nil))
    (puthash key (list :state 'missing
                       :expires (+ (float-time) 3600))
             mu4e-avatars--cache)
    (cl-letf (((symbol-function 'mu4e-avatars--fetch)
               (lambda (&rest _) (setq fetched t))))
      (should-not (mu4e-avatars-get email))
      (should-not fetched))))

;;; Fetching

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
          (let ((coding-system-for-write 'no-conversion))
            (with-temp-file src
              (set-buffer-multibyte nil)
              (insert (base64-decode-string mu4e-avatars-test--png))))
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

;;; Sizes

(ert-deftest mu4e-avatars-test-pixel-size ()
  (should (= (mu4e-avatars--pixel-size 32) 32))
  (should (integerp (mu4e-avatars--pixel-size 'auto))))

;;; View integration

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
  (let* ((email "cached-view@example.com")
         (key (mu4e-avatars--key email))
         (image (create-image mu4e-avatars-test--svg 'svg t)))
    (puthash key (list :state 'ready :image image) mu4e-avatars--cache)
    (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _) t))
              ((symbol-function 'mu4e-message-field)
               (lambda (_msg _field)
                 (list (list :name "Cached" :email email))))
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
          ;; Regression: a warm cache must replace the initials, not be
          ;; ignored because the callback is not called.
          (should (eq (overlay-get overlay 'display) image)))))))

;;; Headers list

(ert-deftest mu4e-avatars-test-headers-image-from-cache ()
  (skip-unless (image-type-available-p 'png))
  (let* ((dir (make-temp-file "mu4e-avatars-cache-" t))
         (mu4e-avatars-cache-dir (file-name-as-directory dir))
         (mu4e-avatars-headers-size 16)
         (email "cached@example.com")
         (file (mu4e-avatars--cache-file (mu4e-avatars--key email))))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'no-conversion))
            (with-temp-file file
              (set-buffer-multibyte nil)
              (insert (base64-decode-string mu4e-avatars-test--png))))
          (should (mu4e-avatars-test--image-p (mu4e-avatars--headers-image email))))
      (delete-directory dir t))))

(ert-deftest mu4e-avatars-test-headers-image-skips-github-email-cache ()
  (skip-unless (image-type-available-p 'svg))
  (skip-unless (image-type-available-p 'png))
  (mu4e-avatars-test--reset)
  (let* ((dir (make-temp-file "mu4e-avatars-cache-" t))
         (mu4e-avatars-cache-dir (file-name-as-directory dir))
         (mu4e-avatars-headers-size 16)
         (email "notifications@github.com")
         (file (mu4e-avatars--cache-file (mu4e-avatars--key email))))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'no-conversion))
            (with-temp-file file
              (set-buffer-multibyte nil)
              (insert (base64-decode-string mu4e-avatars-test--png))))
          ;; Without a known actor the stale email-keyed favicon must be
          ;; ignored, so initials are used.
          (let ((image (mu4e-avatars--headers-image email "nik gaffney")))
            (should (mu4e-avatars-test--image-p image))
            (should (eq (plist-get (cdr image) :type) 'svg)))
          ;; With an actor, that actor's cached image is used.
          (let* ((gh (mu4e-avatars--identity-key
                      (list :email email :github "zzkt")))
                 (gh-file (mu4e-avatars--cache-file gh)))
            (let ((coding-system-for-write 'no-conversion))
              (with-temp-file gh-file
                (set-buffer-multibyte nil)
                (insert (base64-decode-string mu4e-avatars-test--png))))
            (should (eq (plist-get (cdr (mu4e-avatars--headers-image
                                         email "nik gaffney" "zzkt"))
                                   :type)
                        'png))))
      (delete-directory dir t))))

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
          (let ((coding-system-for-write 'no-conversion))
            (with-temp-file file
              (set-buffer-multibyte nil)
              (insert (base64-decode-string mu4e-avatars-test--png))))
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
                     (list :email email :name "Row"))
                    (goto-char (point-min))
                    (search-forward mu4e-avatars--placeholder)
                    (let ((image (get-text-property (1- (point)) 'display)))
                      (should (mu4e-avatars-test--image-p image))
                      (should (eq (plist-get (cdr image) :type) 'png)))))
              (kill-buffer headers))))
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
        (should (mu4e-avatars-test--image-p (get-text-property 0 'display value)))
        (should (equal (mu4e-avatars--headers-from-value
                        (lambda (_msg _field) "subj") 'msg :subject)
                       "subj"))))))

;;; GitHub notifications

(ert-deftest mu4e-avatars-test-github-identity-key ()
  (should (equal (mu4e-avatars--identity-key
                  (list :email "notifications@github.com" :github "zzkt"))
                 (md5 "github:zzkt")))
  (should (equal (mu4e-avatars--identity-key (list :email "A@B.com"))
                 (md5 "a@b.com"))))

(ert-deftest mu4e-avatars-test-github-sender-from-file ()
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
            (should (equal (mu4e-avatars--identity-for-message 'msg)
                           (list :email "notifications@github.com"
                                 :name "nik gaffney"
                                 :github "zzkt")))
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

(ert-deftest mu4e-avatars-test-github-provider ()
  (skip-unless (image-type-available-p 'svg))
  (mu4e-avatars-test--reset)
  (let* ((file (make-temp-file "mu4e-avatar-gh" nil ".svg"))
         (identity (list :email "notifications@github.com"
                         :name "nik gaffney" :github "zzkt"))
         (key (mu4e-avatars--identity-key identity))
         (seen-url nil))
    (unwind-protect
        (progn
          (with-temp-file file (insert mu4e-avatars-test--svg))
          (let ((mu4e-avatars-providers '(github)))
            (cl-letf (((symbol-function 'mu4e-avatars--fetch)
                       (lambda (url _key callback)
                         (setq seen-url url)
                         (funcall callback file))))
              (mu4e-avatars--refresh identity key nil)
              (should (string-match-p "avatars\\.githubusercontent\\.com/zzkt"
                                      seen-url))
              (let ((entry (gethash key mu4e-avatars--cache)))
                (should (eq (plist-get entry :state) 'ready))
                (should (mu4e-avatars-test--image-p
                         (plist-get entry :image)))))))
      (delete-file file))))

(provide 'mu4e-avatars-tests)
;;; mu4e-avatars-tests.el ends here
