;;; cpp-devdocs.el --- clangd-aware C++ DevDocs lookup -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Alex Antonov
;; Version: 0.2.0
;; Package-Requires: ((emacs "29.1") (devdocs "0.1") (lsp-mode "8.0"))
;; Keywords: c, languages, tools
;; License: GPL-3.0-or-later

;;; Commentary:

;; Open the installed C++ DevDocs article for the standard container or
;; member at point.  The type of the expression is asked from clangd rather
;; than guessed from the identifier, and an answer that is known but has no
;; article is reported instead of being replaced by another type.
;;
;; The lookup runs a chain of increasingly weaker sources:
;;
;;   1. `textDocument/hover' on the member: its `// In X<...>' line names the
;;      owning class, and `provided by <header>' marks a standard library type;
;;   2. `textDocument/hover' on the receiver, once the member access is
;;      syntactically complete (e.g. `que.pu');
;;   3. `textDocument/hover' at the receiver's declaration — clangd spells out
;;      the canonical type there (`auto', typedefs and `aka' hints included),
;;      which is what makes a bare dot such as `que.' work, because hover in
;;      an unfinished member access returns nothing at all;
;;   4. member completion matching, only when no declaration is reachable.
;;      It compares clangd's member labels with the member lists of the
;;      installed container articles and asks the user when two candidates
;;      are equally close.
;;
;; See `cpp-devdocs-setup' for the entry point and README.md for the
;; prerequisites (clangd, lsp-mode, the devdocs package and its C++ dataset).

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(defvar devdocs-data-dir)

(declare-function devdocs--doc-metadata "devdocs" (slug))
(declare-function devdocs--index "devdocs" (doc kind))
(declare-function devdocs--render "devdocs" (entry))
(declare-function devdocs-goto-target "devdocs" ())
(declare-function lsp-get "lsp-protocol" (from key))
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

;;;; The DevDocs index

(defvar cpp-devdocs--documented-cache nil
  "Cons of the DevDocs data directory and a hash table of documented type names.
A failed read of the index is never cached.")

(defvar cpp-devdocs--index-error nil
  "Reason the C++ DevDocs index could not be read, or nil.")

(defun cpp-devdocs--index-entries ()
  "Return the entries of the local C++ DevDocs index, or nil.
On failure `cpp-devdocs--index-error' holds the reason."
  (setq cpp-devdocs--index-error nil)
  (if (not (require 'devdocs nil t))
      (setq cpp-devdocs--index-error "the `devdocs' package is not installed")
    (condition-case err
        (let ((doc (devdocs--doc-metadata "cpp")))
          (when doc (append (devdocs--index doc 'entries) nil)))
      (error
       (setq cpp-devdocs--index-error (error-message-string err))
       nil))))

(defun cpp-devdocs--documented-table ()
  "Return a table of the type names the local C++ DevDocs index documents."
  (let ((dir (or cpp-devdocs-data-dir
                 (and (boundp 'devdocs-data-dir) devdocs-data-dir)
                 "")))
    (if (and cpp-devdocs--documented-cache
             (equal (car cpp-devdocs--documented-cache) dir))
        (cdr cpp-devdocs--documented-cache)
      (let ((entries (cpp-devdocs--index-entries))
            (table (make-hash-table :test 'equal)))
        (dolist (entry entries)
          (let ((name (alist-get 'name entry)))
            (when (string-match "\\`std::\\([[:alnum:]_]+\\)\\'" name)
              (puthash (match-string 1 name) t table))))
        (when entries
          (setq cpp-devdocs--documented-cache (cons dir table)))
        table))))

(defun cpp-devdocs--documented-p (name)
  "Return non-nil when the local C++ index has an article for `std::NAME'."
  (let ((table (cpp-devdocs--documented-table))
        (alias (cdr (assoc name cpp-devdocs-aliases))))
    (or (gethash name table)
        (and alias (gethash alias table) t))))

(defun cpp-devdocs--entry (name &optional seen)
  "Return the installed C++ DevDocs entry named NAME.
Type aliases such as `std::string' resolve to their canonical article;
SEEN guards against alias cycles in a user's configuration."
  (let ((entries (cpp-devdocs--index-entries)))
    (or (seq-find (lambda (entry) (equal (alist-get 'name entry) name)) entries)
        (when (and (string-match "\\`std::\\([[:alnum:]_]+\\)\\(::\\(.+\\)\\)?\\'" name)
                   (not (member name seen)))
          (let ((alias (cdr (assoc (match-string 1 name) cpp-devdocs-aliases)))
                (suffix (match-string 3 name)))
            (and alias
                 (cpp-devdocs--entry
                  (concat "std::" alias (if suffix (concat "::" suffix) ""))
                  (cons name seen))))))))

;;;; Talking to clangd

(defvar cpp-devdocs--lsp-error nil
  "Message of the LSP request that failed during the current command.
While it is set no further request is sent: a dead or slow server would only
repeat the same failure.  It is let-bound by `cpp-devdocs-at-point'.")

(defun cpp-devdocs--request (method params)
  "Send an LSP request METHOD with PARAMS.
Return the result, or nil when the request failed; the message is kept in
`cpp-devdocs--lsp-error' so a failure is not mistaken for an empty answer.
`C-g' still quits."
  (unless cpp-devdocs--lsp-error
    (condition-case err
        (lsp-request method params)
      (error
       (setq cpp-devdocs--lsp-error (error-message-string err))
       nil))))

(defun cpp-devdocs--hover (position)
  "Return clangd's hover text at POSITION, or nil when there is none.
Both lsp-mode payload representations are handled: a plain string, and a
`MarkupContent' object whose `value' holds the text."
  (save-excursion
    (goto-char position)
    (when-let* ((answer (cpp-devdocs--request "textDocument/hover"
                                              (lsp--text-document-position-params)))
                (contents (lsp-get answer :contents)))
      (cond ((stringp contents) contents)
            (contents (lsp-get contents :value))))))

;;;; Reading hover text

(defconst cpp-devdocs--variable-kinds
  '(variable field param parameter)
  "Hover kinds whose `Type:' line gives the type of the hovered thing.
clangd writes `param' for a function parameter; older servers wrote
`parameter'.")

(defconst cpp-devdocs--type-prefixes
  '("const" "volatile" "mutable" "struct" "class" "enum" "typename" "union")
  "Words in front of a type that say nothing about the type itself.")

(defun cpp-devdocs--hover-header (hover)
  "Return (KIND . NAME) from the first line of HOVER, or nil."
  (when (and hover
             (string-match "\\`### \\([a-z-]+\\) `\\([^`]+\\)`" hover))
    (cons (intern (match-string 1 hover)) (match-string 2 hover))))

(defun cpp-devdocs--hover-type-line (hover)
  "Return the text of HOVER's `Type:' line, or nil."
  (when (and hover
             (string-match "^Type: `\\([^`]+\\)`" hover))
    (match-string 1 hover)))

(defun cpp-devdocs--trim-type (text)
  "Strip qualifiers and references from TEXT, returning the core type."
  (let ((s (string-trim text)))
    (while (string-match
            (concat "\\`\\(?:" (regexp-opt cpp-devdocs--type-prefixes)
                    "\\)[ \t]+\\(.+\\)\\'")
            s)
      (setq s (string-trim (match-string 1 s))))
    (while (string-match "\\(?:[ \t]*\\(?:const\\|volatile\\)\\|[ \t]*&&?\\)\\'" s)
      (setq s (string-trim (substring s 0 (match-beginning 0)))))
    s))

(defun cpp-devdocs--type-aka (text)
  "Split TEXT into (RAW . CANONICAL) at a top-level `(aka ...)' suffix.
clangd writes `Q (aka stack<int>)' for a type spelled through an alias; the
canonical half is what the article names.  TEXT without such a suffix is
returned as (TEXT . TEXT)."
  (let ((depth 0)
        (i 0)
        (pos nil)
        (len (length text)))
    (while (and (< i len) (null pos))
      (let ((c (aref text i)))
        (cond
         ((eq c ?<) (setq depth (1+ depth)))
         ((eq c ?>) (setq depth (max 0 (1- depth))))
         ((and (eq c ?\() (zerop depth)
               (string-prefix-p "(aka " (substring text i (min len (+ i 5)))))
          (setq pos i))
         ((eq c ?\() (setq depth (1+ depth)))
         ((eq c ?\)) (setq depth (max 0 (1- depth))))))
      (setq i (1+ i)))
    (if (null pos)
        (cons text text)
      (let* ((raw (string-trim (substring text 0 pos)))
             (inside (string-trim (substring text (+ pos 5))))
             (canonical (if (string-suffix-p ")" inside)
                            (substring inside 0 -1)
                          inside)))
        (cons raw (string-trim canonical))))))

(defun cpp-devdocs--balanced-tail-p (tail)
  "Return non-nil when TAIL is empty or a single balanced `<...>' group."
  (or (string-empty-p tail)
      (and (eq (aref tail 0) ?<)
           (let ((depth 0)
                 (i 0)
                 (ok t))
             (while (and ok (< i (length tail)))
               (pcase (aref tail i)
                 (?< (setq depth (1+ depth)))
                 (?> (setq depth (1- depth))
                     ;; Anything after the closing ">" means `X<...>::member'.
                     (when (and (zerop depth) (< (1+ i) (length tail)))
                       (setq ok nil))))
               (setq i (1+ i)))
             (and ok (zerop depth))))))

(defun cpp-devdocs--type-token (text operator)
  "Return (NAME . QUALIFIED) for the core type TEXT, or nil.
OPERATOR is the access operator in use (`.' or `->'), which decides whether a
pointer is expected.  Class members, arrays and unnamed types are rejected
rather than mistaken for the outer type.  A `*' inside template arguments
\(`priority_queue<Node *>') is not a pointer to the container."
  (let ((s (string-trim (or text ""))))
    (when (equal operator "->")
      (while (string-match "[ \t]*\\*[ \t]*\\'" s)
        (setq s (string-trim (substring s 0 (match-beginning 0))))))
    (let* ((split (string-match "[<(\\[]" s))
           (head (string-trim (if split (substring s 0 split) s)))
           (tail (if split (substring s split) "")))
      (when (and (> (length s) 0)
                 (not (string-match-p "\\*" head))
                 (cpp-devdocs--balanced-tail-p tail)
                 (string-match
                  (concat "\\`\\(?:\\([A-Za-z_][A-Za-z0-9_]*\\)::\\)?"
                          "\\([A-Za-z_][A-Za-z0-9_]*\\)\\'")
                  head))
        (cons (match-string 2 head) (and (match-string 1 head) t))))))

(defun cpp-devdocs--parse-type (text operator)
  "Parse clangd type TEXT into a description, or nil.
The result is a plist: `:name' is the type name, `:qualified' says the name
was written `std::X', `:raw-head' is the name as written before any `(aka …)'
and `:aka' says an alias was expanded.  OPERATOR is passed to
`cpp-devdocs--type-token'."
  (let* ((parts (cpp-devdocs--type-aka text))
         (raw (cpp-devdocs--trim-type (car parts)))
         (canonical (cpp-devdocs--trim-type (cdr parts)))
         (canonical-token (cpp-devdocs--type-token canonical operator))
         (raw-token (cpp-devdocs--type-token raw operator)))
    (when canonical-token
      (list :name (car canonical-token)
            :qualified (and (cdr canonical-token) t)
            :raw-head (or (and raw-token (car raw-token)) (car canonical-token))
            :aka (not (equal raw canonical))))))

(defun cpp-devdocs--hover-type (hover operator)
  "Return the type described by a variable, field or parameter HOVER.
Such a hover carries the declared type on its `Type:' line; its `// In …'
line names the enclosing function, so it is never used as a type."
  (when hover
    (let ((header (cpp-devdocs--hover-header hover)))
      (when (and header (memq (car header) cpp-devdocs--variable-kinds))
        (when-let* ((line (cpp-devdocs--hover-type-line hover)))
          (cpp-devdocs--parse-type line operator))))))

(defun cpp-devdocs--hover-owner (hover)
  "Return the class a method or type HOVER belongs to, or nil.
A class hover names the class in its header, a method hover in its `// In …'
line, and a type alias in its `Type:' line.  clangd marks standard library
types with `provided by <header>'; that mark, or an explicit `std::', is what
separates them from a user type that shares a standard name."
  (when hover
    (let ((header (cpp-devdocs--hover-header hover))
          (std (string-match-p "provided by `<" hover)))
      (when header
        (pcase (car header)
          ('instance-method
           (when (string-match "^// In \\(.+\\)$" hover)
             (when-let* ((token (cpp-devdocs--type-token (match-string 1 hover) nil)))
               (list :name (car token)
                     :qualified (and (or std (cdr token)) t)))))
          ((or 'class 'struct)
           (when-let* ((token (cpp-devdocs--type-token (cdr header) nil)))
             (list :name (car token)
                   :qualified (and (or std (cdr token)) t))))
          ('type-alias
           (when-let* ((line (cpp-devdocs--hover-type-line hover))
                       (type (cpp-devdocs--parse-type line nil)))
             (list :name (plist-get type :name)
                   :qualified (plist-get type :qualified)))))))))

;;;; Position analysis

(defun cpp-devdocs--access-operator-before (position)
  "Return the access operator that ends right before POSITION, or nil."
  (save-excursion
    (goto-char position)
    (skip-chars-backward " \t")
    (cond ((and (eq (char-before) ?>) (eq (char-before (1- (point))) ?-)) "->")
          ((eq (char-before) ?.) ".")
          (t nil))))

(defun cpp-devdocs--receiver-before (position operator)
  "Return the start of the receiver identifier before the OPERATOR at POSITION."
  (when operator
    (save-excursion
      (goto-char position)
      (skip-chars-backward " \t")
      (backward-char (if (equal operator "->") 2 1))
      (skip-chars-backward " \t")
      (when-let* ((bounds (bounds-of-thing-at-point 'symbol)))
        (car bounds)))))

(defun cpp-devdocs--operator-after (position)
  "Return the access operator following the identifier at POSITION, or nil."
  (when position
    (save-excursion
      (goto-char position)
      (when-let* ((bounds (bounds-of-thing-at-point 'symbol)))
        (goto-char (cdr bounds))
        (skip-chars-forward " \t")
        (cond ((looking-at "->") "->")
              ((eq (char-after) ?.) ".")
              (t nil))))))

(defun cpp-devdocs--receiver-name (position)
  "Return the plain identifier at POSITION, or nil for a compound expression."
  (when position
    (save-excursion
      (goto-char position)
      (when-let* ((bounds (bounds-of-thing-at-point 'symbol)))
        (buffer-substring-no-properties (car bounds) (cdr bounds))))))

(defun cpp-devdocs--member-at-point ()
  "Return (METHOD METHOD-POS RECEIVER-POS) for the member expression at point.
METHOD and METHOD-POS are nil for an unfinished access such as `lifo.'."
  (save-excursion
    (let ((origin (point))
          method method-pos receiver-pos)
      (let ((operator (cpp-devdocs--access-operator-before origin))
            (symbol-next (memq (char-syntax (or (char-after origin) ?\s)) '(?w ?_))))
        (if (and operator (not symbol-next))
            ;; An unfinished access at point wins over any enclosing call: in
            ;; `v.push_back(x.│)' the receiver is `x', not `push_back'.  A
            ;; symbol right after the operator is a member name instead.
            (setq receiver-pos (cpp-devdocs--receiver-before origin operator))
          ;; A member name under the cursor.
          (when-let* ((bounds (bounds-of-thing-at-point 'symbol)))
            (let ((op (cpp-devdocs--access-operator-before (car bounds))))
              (when op
                (setq method (buffer-substring-no-properties (car bounds) (cdr bounds))
                      method-pos (car bounds)))))
          ;; Inside the arguments of a call: inspect the innermost call.
          (unless method-pos
            (when-let* ((open (nth 1 (syntax-ppss origin)))
                        (_ (eq (char-after open) ?\()))
              (goto-char open)
              (backward-char)
              (when-let* ((bounds (bounds-of-thing-at-point 'symbol))
                          (start (car bounds)))
                (when (cpp-devdocs--access-operator-before start)
                  (setq method (buffer-substring-no-properties start (cdr bounds))
                        method-pos start)))))
          (when method-pos
            (setq receiver-pos
                  (cpp-devdocs--receiver-before
                   method-pos (cpp-devdocs--access-operator-before method-pos))))))
      (list method method-pos receiver-pos))))

(defun cpp-devdocs--block-chain (position)
  "Return the enclosing open-paren positions at POSITION, outermost first.
`save-excursion' matters: `syntax-ppss' moves point to the paren it reports,
and callers keep searching from where they were."
  (save-excursion
    (let ((chain nil)
          (pos position))
      (while (setq pos (nth 1 (syntax-ppss pos)))
        (push pos chain))
      chain)))

(defun cpp-devdocs--visible-p (chain position-chain)
  "Return non-nil when a position inside CHAIN is visible from POSITION-CHAIN."
  (and (<= (length chain) (length position-chain))
       (equal chain (seq-take position-chain (length chain)))))

(defun cpp-devdocs--parameter-visible-p (position-chain chain)
  "Return non-nil when CHAIN sits in the parameter list of POSITION-CHAIN's body."
  (let ((open (car (last chain))))
    (when (and open (eq (char-after open) ?\())
      (save-excursion
        (goto-char open)
        (let ((close (ignore-errors (scan-sexps open 1))))
          (when close
            (goto-char close)
            ;; Skip qualifiers such as `const' or `noexcept' before the body.
            (skip-chars-forward " \t\nA-Za-z0-9_")
            (and (eq (char-after) ?\{)
                 (memq (point) position-chain))))))))

(defun cpp-devdocs--member-access-before-p (position)
  "Return non-nil when POSITION directly follows `.`, `->` or `::'.
A `>' that closes a template argument list (`std::vector<int> x') is not an
arrow, so the two characters are checked together."
  (save-excursion
    (goto-char position)
    (skip-chars-backward " \t")
    (cond ((eq (char-before) ?.) t)
          ((and (eq (char-before) ?>) (eq (char-before (1- (point))) ?-)) t)
          ((and (eq (char-before) ?:) (eq (char-before (1- (point))) ?:)) t)
          (t nil))))

(defun cpp-devdocs--declaration-position (name position)
  "Return the position of the nearest visible occurrence of NAME before POSITION.
Occurrences in comments, strings, closed sibling blocks and after
`.', `->' or `::' are skipped, and a parameter of the enclosing function
counts as visible.  The returned occurrence is the one C++ name lookup would
pick, whether or not this package has an article for its type."
  (when (and name position)
    (save-excursion
      (goto-char position)
      (let ((case-fold-search nil)
            (position-chain (cpp-devdocs--block-chain position))
            found)
        (while (and (not found)
                    (re-search-backward
                     (concat "\\_<" (regexp-quote name) "\\_>") nil t))
          (let* ((start (match-beginning 0))
                 (next-char (char-after (match-end 0)))
                 (state (syntax-ppss start))
                 (chain (cpp-devdocs--block-chain start)))
            ;; `syntax-ppss' moved point; keep searching from the candidate.
            (goto-char start)
            (when (and (not (nth 3 state))
                       (not (nth 4 state))
                       (not (cpp-devdocs--member-access-before-p start))
                       (not (eq next-char ?\())
                       (or (cpp-devdocs--visible-p chain position-chain)
                           (cpp-devdocs--parameter-visible-p position-chain chain)))
              (let ((header (cpp-devdocs--hover-header (cpp-devdocs--hover start))))
                (when (and header
                           (memq (car header) cpp-devdocs--variable-kinds)
                           (equal (cdr header) name))
                  (setq found start))))))
        found))))

(defun cpp-devdocs--type-token-position (token position)
  "Return the position of TOKEN before POSITION, or nil.
Used to ask clangd about the type a declaration was written with."
  (when (and token position)
    (save-excursion
      (goto-char position)
      (when (re-search-backward (concat "\\_<" (regexp-quote token) "\\_>")
                                (max (point-min) (- position 200)) t)
        (match-beginning 0)))))

(defun cpp-devdocs--std-type-p (info position)
  "Return non-nil when the type in INFO is known to be a standard library one.
An unqualified name (\(clangd omits `std::' under a using-directive) is
confirmed by hovering the declaration token, where clangd either writes
`provided by <header>' or spells the alias target with its namespace."
  (or (plist-get info :qualified)
      (if cpp-devdocs--lsp-error
          (user-error "clangd request failed: %s" cpp-devdocs--lsp-error)
        (let* ((token (or (plist-get info :raw-head) (plist-get info :name)))
               (token-pos (cpp-devdocs--type-token-position token position)))
          (and token-pos
               (let ((owner (cpp-devdocs--hover-owner (cpp-devdocs--hover token-pos))))
                 (and owner (plist-get owner :qualified))))))))

(defun cpp-devdocs--type-container (info position)
  "Return the container name documented for type INFO, or nil.
POSITION is where the type is used, for `cpp-devdocs--std-type-p'.  A known
type without an article signals `user-error' instead of trying another name."
  (when (and info (plist-get info :name))
    (let ((name (plist-get info :name)))
      (cond
       ((not (cpp-devdocs--documented-p name))
        (user-error "clangd reports type `%s' here; no local DevDocs article for it"
                    name))
       ((not (cpp-devdocs--std-type-p info position))
        (user-error "clangd reports type `%s' here, which is not a standard library type"
                    name))
       (t name)))))

;;;; Consulting the whole chain

(defun cpp-devdocs--container-at-point (method method-pos receiver-pos receiver-name operator)
  "Return the documented container name for the member expression at point.
Sources are tried in order: the member hover's owner, the receiver hover's
type, the type at the receiver's declaration, and member completions."
  (let* ((hover-pos (or method-pos receiver-pos (point)))
         (hover (cpp-devdocs--hover hover-pos))
         (receiver-hover (cond ((null receiver-pos) nil)
                               ((eql receiver-pos hover-pos) hover)
                               (t (cpp-devdocs--hover receiver-pos)))))
    (or
     (and method (cpp-devdocs--type-container (cpp-devdocs--hover-owner hover) nil))
     (and receiver-pos
          (cpp-devdocs--type-container
           (cpp-devdocs--hover-type receiver-hover operator) receiver-pos))
     (let ((decl-pos (and receiver-pos
                          (cpp-devdocs--declaration-position receiver-name receiver-pos))))
       (and decl-pos
            (cpp-devdocs--type-container
             (cpp-devdocs--hover-type (cpp-devdocs--hover decl-pos) operator)
             decl-pos)))
     (and receiver-pos (null method)
          (cpp-devdocs--container-from-completion)))))

(defun cpp-devdocs--container-from-completion ()
  "Infer a container after a bare dot from clangd's member completions.
Ask when the available members match several installed container articles
equally well, and give up when none of them is close enough."
  (let* ((response (cpp-devdocs--request "textDocument/completion"
                                         (lsp--text-document-position-params)))
         (items (if (and response (lsp-completion-list? response))
                    (lsp:completion-list-items response) response))
         (labels (delete-dups
                  (mapcar #'lsp:completion-item-label (append items nil)))))
    (when labels
      (let ((members (make-hash-table :test 'equal))
            (seen (make-hash-table :test 'equal))
            scores)
        (dolist (entry (cpp-devdocs--index-entries))
          (let ((name (alist-get 'name entry)))
            (when (string-match "\\`std::\\([[:alnum:]_]+\\)::\\(.+\\)\\'" name)
              (let ((container (match-string 1 name))
                    (member (match-string 2 name)))
                (unless (gethash name seen)
                  (puthash name t seen)
                  (puthash container (cons member (gethash container members)) members))))))
        (dolist (container cpp-devdocs-containers)
          (let* ((methods (delete-dups (gethash container members)))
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
            (caar scores)))))))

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
  (unless (cpp-devdocs--documented-p "vector")
    (user-error "No C++ DevDocs dataset in %s; run M-x devdocs-install RET cpp or set `cpp-devdocs-data-dir'"
                (or (and (bound-and-true-p devdocs-data-dir)
                         (expand-file-name devdocs-data-dir))
                    "the DevDocs data directory")))
  (let ((cpp-devdocs--lsp-error nil))
    (pcase-let* ((`(,method ,method-pos ,receiver-pos)
                  (cpp-devdocs--member-at-point))
                 (receiver-name (cpp-devdocs--receiver-name receiver-pos))
                 (operator (cpp-devdocs--operator-after receiver-pos))
                 (container (cpp-devdocs--container-at-point
                             method method-pos receiver-pos receiver-name operator))
                 (name (and container
                            (concat "std::" container
                                    (if method (concat "::" method) ""))))
                 (entry (and name (cpp-devdocs--entry name))))
      (unless container
        (if cpp-devdocs--lsp-error
            (user-error "clangd request failed: %s" cpp-devdocs--lsp-error)
          (user-error "clangd found no documented standard type here; use M-x devdocs-lookup for a manual search")))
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
        entry))))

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
  "Warn about missing pieces instead of failing on the first lookup.
Every check is independent: a problem with the dataset does not hide a
missing clangd or lsp-mode, and none of them prevents the hooks from being
installed."
  (when cpp-devdocs-data-dir
    (setq devdocs-data-dir (expand-file-name cpp-devdocs-data-dir)))
  (unless (require 'devdocs nil t)
    (display-warning 'cpp-devdocs
                     "The `devdocs' package is missing: M-x package-install RET devdocs"
                     :error))
  (unless (require 'lsp-mode nil t)
    (display-warning 'cpp-devdocs
                     "`lsp-mode' is missing; clangd is reached through LSP"
                     :error))
  (unless (executable-find "clangd")
    (display-warning 'cpp-devdocs "clangd was not found in `exec-path'" :error))
  (when (require 'devdocs nil t)
    (unless (cpp-devdocs--documented-p "vector")
      (display-warning
       'cpp-devdocs
       (format "No C++ DevDocs dataset in %s; run M-x devdocs-install RET cpp or set `cpp-devdocs-data-dir'%s"
               (or (and (bound-and-true-p devdocs-data-dir)
                        (expand-file-name devdocs-data-dir))
                   "the DevDocs data directory")
               (if cpp-devdocs--index-error
                   (format " (%s)" cpp-devdocs--index-error)
                 ""))
       :error))))

;;;###autoload
(defun cpp-devdocs-setup ()
  "Check the environment and enable `cpp-devdocs-mode' in C++ buffers.
Call this once from your init file, after setting `cpp-devdocs-data-dir'
when your DevDocs data lives somewhere else than `devdocs-data-dir'."
  (interactive)
  (dolist (hook '(c++-mode-hook c++-ts-mode-hook))
    (add-hook hook #'cpp-devdocs--setup-buffer))
  (cpp-devdocs--check-environment))

(provide 'cpp-devdocs)

;;; cpp-devdocs.el ends here
