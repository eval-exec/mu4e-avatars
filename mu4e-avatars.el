;;; mu4e-avatars.el --- Show sender avatars in mu4e  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Eval Exec

;; Author: Eval Exec <execvy@gmail.com>
;; URL: https://github.com/eval-exec/mu4e-avatars
;; Version: 0.6.3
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

;; Display sender avatars in mu4e.
;;
;; Architecture:
;;
;;   mu4e-avatars-core   identity, cache, providers, fetchers; no mu4e
;;   mu4e-avatars-mu4e   view and headers adapters; no resolution logic
;;   mu4e-avatars        this facade
;;
;; Avatar sources are ordered providers (`mu4e-avatars-providers').
;; Resolution is asynchronous and cached; see README.md.

;;; Code:

(require 'mu4e-avatars-core)
(require 'mu4e-avatars-mu4e)

(provide 'mu4e-avatars)
;;; mu4e-avatars.el ends here
