;;; spacemacs.el --- optional glue for the author's Spacemacs setup -*- lexical-binding: t; -*-

;;; Commentary:

;; `cpp-devdocs-setup' already binds `C-/', `C-_' and `C-?' in C++ buffers.
;; The only thing this author adds on top is what those keys do inside a
;; company popup, where the popup's own map wins.
;;
;; Put the three commands below into `dotspacemacs/user-config' (or drop the
;; whole file into `dotspacemacs-additional-packages' via
;; `(spacemacs | :location ...)' style loading), then keep the
;; `company-active-map' bindings that follow.
;;
;; Note the non-C++ branches: they only make sense with `helm-company'
;; installed and with undo/redo on those chords, which is a personal choice -
;; adjust or delete them freely.

;;; Code:

(defun my/cpp-devdocs-company-slash ()
  "Use DevDocs in C++, retaining Helm Company elsewhere."
  (interactive)
  (if (derived-mode-p 'c++-mode 'c++-ts-mode)
      (cpp-devdocs-at-point)
    (call-interactively #'helm-company)))

(defun my/cpp-devdocs-company-question ()
  "Use DevDocs in C++, retaining redo elsewhere."
  (interactive)
  (if (derived-mode-p 'c++-mode 'c++-ts-mode)
      (cpp-devdocs-at-point)
    (call-interactively #'undo-redo)))

(defun my/cpp-devdocs-company-underscore ()
  "Use DevDocs in C++, retaining undo elsewhere."
  (interactive)
  (if (derived-mode-p 'c++-mode 'c++-ts-mode)
      (cpp-devdocs-at-point)
    (call-interactively #'undo)))

(with-eval-after-load 'company
  (define-key company-active-map (kbd "C-/") #'my/cpp-devdocs-company-slash)
  (define-key company-active-map (kbd "C-?") #'my/cpp-devdocs-company-question)
  (define-key company-active-map (kbd "C-_") #'my/cpp-devdocs-company-underscore))

(provide 'my-cpp-devdocs-example)

;;; spacemacs.el ends here
