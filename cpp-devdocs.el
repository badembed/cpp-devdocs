;;; cpp-devdocs.el --- clangd-aware C++ DevDocs lookup -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Alex Antonov
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (devdocs "0.1") (lsp-mode "8.0"))
;; Keywords: c, languages, tools
;; License: GPL-3.0-or-later

;;; Commentary:

;; Open the installed C++ DevDocs article for the standard container or
;; member at point.  The type of the expression is asked from clangd rather
;; than guessed from the identifier, so `que.' resolves to `std::priority_queue'
;; and `lifo.' to `std::stack' even though the two offer the same members.
;;
;; The lookup runs a chain of increasingly weaker sources and never guesses
;; silently:
;;
;;   1. `textDocument/hover' on the member, whose "// In X<...>" line names
;;      the owning class;
;;   2. `textDocument/hover' on the receiver (works when the member access is
;;      already syntactically complete);
;;   3. `textDocument/hover' at the receiver's declaration, which is where
;;      clangd spells out the canonical type (`auto' and typedefs included) -
;;      needed for a bare dot such as `que.', where hover at point is empty;
;;   4. member completion matching, only when no declaration is reachable.
;;      It compares clangd's member labels with the member lists of the
;;      installed container articles and asks the user when two candidates
;;      are equally close.
;;
;; See `cpp-devdocs-setup' for the entry point and README.md for the
;; prerequisites (clangd, lsp-mode, the devdocs package and its C++ dataset).

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defvar devdocs-data-dir)

(declare-function devdocs--doc-metadata "devdocs" (slug))
(declare-function devdocs--index "devdocs" (doc kind))
(declare-function devdocs--render "devdocs" (entry))
(declare-function devdocs-goto-target "devdocs" ())
(declare-function lsp-request "lsp-mode" (method params &rest args))
(declare-function lsp--text-document-position-params "lsp-mode" ())
(declare-function lsp-completion-list? "lsp-mode" (list))
(declare-function lsp:completion-list-items "lsp-mode" (list))
(declare-function lsp:completion-item-label "lsp-mode" (item))

(defgroup cpp-devdocs nil
  "Look up the C++ reference in DevDocs from clangd's type information."
  :group 'tools
  :prefix "cpp-devdocs-")

(defcustom cpp-devdocs-containers
  '("vector" "list" "deque" "array" "forward_list" "inplace_vector"
    "map" "multimap" "unordered_map" "unordered_multimap"
    "set" "multiset" "unordered_set" "unordered_multiset"
    "stack" "queue" "priority_queue"
    "optional" "variant" "any" "expected" "pair" "tuple"
    "span" "string_view" "basic_string_view"
    "unique_ptr" "shared_ptr" "weak_ptr" "basic_string")
  "Types tried when the container can only be guessed from member completions.
Guessing is the last resort: hover answers are taken as they come, whether or
not the type is listed here."
  :type '(repeat string))

(defcustom cpp-devdocs-aliases
  '(("string" . "basic_string")
    ("wstring" . "basic_string")
    ("u16string" . "basic_string")
    ("u32string" . "basic_string")
    ("string_view" . "basic_string_view")
    ("wstring_view" . "basic_string_view")
    ("u16string_view" . "basic_string_view")
    ("u32string_view" . "basic_string_view"))
  "Type aliases whose article the C++ DevDocs index files under another name.
Only the article name differs; the type keeps its own name in messages."
  :type '(repeat (cons string string)))

(defcustom cpp-devdocs-data-dir nil
  "Directory with the downloaded DevDocs data, or nil to keep `devdocs-data-dir'.
`cpp-devdocs-setup' copies it into `devdocs-data-dir'."
  :type '(choice (const :tag "Use the devdocs default" nil) directory))

(defvar cpp-devdocs--documented-cache nil
  "Cons of the DevDocs data directory and a hash table of documented type names.")

(defun cpp-devdocs--documented-table ()
  "Return a table of the type names the local C++ DevDocs index documents.
Only names of the form `std::NAME' count, since the lookup builds article
names that way."
  (require 'devdocs)
  (let ((dir (or (bound-and-true-p devdocs-data-dir) "")))
    (unless (and cpp-devdocs--documented-cache
                 (equal (car cpp-devdocs--documented-cache) dir))
      (let ((table (make-hash-table :test 'equal))
            (doc (devdocs--doc-metadata "cpp")))
        (when doc
          (dolist (entry (append (devdocs--index doc 'entries) nil))
            (let ((name (alist-get 'name entry)))
              (when (string-match "\\`std::\\([[:alnum:]_]+\\)\\'" name)
                (puthash (match-string 1 name) t table)))))
        (setq cpp-devdocs--documented-cache (cons dir table))))
    (cdr cpp-devdocs--documented-cache)))

