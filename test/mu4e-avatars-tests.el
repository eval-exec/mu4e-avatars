;;; mu4e-avatars-tests.el --- Tests for mu4e-avatars  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Eval Exec

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Run with: make test

;;; Code:

(require 'ert)
(require 'mu4e-avatars)

(defconst mu4e-avatars-test--svg
  (concat "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"10\" height=\"10\">"
          "<rect width=\"10\" height=\"10\" fill=\"red\"/></svg>"))

(defun mu4e-avatars-test--reset ()
  "Reset the in-memory cache before each test."
  (clrhash mu4e-avatars--cache))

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
  (should (imagep (mu4e-avatars-initials "x@example.com" "Eval Exec"))))

;;; Provider chain

(ert-deftest mu4e-avatars-test-chain-falls-through-to-missing ()
  (mu4e-avatars-test--reset)
  (let ((mu4e-avatars-providers '(gravatar favicon)))
    (cl-letf (((symbol-function 'mu4e-avatars--fetch)
               (lambda (_url _key callback) (funcall callback nil))))
      (let* ((email "a@b.com") (key (mu4e-avatars--key email)))
        (mu4e-avatars--refresh email key nil)
        (should (eq (plist-get (gethash key mu4e-avatars--cache) :state)
                    'missing))))))

(ert-deftest mu4e-avatars-test-chain-falls-through-to-initials ()
  (skip-unless (image-type-available-p 'svg))
  (mu4e-avatars-test--reset)
  (let ((mu4e-avatars-providers '(gravatar initials)))
    (cl-letf (((symbol-function 'mu4e-avatars--fetch)
               (lambda (_url _key callback) (funcall callback nil))))
      (let* ((email "a@b.com") (key (mu4e-avatars--key email)))
        (mu4e-avatars--refresh email key nil)
        (let ((entry (gethash key mu4e-avatars--cache)))
          (should (eq (plist-get entry :state) 'ready))
          (should (imagep (plist-get entry :image))))))))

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
            (mu4e-avatars--refresh email key nil)
            (let ((entry (gethash key mu4e-avatars--cache)))
              (should (eq (plist-get entry :state) 'ready))
              (should (imagep (plist-get entry :image))))))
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
            (should (imagep (mu4e-avatars--local-image email)))))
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

(provide 'mu4e-avatars-tests)
;;; mu4e-avatars-tests.el ends here
