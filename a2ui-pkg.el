;;; a2ui-pkg.el --- Native A2UI client and renderer for Emacs  -*- lexical-binding: t; no-byte-compile: t -*-

;; Copyright (C) 2026 The a2ui.el contributors

;; Author: a2ui.el contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.4") (vui "1.4.0") (vui-modes "0.1.0"))
;; Keywords: tools, hypermedia
;; SPDX-License-Identifier: Apache-2.0

;;; Commentary:

;; Package descriptor for the native A2UI client.  The real sources
;; are a2ui.el, a2ui-core.el, a2ui-render.el, a2ui-widgets.el and the
;; two transports.

;;; Code:


(define-package "a2ui" "0.1.0"
  "Native A2UI client and renderer for Emacs"
  '((emacs "29.4") (vui "1.4.0") (vui-modes "0.1.0"))
  :keywords '("tools" "hypermedia")
  :maintainer '("a2ui.el contributors")
  :authors '("a2ui.el contributors")
  :url "https://github.com/vasily-fedorov/a2ui.el")

;;; a2ui-pkg.el ends here