(defun cpp-devdocs--documented-p (name)
  "Return non-nil when the local C++ index has an article for `std::NAME'."
  (let ((table (cpp-devdocs--documented-table))
        (alias (cdr (assoc name cpp-devdocs-aliases))))
    (or (gethash name table)
        (and alias (gethash alias table) t))))

(defun cpp-devdocs--hover (position)
  "Return clangd's hover text at POSITION, or nil."
  (save-excursion
    (goto-char position)
    (let* ((answer (ignore-errors
                     (lsp-request "textDocument/hover"
                                  (lsp--text-document-position-params))))
           (contents (and answer (gethash "contents" answer))))
      (cond ((hash-table-p contents) (gethash "value" contents))
            ((stringp contents) contents)))))

(defun cpp-devdocs--container-from-hover (hover)
  "Find the documented container clangd's HOVER text names, or nil."
  (when hover
    (let (candidates)
      ;; The owner of a method is stronger evidence than any type nested in
      ;; its parameters.  A field's Type line gives its actual declared type.
      ;; A template argument list is optional: clangd writes
      ;; "// In string" and "Type: `std::mutex`" for non-template types.
      ;; The instance-method pattern keeps the "<" so that a hover header
      ;; such as "instance-method `find`" is never read as a container.
      (dolist (regexp '("// In \\(?:std::\\)?\\([[:alnum:]_]+\\)"
                        "Type: `\\(?:std::\\)?\\([[:alnum:]_]+\\)"
                        "instance-method `\\(?:std::\\)?\\([[:alnum:]_]+\\)<"
                        "\\(?:class\\|struct\\) `\\(?:std::\\)?\\([[:alnum:]_]+\\)"))
        (when (and (null candidates) (string-match regexp hover))
          (let ((name (match-string 1 hover)))
            (when (cpp-devdocs--documented-p name)
              (push name candidates)))))
      (car candidates))))

(defun cpp-devdocs--member-at-point ()
  "Return (METHOD METHOD-POS RECEIVER-POS) for a member expression at point.
METHOD and METHOD-POS are nil for a bare dot such as `lifo.', where only the
receiver is known."
  (save-excursion
    (let ((origin (point))
          method method-pos receiver-pos)
      ;; Prefer a method under the cursor to an enclosing call.
      (when-let* ((bounds (bounds-of-thing-at-point 'symbol)))
        (setq method (buffer-substring-no-properties (car bounds) (cdr bounds))
              method-pos (car bounds)))
      (when method-pos
        (goto-char method-pos)
        (skip-chars-backward " \t")
        (unless (memq (char-before) '(?. ?>))
          (setq method nil method-pos nil)))
      ;; Within arguments, inspect the innermost enclosing call.
      (unless method-pos
        (when-let* ((open (nth 1 (syntax-ppss origin)))
                    (_ (eq (char-after open) ?\()))
          (goto-char open)
          (backward-char)
          (when-let* ((bounds (bounds-of-thing-at-point 'symbol)))
            (setq method (buffer-substring-no-properties (car bounds) (cdr bounds))
                  method-pos (car bounds)))))
      (when method-pos
        (goto-char method-pos)
        (skip-chars-backward " \t")
        (unless (or (eq (char-before) ?.)
                    (and (eq (char-before) ?>)
                         (eq (char-before (1- (point))) ?-)))
          (setq method nil method-pos nil)))
      (when method-pos
        (backward-char (if (eq (char-before) ?>) 2 1))
        (skip-chars-backward " \t")
        (when-let* ((bounds (bounds-of-thing-at-point 'symbol)))
          (setq receiver-pos (car bounds))))
      ;; A bare dot/arrow has no selected method yet: inspect its receiver.
      (unless receiver-pos
        (goto-char origin)
        (skip-chars-backward " \t")
        (when (or (eq (char-before) ?.)
                  (and (eq (char-before) ?>)
                       (eq (char-before (1- (point))) ?-)))
          (backward-char (if (eq (char-before) ?>) 2 1))
          (skip-chars-backward " \t")
          (when-let* ((bounds (bounds-of-thing-at-point 'symbol)))
            (setq receiver-pos (car bounds)))))
      (list method method-pos receiver-pos))))

(defun cpp-devdocs--entry (name)
  "Return the installed C++ DevDocs entry named NAME.
Type aliases such as `std::string' resolve to their canonical article."
  (require 'devdocs)
  (let ((doc (devdocs--doc-metadata "cpp")))
    (or (seq-find (lambda (entry) (equal (alist-get 'name entry) name))
                  (devdocs--index doc 'entries))
        (when (string-match "\\`std::\\([[:alnum:]_]+\\)\\(::\\(.+\\)\\)?\\'" name)
          (let ((alias (cdr (assoc (match-string 1 name) cpp-devdocs-aliases)))
                (suffix (match-string 3 name)))
            (and alias
                 (cpp-devdocs--entry
                  (concat "std::" alias
                          (if suffix (concat "::" suffix) "")))))))))

(defun cpp-devdocs--receiver-name (position)
  "Return the plain identifier at POSITION, or nil for a compound expression."
  (when position
    (save-excursion
      (goto-char position)
      (when-let* ((bounds (bounds-of-thing-at-point 'symbol)))
        (buffer-substring-no-properties (car bounds) (cdr bounds))))))

(defun cpp-devdocs--container-from-declaration (name position)
  "Return the documented type declared for NAME before POSITION.
clangd answers no hover inside an unfinished expression such as `que.', but
it does answer at the declaration, where the canonical type is spelled out
\(`auto' and typedefs included).  Each candidate is confirmed by hovering it,
so a wrong guess falls through to the next earlier occurrence."
  (when (and name position)
    (save-excursion
      (goto-char position)
      (let ((case-fold-search nil)
            found)
        (while (and (not found)
                    (re-search-backward
                     (concat "\\_<" (regexp-quote name) "\\_>") nil t))
          (let ((candidate (match-beginning 0)))
            (unless (or (memq (char-before candidate) '(?. ?> ?:))
                        (eq (char-after (match-end 0)) ?\())
              (let ((hover (cpp-devdocs--hover candidate)))
                (when (and hover
                           (string-match-p "### \\(?:variable\\|field\\|parameter\\)"
                                           hover))
                  (setq found (cpp-devdocs--container-from-hover hover)))))))
        found))))

(defun cpp-devdocs--container-from-completion ()
  "Infer a container after a bare dot from clangd's member completions.
Ask when the available members match several installed container articles
equally well, and give up when none of them is close enough."
  (require 'devdocs)
  (let* ((response (ignore-errors
                     (lsp-request "textDocument/completion"
                                  (lsp--text-document-position-params))))
         (items (if (and response (lsp-completion-list? response))
                    (lsp:completion-list-items response) response))
         (labels (delete-dups
                  (mapcar #'lsp:completion-item-label (append items nil))))
         (doc (devdocs--doc-metadata "cpp"))
         (entries (append (devdocs--index doc 'entries) nil))
         scores)
    (dolist (container cpp-devdocs-containers)
      (let* ((prefix (concat "std::" container "::"))
             (methods (mapcar (lambda (entry)
                                (substring (alist-get 'name entry) (length prefix)))
                              (seq-filter
                               (lambda (entry)
                                 (string-prefix-p prefix (alist-get 'name entry)))
                               entries)))
             (common (cl-count-if (lambda (label) (member label methods)) labels))
             (score (if (or (null labels) (null methods)) 0.0
                      (/ (float common)
                         (+ (length labels) (length methods) (- common))))))
        (push (cons container score) scores)))
    (setq scores (sort scores (lambda (a b) (> (cdr a) (cdr b)))))
    (when (and scores (> (cdar scores) 0.45))
      (if (and (cadr scores) (< (- (cdar scores) (cdadr scores)) 0.05))
          (completing-read "Container (clangd members are ambiguous): "
                           (mapcar #'car (cl-remove-if
                                          (lambda (item) (< (cdr item) (- (cdar scores) 0.05)))
                                          scores)) nil t)
        (caar scores)))))

;;;###autoload
(defun cpp-devdocs-at-point ()
  "Open the local C++ reference article for the container or member at point.
The type comes from clangd, so this only works in a C++ buffer whose LSP
workspace is running."
  (interactive)
  (unless (and (derived-mode-p 'c++-mode 'c++-ts-mode)
               (bound-and-true-p lsp-mode)
               (fboundp 'lsp-request))
    (user-error "Open this command in a C++ buffer with clangd running"))
  (unless (require 'devdocs nil t)
    (user-error "The `devdocs' package is not installed"))
  (pcase-let* ((`(,method ,method-pos ,receiver-pos)
                (cpp-devdocs--member-at-point))
               (receiver-name (cpp-devdocs--receiver-name receiver-pos))
               (hover-pos (or method-pos receiver-pos (point)))
               (hover (cpp-devdocs--hover hover-pos))
               (container (or (cpp-devdocs--container-from-hover hover)
                              (and receiver-pos
                                   (cpp-devdocs--container-from-hover
                                    (cpp-devdocs--hover receiver-pos)))
                              (cpp-devdocs--container-from-declaration
                               receiver-name receiver-pos)
                              (and receiver-pos (null method)
                                   (cpp-devdocs--container-from-completion))))
               (name (and container
                          (concat "std::" container
                                  (if method (concat "::" method) ""))))
               (entry (and name (cpp-devdocs--entry name))))
    (unless container
      (user-error "clangd found no documented standard type here; use M-x devdocs-lookup for a manual search"))
    (unless entry
      (setq entry (cpp-devdocs--entry (concat "std::" container)))
      (unless entry
        (user-error "No local DevDocs article for std::%s" container))
      (message "No method article for %s; opening std::%s" name container))
    (let* ((buffer (devdocs--render entry))
           (window (display-buffer
                    buffer '((display-buffer-in-side-window)
                             (side . right) (slot . 0) (window-width . 0.45)))))
      (when window
        (with-selected-window window
          (devdocs-goto-target)
          (recenter 0)))
      entry)))

(defvar cpp-devdocs-mode-map
  (let ((map (make-sparse-keymap)))
    (dolist (key '("C-/" "C-_" "C-?"))
      (define-key map (kbd key) #'cpp-devdocs-at-point))
    map)
  "Keymap for `cpp-devdocs-mode'.
macOS reports the slash chord as `C-/', `C-_' or `C-?', so all three are bound.")

;;;###autoload
(define-minor-mode cpp-devdocs-mode
  "Look the C++ reference up in DevDocs for the member at point.
The command `cpp-devdocs-at-point' is bound to `C-/', `C-_' and `C-?' in
`cpp-devdocs-mode-map', which also works in Evil's normal and insert states."
  :lighter " CppDocs"
  :keymap cpp-devdocs-mode-map)

;; Evil puts its state maps ahead of local maps, so the minor mode keys have
;; to be registered with Evil as well.
(with-eval-after-load 'evil
  (when (fboundp 'evil-define-minor-mode-key)
    (dolist (key '("C-/" "C-_" "C-?"))
      (evil-define-minor-mode-key '(normal insert) 'cpp-devdocs-mode
        (kbd key) #'cpp-devdocs-at-point))))

(defun cpp-devdocs--setup-buffer ()
  "Point DevDocs at the C++ dataset and enable `cpp-devdocs-mode'."
  (setq-local devdocs-current-docs '("cpp"))
  (cpp-devdocs-mode 1))

(defun cpp-devdocs--check-environment ()
  "Warn about missing pieces instead of failing on the first lookup."
  (if (not (require 'devdocs nil t))
      (display-warning 'cpp-devdocs
                       "The `devdocs' package is missing: M-x package-install RET devdocs"
                       :error)
    (when cpp-devdocs-data-dir
      (setq devdocs-data-dir (expand-file-name cpp-devdocs-data-dir)))
    (unless (require 'lsp-mode nil t)
      (display-warning 'cpp-devdocs
                       "`lsp-mode' is missing; clangd is reached through LSP"
                       :error))
    (unless (executable-find "clangd")
      (display-warning 'cpp-devdocs "clangd was not found in `exec-path'" :error))
    (unless (cpp-devdocs--documented-p "vector")
      (display-warning 'cpp-devdocs
                       (format "No C++ DevDocs dataset in %s; download it with M-x devdocs-install or set `cpp-devdocs-data-dir'"
                               (or (bound-and-true-p devdocs-data-dir) "the DevDocs data directory"))
                       :error))))

;;;###autoload
(defun cpp-devdocs-setup ()
  "Check the environment and enable `cpp-devdocs-mode' in C++ buffers.
Call this once from your init file, after setting `cpp-devdocs-data-dir'
when your DevDocs data lives somewhere else than `devdocs-data-dir'."
  (interactive)
  (cpp-devdocs--check-environment)
  (dolist (hook '(c++-mode-hook c++-ts-mode-hook))
    (add-hook hook #'cpp-devdocs--setup-buffer)))

(provide 'cpp-devdocs)

;;; cpp-devdocs.el ends here
