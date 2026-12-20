;;; cpp-devdocs.el --- clangd-aware C++ DevDocs lookup -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Alex Antonov
;; Version: 0.3.0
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
;;   1. clangd's `textDocument/symbolInfo' on the member identifies its
;;      owning class even when hover omits the namespace;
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
;; The command is bounded: `cpp-devdocs-max-requests' and
;; `cpp-devdocs-time-budget' stop a lookup that would otherwise keep Emacs
;; blocked in synchronous LSP requests, and a position is hovered at most once
;; per command.
;;
;; See `cpp-devdocs-setup' for the entry point and README.md for the
;; prerequisites (clangd, lsp-mode, the devdocs package and its C++ dataset).

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(defvar devdocs-data-dir)
(defvar devdocs--data-format-version)
(defvar lsp-response-timeout)

(declare-function devdocs--render "devdocs" (entry))
(declare-function devdocs-goto-target "devdocs" ())
(declare-function lsp-get "lsp-protocol" (from key))
(declare-function lsp-request "lsp-mode" (method params &rest args))
(declare-function lsp--text-document-position-params "lsp-mode" ())
(declare-function lsp--position-to-point "lsp-mode" (position))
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

(defcustom cpp-devdocs-max-requests 10
  "Maximum number of LSP requests one lookup may send.
A lookup asks clangd about the member, the receiver, the receiver's
declaration and the type that declaration was written with; needing more
than that means the answer is not going to settle, and each request blocks
Emacs until clangd answers."
  :type 'integer)

(defcustom cpp-devdocs-time-budget 2.0
  "Seconds one lookup may spend waiting for clangd.
Synchronous LSP requests block Emacs, so the command stops asking once this
much time has passed and reports that it gave up."
  :type 'number)

;;;; The DevDocs index

(defvar cpp-devdocs--index nil
  "Cached C++ DevDocs index, or nil.
A plist with `:dir', `:stamp', `:names' (article name to entry), `:members'
\(container to member names) and `:types' (names that have member articles).")

(defvar cpp-devdocs--index-error nil
  "Reason the C++ DevDocs index could not be read, or nil.")

(defun cpp-devdocs--data-dir ()
  "Return the directory the DevDocs data is read from, or nil."
  (let ((dir (or cpp-devdocs-data-dir (and (boundp 'devdocs-data-dir) devdocs-data-dir))))
    (and (stringp dir)
         (not (string-empty-p dir))
         (file-name-as-directory (expand-file-name dir)))))

(defun cpp-devdocs--file-stamp (file)
  "Return a value that changes when FILE changes, or nil when it is missing."
  (let ((attributes (file-attributes file)))
    (and attributes
         (list (file-attribute-modification-time attributes)
               (file-attribute-size attributes)))))

(defun cpp-devdocs--dataset-stamp (dir)
  "Return the stamp of the C++ dataset in DIR, or nil when it is incomplete."
  (let ((metadata (and dir (cpp-devdocs--file-stamp (expand-file-name "cpp/metadata" dir))))
        (index (and dir (cpp-devdocs--file-stamp (expand-file-name "cpp/index" dir)))))
    (and metadata index (cons metadata index))))

(defun cpp-devdocs--read-data (file)
  "Read and return the single Lisp object stored in FILE."
  (with-temp-buffer
    (insert-file-contents file)
    (goto-char (point-min))
    (read (current-buffer))))

(defun cpp-devdocs--index-from-data (doc index)
  "Build the index plist from DOC metadata and the parsed INDEX alist.
Article names are kept in a hash table, so a later lookup does not walk the
6588 entries of the C++ dataset again."
  (let ((names (make-hash-table :test 'equal))
        (members (make-hash-table :test 'equal))
        (types (make-hash-table :test 'equal)))
    (dolist (entry (append (alist-get 'entries index) nil))
      (let ((name (alist-get 'name entry)))
        (when (and name (not (gethash name names)))
          ;; `devdocs--render' needs the document metadata in the entry.
          (puthash name (cons (cons 'doc doc) entry) names))))
    (maphash (lambda (name _entry)
               (when (string-match "\\`std::\\([[:alnum:]_]+\\)::\\(.+\\)\\'" name)
                 (let ((container (match-string 1 name)))
                   (puthash container
                            (cons (match-string 2 name) (gethash container members))
                            members))))
             names)
    (maphash (lambda (container _members)
               (when (gethash (concat "std::" container) names)
                 (puthash container t types)))
             members)
    (list :names names :members members :types types)))

(defun cpp-devdocs--load-index (dir)
  "Read the C++ DevDocs dataset in DIR and return the index plist.
Signals `user-error' with the original reason when the dataset is missing,
incomplete, of another format or unreadable."
  (let* ((metadata-file (expand-file-name "cpp/metadata" dir))
         (index-file (expand-file-name "cpp/index" dir))
         (format-version (if (boundp 'devdocs--data-format-version)
                             devdocs--data-format-version
                           1)))
    (cond
     ((not (file-exists-p metadata-file))
      (user-error "No C++ DevDocs dataset in %s; run M-x devdocs-install RET cpp" dir))
     ((not (file-exists-p index-file))
      (user-error "The C++ DevDocs dataset in %s is incomplete: run M-x devdocs-update-all"
                  dir)))
    (let* ((metadata (condition-case err
                         (cpp-devdocs--read-data metadata-file)
                       (error (user-error "Cannot read %s: %s"
                                          metadata-file (error-message-string err)))))
           (index (condition-case err
                      (cpp-devdocs--read-data index-file)
                    (error (user-error "Cannot read %s: %s"
                                       index-file (error-message-string err))))))
      (unless (and (consp metadata) (eql (car metadata) format-version))
        (user-error "The C++ DevDocs dataset in %s has format version %S, expected %S; run M-x devdocs-update-all"
                    dir (car metadata) format-version))
      (cpp-devdocs--index-from-data (cdr metadata) index))))

(defun cpp-devdocs--index ()
  "Return the C++ DevDocs index, reading it again when the dataset changes.
The cache is keyed by the data directory and by the modification time and
size of `cpp/metadata' and `cpp/index', so updating the dataset in place or
pointing `cpp-devdocs-data-dir' elsewhere is picked up without restarting
Emacs.  A failed read is never cached; the reason stays in
`cpp-devdocs--index-error'."
  (let* ((dir (cpp-devdocs--data-dir))
         (stamp (cpp-devdocs--dataset-stamp dir))
         (cached cpp-devdocs--index))
    (if (and cached
             (equal (plist-get cached :dir) dir)
             (equal (plist-get cached :stamp) stamp))
        cached
      (setq cpp-devdocs--index-error nil)
      (let ((index (if (null dir)
                       (progn (setq cpp-devdocs--index-error
                                    "`devdocs-data-dir' is not set")
                              nil)
                     (condition-case err
                         (let ((loaded (cpp-devdocs--load-index dir)))
                           (plist-put (plist-put loaded :dir dir) :stamp stamp))
                       (user-error
                        (setq cpp-devdocs--index-error (error-message-string err))
                        nil)))))
        (when index
          (setq cpp-devdocs--index index))
        index))))

(defun cpp-devdocs--documented-p (name &optional seen)
  "Return non-nil when the local C++ index has a type article for `std::NAME'.
An article whose name only matches a function (`std::sort') is not a type: a
type is recognised by its member articles, by an alias in
`cpp-devdocs-aliases' or by being listed in `cpp-devdocs-containers'."
  (let ((index (cpp-devdocs--index)))
    (when (and index name)
      (cond
       ((gethash name (plist-get index :types)) t)
       ((and (gethash (concat "std::" name) (plist-get index :names))
             (member name cpp-devdocs-containers))
        t)
       (t (let ((alias (cdr (assoc name cpp-devdocs-aliases))))
            (and alias
                 (not (member name seen))
                 (cpp-devdocs--documented-p alias (cons name seen)))))))))

(defun cpp-devdocs--entry (name &optional seen)
  "Return the DevDocs entry named NAME, or nil.
Type aliases such as `std::string' resolve to their canonical article; SEEN
guards against alias cycles in a user's configuration."
  (let ((index (cpp-devdocs--index)))
    (or (and index (gethash name (plist-get index :names)))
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

(defvar cpp-devdocs--request-count 0
  "Number of LSP requests sent during the current command.")

(defvar cpp-devdocs--request-limit nil
  "Maximum number of LSP requests for the current command, or nil for no limit.")

(defvar cpp-devdocs--deadline nil
  "Time by which the current command should have its answer, or nil.")

(defvar cpp-devdocs--budget-exceeded nil
  "Non-nil when the current command stopped asking clangd early.
Set when `cpp-devdocs--request-limit' or `cpp-devdocs--deadline' is reached;
the command then reports that it gave up instead of guessing a type.")

(defvar cpp-devdocs--hover-cache nil
  "Hash table of hover answers of the current command, or nil.
Keyed by buffer position and including the positions that answer nothing, so
a position is asked at most once per command.  It is let-bound by
`cpp-devdocs-at-point', which is also why an answer never outlives a command
that changed the buffer.")

(defun cpp-devdocs--request-allowed-p ()
  "Return non-nil when the current command may send another LSP request."
  (and (or (null cpp-devdocs--request-limit)
           (< cpp-devdocs--request-count cpp-devdocs--request-limit))
       (or (null cpp-devdocs--deadline)
           (< (float-time) cpp-devdocs--deadline))))

(defun cpp-devdocs--request-timeout ()
  "Return how long the next request may wait, or nil when no bound applies.
The bound is what is left of `cpp-devdocs--deadline', unless the user's
`lsp-response-timeout' is shorter: `lsp-request' already gives up at that
one, and a nil `lsp-response-timeout' means it would otherwise wait for ever."
  (let ((remaining (and cpp-devdocs--deadline
                       (- cpp-devdocs--deadline (float-time))))
        (response-timeout (and (boundp 'lsp-response-timeout)
                               lsp-response-timeout)))
    (when (and remaining
               (or (null response-timeout)
                   (< remaining response-timeout)))
      (max 0.0 remaining))))

(defun cpp-devdocs--request (method params)
  "Send an LSP request METHOD with PARAMS, within the command's budget.
Return the result, or nil.  A failed request records its message in
`cpp-devdocs--lsp-error'; running out of requests or time records
`cpp-devdocs--budget-exceeded'.  Neither is retried.  `C-g' still quits.

`lsp-request' is synchronous: it blocks Emacs until the server answers or
`lsp-response-timeout' expires (ten seconds by default, or forever when a
user set it to nil).  A lookup that hovered every candidate declaration in a
file with a hundred occurrences of the name therefore froze Emacs for up to a
hundred of those timeouts; the request and time budgets are what bound it."
  (cond
   (cpp-devdocs--lsp-error nil)
   (cpp-devdocs--budget-exceeded nil)
   ((not (cpp-devdocs--request-allowed-p))
    (setq cpp-devdocs--budget-exceeded t)
    nil)
   (t
    (setq cpp-devdocs--request-count (1+ cpp-devdocs--request-count))
    (let ((bound (cpp-devdocs--request-timeout)))
      (condition-case err
          (if bound
              ;; `lsp-request' waits synchronously for the server; the timer
              ;; cuts that wait when the command's budget runs out, so an
              ;; unresponsive clangd cannot hold Emacs longer than the budget.
              ;; The timeout branch marks the budget and answers nothing: its
              ;; value is what the caller would otherwise hand to `lsp-get'.
              (with-timeout (bound (setq cpp-devdocs--budget-exceeded t) nil)
                (lsp-request method params))
            (lsp-request method params))
        (error
         (if (or cpp-devdocs--budget-exceeded
                 (and cpp-devdocs--deadline
                      (<= cpp-devdocs--deadline (float-time))))
             (setq cpp-devdocs--budget-exceeded t)
           (setq cpp-devdocs--lsp-error (error-message-string err)))
         nil))))))

(defun cpp-devdocs--local-target (method position)
  "Return the unique target of METHOD at POSITION in the current document.
Never interpret offsets from a header as positions in the current buffer."
  (save-excursion
    (goto-char position)
    (let* ((params (lsp--text-document-position-params))
           (uri (plist-get (plist-get params :textDocument) :uri))
           (reply (and uri (cpp-devdocs--request method params)))
           (target (cond ((or (hash-table-p reply) (keywordp (car-safe reply))) reply)
                         ((length= reply 1) (elt reply 0)))))
      (when-let* ((loc target)
                  (file (or (lsp-get loc :uri) (lsp-get loc :targetUri)))
                  (_ (equal uri file))
                  (range (or (lsp-get loc :range) (lsp-get loc :targetSelectionRange)))
                  (start (lsp-get range :start)))
        (lsp--position-to-point start)))))

(defun cpp-devdocs--method-owner (method position)
  "Ask clangd for the qualified owner of METHOD at POSITION.
An empty namespace denotes a known global class, distinct from a missing
answer.  In particular, `vector::' is never evidence for `std::vector::'."
  (save-excursion
    (goto-char position)
    (let* ((symbols (cpp-devdocs--request "textDocument/symbolInfo"
                                          (lsp--text-document-position-params)))
           (symbol (and (length= symbols 1) (elt symbols 0)))
           (scope (and symbol (equal method (lsp-get symbol :name))
                       (lsp-get symbol :containerName))))
      (when (and scope (string-match "\\`\\(.*::\\)?\\([[:alnum:]_]+\\)::\\'" scope))
        (list :name (match-string 2 scope)
              :namespace (string-remove-suffix "::" (or (match-string 1 scope) "")))))))

(defun cpp-devdocs--hover-uncached (position)
  "Ask clangd for the hover text at POSITION."
  (save-excursion
    (goto-char position)
    (when-let* ((answer (cpp-devdocs--request "textDocument/hover"
                                              (lsp--text-document-position-params)))
                (contents (lsp-get answer :contents)))
      (cond ((stringp contents) contents)
            (contents (lsp-get contents :value))))))

(defun cpp-devdocs--hover (position)
  "Return clangd's hover text at POSITION, or nil when there is none.
Both LSP payload representations are handled: a plain string, and a
`MarkupContent' object whose `value' holds the text.  Within one command a
position is asked once, including the positions that answer nothing."
  (let ((cache (or cpp-devdocs--hover-cache
                   (setq cpp-devdocs--hover-cache (make-hash-table :test 'eql)))))
    (let ((cached (gethash position cache 'cpp-devdocs--unknown)))
      (if (not (eq cached 'cpp-devdocs--unknown))
          cached
        (let ((text (cpp-devdocs--hover-uncached position)))
          (puthash position text cache)
          text)))))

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
  "Return (NAME . NAMESPACE) for the core type TEXT, or nil.
NAMESPACE is the namespace clangd wrote with the name, a string, or nil for
an unqualified name.  OPERATOR is the access operator in use (`.' or `->'),
which decides whether a pointer is expected.  Class members, arrays and
unnamed types are rejected rather than mistaken for the outer type.  A `*'
inside template arguments (`priority_queue<Node *>') is not a pointer to the
container."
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
        (cons (match-string 2 head) (match-string 1 head))))))

(defun cpp-devdocs--parse-type (text operator)
  "Parse clangd type TEXT into a description, or nil.
The result is a plist: `:name' is the type name, `:namespace' the namespace
clangd wrote with it (nil when the name is unqualified), `:qualified' says
that namespace is `std', `:raw-head' is the name as written before any
`(aka …)' and `:aka' says an alias was expanded.  OPERATOR is passed to
`cpp-devdocs--type-token'."
  (let* ((parts (cpp-devdocs--type-aka text))
         (raw (cpp-devdocs--trim-type (car parts)))
         (canonical (cpp-devdocs--trim-type (cdr parts)))
         (canonical-token (cpp-devdocs--type-token canonical operator))
         (raw-token (cpp-devdocs--type-token raw operator)))
    (when canonical-token
      (list :name (car canonical-token)
            :namespace (cdr canonical-token)
            :qualified (equal (cdr canonical-token) "std")
            :raw-head (or (and raw-token (car raw-token)) (car canonical-token))
            :aka (not (equal raw canonical))))))

(defun cpp-devdocs--hover-type (hover operator &optional position)
  "Return the type described by a variable, field or parameter HOVER.
Such a hover carries the declared type on its `Type:' line; its `// In …'
line names the enclosing function, so it is never used as a type.  POSITION
is where the declaration stands, kept as `:at' for
`cpp-devdocs--std-type-p'."
  (when hover
    (let ((header (cpp-devdocs--hover-header hover)))
      (when (and header (memq (car header) cpp-devdocs--variable-kinds))
        (when-let* ((line (cpp-devdocs--hover-type-line hover))
                    (type (cpp-devdocs--parse-type line operator)))
          (if position (plist-put type :at position) type))))))

(defun cpp-devdocs--hover-namespace (hover token)
  "Return the namespace of a type hover, or nil.
TOKEN is the `cpp-devdocs--type-token' of the type name when the name itself
carries a namespace; otherwise clangd's `// In namespace X' line is used."
  (or (cdr token)
      (and (string-match "^// In namespace \\(.+\\)$" hover)
           (string-trim (match-string 1 hover)))))

(defun cpp-devdocs--hover-owner (hover)
  "Return a description of the class a method or type HOVER belongs to.
The plist has `:name', `:namespace' and `:qualified'.  clangd marks standard
library types with `provided by <header>' and names the namespace in its
`// In …' line, which is what separates them from a user type that shares a
standard name."
  (when hover
    (let ((header (cpp-devdocs--hover-header hover))
          (std (string-match-p "provided by `<" hover)))
      (when header
        (pcase (car header)
          ('instance-method
           (when (string-match "^// In \\(.+\\)$" hover)
             (when-let* ((token (cpp-devdocs--type-token (match-string 1 hover) nil)))
               (let ((namespace (cpp-devdocs--hover-namespace hover token)))
                 (list :name (car token)
                       :namespace namespace
                       :qualified (and (or std (equal namespace "std")) t))))))
          ((or 'class 'struct)
           (when-let* ((token (cpp-devdocs--type-token (cdr header) nil)))
             (let ((namespace (cpp-devdocs--hover-namespace hover token)))
               (list :name (car token)
                     :namespace namespace
                     :qualified (and (or std (equal namespace "std")) t)))))
          ('type-alias
           (when-let* ((line (cpp-devdocs--hover-type-line hover))
                       (type (cpp-devdocs--parse-type line nil)))
             (list :name (plist-get type :name)
                   :namespace (plist-get type :namespace)
                   :qualified (plist-get type :qualified)))))))))

;;;; Position analysis

(defun cpp-devdocs--access-operator-before (position)
  "Return the access operator that ends right before POSITION, or nil."
  (save-excursion
    (goto-char position)
    (forward-comment (- (point)))
    (cond ((and (eq (char-before) ?>) (eq (char-before (1- (point))) ?-)) "->")
          ((eq (char-before) ?.) ".")
          (t nil))))

(defun cpp-devdocs--receiver-before (position operator)
  "Return the start of the receiver identifier before the OPERATOR at POSITION."
  (when operator
    (save-excursion
      (goto-char position)
      (forward-comment (- (point)))
      (backward-char (if (equal operator "->") 2 1))
      (forward-comment (- (point)))
      (when-let* ((bounds (bounds-of-thing-at-point 'symbol)))
        (car bounds)))))

(defun cpp-devdocs--operator-after (position)
  "Return the access operator following the identifier at POSITION, or nil."
  (when position
    (save-excursion
      (goto-char position)
      (when-let* ((bounds (bounds-of-thing-at-point 'symbol)))
        (goto-char (cdr bounds))
        (forward-comment (point-max))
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

(defun cpp-devdocs--plain-receiver-p (position)
  "Return non-nil when the receiver at POSITION is a variable on its own.
`obj.x.', `a[i].', `f(x).' and `p->x.' name a field, an element or a call
result: searching the buffer for that identifier would find an unrelated
variable, so they are not resolved through a declaration."
  (when position
    (save-excursion
      (goto-char position)
      (when-let* ((bounds (bounds-of-thing-at-point 'symbol)))
        (let ((before (progn (goto-char (car bounds))
                             (forward-comment (- (point)))
                             (char-before)))
              (after (progn (goto-char (cdr bounds))
                            (forward-comment (point-max))
                            (if (looking-at "->") ?. (char-after)))))
          (and (eq after ?.)
               (not (memq before '(?. ?> ?: ?\] ?\))))))))))

(defun cpp-devdocs--innermost-block (position)
  "Return the innermost enclosing open paren at POSITION, or nil."
  (car (last (cpp-devdocs--block-chain position))))

(defun cpp-devdocs--receiver-chain (position)
  "Return the names of the receiver ending at POSITION, outermost first.
Each element is ((NAME . POS) . OPERATOR): the name, where it stands, and the
access operator that follows it, which decides whether a pointer fits.  The
walk stops at the first name that is not reached through `.` or `->'."
  (let ((chain nil)
        (pos position))
    (while pos
      (let* ((bounds (save-excursion
                       (goto-char pos)
                       (bounds-of-thing-at-point 'symbol)))
             (start (and bounds (car bounds)))
             (name (and bounds (buffer-substring-no-properties (car bounds) (cdr bounds)))))
        (if (null name)
            (setq pos nil)
          (push (cons (cons name pos) (cpp-devdocs--operator-after start)) chain)
          (setq pos (cpp-devdocs--receiver-before
                     start (cpp-devdocs--access-operator-before start))))))
    chain))

(defun cpp-devdocs--block-namespace (open)
  "Return the namespace the block OPEN opens, or nil for any other block.
Only a `namespace NAME' written right before the brace counts, so a namespace
declared elsewhere in the buffer is never mistaken for the enclosing one."
  (save-excursion
    (goto-char open)
    (skip-chars-backward " \t\n")
    (when (looking-back
           "\\_<namespace\\_>[ \t\n]+\\([A-Za-z_][A-Za-z0-9_:]*\\)"
           (max (point-min) (- (point) 120)) t)
      (match-string 1))))

(defun cpp-devdocs--enclosing-namespaces (position)
  "Return the namespaces of the blocks enclosing POSITION, outermost first.
A block that is not a namespace contributes nothing, so a `namespace b' that
was closed before POSITION is not part of its path."
  (delq nil (mapcar #'cpp-devdocs--block-namespace
                    (cpp-devdocs--block-chain position))))

(defun cpp-devdocs--namespace-prefix-p (path names)
  "Return non-nil when the namespace path PATH leads to NAMES.
An empty PATH is global scope, which is visible from everywhere and so never
hides a definition."
  (and path
       (<= (length path) (length names))
       (equal path (seq-take names (length path)))))

(defun cpp-devdocs--class-bodies (class)
  "Return the candidates of CLASS defined in this buffer.
Each candidate is ((OPEN . CLOSE) . NAMESPACES) with the namespaces enclosing
the definition.  A definition without its closing brace is skipped: the scan
never waits for one."
  (when class
    (save-excursion
      (goto-char (point-min))
      (let (bodies)
        (while (re-search-forward
                (concat "\\_<\\(?:struct\\|class\\)[ \t\n]+"
                        (regexp-quote class) "\\_>")
                nil t)
          (let ((done nil))
            ;; The body starts at the next `{'; `struct S;' and `struct S :
            ;; Base' end before one.  Every branch advances or stops.
            (while (and (not done) (not (eobp)))
              (cond
               ((eq (char-after) ?{)
                (let ((close (ignore-errors (scan-sexps (point) 1))))
                  ;; An unbalanced body (`struct S {' cut off) has no close:
                  ;; nothing to search and no reason to wait for one.
                  (when close
                    (push (list (cons (point) close)
                                (cpp-devdocs--enclosing-namespaces (point)))
                          bodies))
                  (setq done t)))
               ((memq (char-after) '(?\; ?\))) (setq done t))
               (t (forward-char 1))))))
        bodies))))

(defun cpp-devdocs--using-declarations (class)
  "Return ((POSITION . NAMESPACE) ...) for `using NAMESPACE::CLASS' here.
Text in comments and string literals is not a declaration and is skipped."
  (let (found)
    (save-excursion
      (goto-char (point-min))
      (while (re-search-forward
              (concat "\\_<using[ \t\n]+\\([A-Za-z_][A-Za-z0-9_:]*\\)::"
                      (regexp-quote class) "\\_>")
              nil t)
        ;; `syntax-ppss' moves point and would make the search find the same
        ;; match for ever, so position and name are taken off it first.
        (let ((position (match-beginning 0))
              (namespace (match-string 1)))
          (unless (nth 8 (save-excursion (syntax-ppss position)))
            (push (cons position namespace) found)))))
    (nreverse found)))

(defun cpp-devdocs--namespace-scope-p (position)
  "Return non-nil when POSITION is at namespace scope, not in a body.
A `using' inside a function or class body hides outer names, which is valid
C++; at namespace scope it collides with a class of the same name there."
  (let ((block (cpp-devdocs--innermost-block position)))
    (or (null block)
        (cpp-devdocs--block-namespace block))))

(defun cpp-devdocs--using-conflict-p (using bodies)
  "Return non-nil when USING declares a name taken at the same scope.
USING is (POSITION . NAMESPACE) from `cpp-devdocs--using-declarations' and
BODIES are the candidate definitions of the class.  A namespace-scope
`using NS::S;' next to a `struct S' of that scope is ill-formed C++, and
clangd keeps the class, so nothing is assumed then."
  (and (cpp-devdocs--namespace-scope-p (car using))
       (let ((scope (cpp-devdocs--block-chain (car using))))
         (cl-some (lambda (candidate)
                    (equal (cpp-devdocs--block-chain (car (car candidate)))
                           scope))
                  bodies))))

(defun cpp-devdocs--class-body (class namespace &optional position)
  "Return the (OPEN . CLOSE) positions of the body of CLASS in this buffer.
NAMESPACE is the namespace the type was written with, or nil when the name
is unqualified; POSITION is where the type is written.  A qualified name
picks the definition in that namespace.

An unqualified name is resolved as C++ would at POSITION.  A `using
NS::CLASS' written before POSITION in a scope around it settles the name as
that class, unless the declaration sits at namespace scope next to a class of
the same name, which is ill-formed and where clangd keeps the class.  Without
one, the definition whose braces also enclose POSITION wins, innermost first.

The value is the body, `ambiguous' when several definitions compete for the
name (a tie, two `using' targets, a conflicting `using', or a namespace
opened again in another block, which may hold the class C++ finds here), and
nil when this buffer says nothing about the name.  Only a single candidate
is ever returned."
  (let ((bodies (cpp-devdocs--class-bodies class)))
    (cond
     ((null class) nil)
     (namespace
      (let ((wanted (split-string namespace "::" t)))
        (let ((matching
               (cl-remove-if-not
                (lambda (candidate)
                  (equal (nth 1 candidate) wanted))
                bodies)))
          (cond
           ((= 1 (length matching)) (car (car matching)))
           (matching 'ambiguous)))))
     (t
      (let* ((at (or position (point)))
             (scope (cpp-devdocs--block-chain at))
             (usings (cl-remove-if-not
                      (lambda (using)
                        (and (< (car using) at)
                             (cpp-devdocs--visible-p
                              (cpp-devdocs--block-chain (car using)) scope)))
                      (cpp-devdocs--using-declarations class)))
             (targets (delete-dups (mapcar #'cdr usings))))
        (cond
         ((cdr targets) 'ambiguous)
         (targets
          (if (cpp-devdocs--using-conflict-p (car usings) bodies)
              'ambiguous
            (cpp-devdocs--class-body class (car targets) at)))
         (t
          (let (visible elsewhere)
            (dolist (candidate bodies)
              (let ((chain (cpp-devdocs--block-chain (car (car candidate)))))
                (cond
                 ((cpp-devdocs--visible-p chain scope)
                  (push (cons (car candidate) (length chain)) visible))
                 ;; `namespace b' reopened in another block can hold the class
                 ;; C++ looks up from here, so a visible definition further out
                 ;; is not trusted.
                 ((cpp-devdocs--namespace-prefix-p
                   (nth 1 candidate)
                   (cpp-devdocs--enclosing-namespaces at))
                  (push candidate elsewhere)))))
            (cond
             (elsewhere 'ambiguous)
             (t
              (let* ((depth (apply #'max 0 (mapcar #'cdr visible)))
                     (deepest (cl-remove-if-not
                               (lambda (candidate)
                                 (= (cdr candidate) depth))
                               visible)))
                (cond
                 ((null deepest) nil)
                 ((= 1 (length deepest)) (car (car deepest)))
                 (t 'ambiguous)))))))))))))

(defun cpp-devdocs--type-body (position)
  "Find the local class body clangd identifies for the variable at POSITION.
This also works for nested types like b::Outer::Inner whose qualified
names the simple container parser intentionally does not accept."
  (when-let* ((at position)
              (target (cpp-devdocs--local-target "textDocument/typeDefinition" at)))
    (save-excursion
      (goto-char target)
      (when (looking-at "[[:alnum:]_]+\\_>[ \t\n]*\\(?:final[ \t\n]+\\)?{")
        (let* ((open (1- (match-end 0)))
               (close (ignore-errors (scan-sexps open 1))))
          (and close (cons open close)))))))

(defun cpp-devdocs--field-type (class namespace member operator &optional position)
  "Return the type of MEMBER in the definition of CLASS, or nil.
NAMESPACE tells which definition of CLASS is meant, POSITION where the type
is written and OPERATOR the access operator used with MEMBER.  `ambiguous'
when the definition of CLASS itself is.  The candidate must be a field of
that class and is confirmed by its own hover, so a local variable of the same
name inside a method body is not taken for the field."
  (let ((body (or (cpp-devdocs--type-body position)
                  (and class (cpp-devdocs--class-body class namespace position))))
        (case-fold-search nil))
    (cond
     ((eq body 'ambiguous) 'ambiguous)
     (body
      (save-excursion
        (goto-char (car body))
        (let (found)
          (while (and (not found)
                      (re-search-forward (concat "\\_<" (regexp-quote member) "\\_>")
                                         (cdr body) t))
            (let ((start (match-beginning 0)))
              ;; `save-excursion' keeps point at the end of the match for the
              ;; next iteration whatever the checks below do.
              (save-excursion
                (when (and (eql (cpp-devdocs--innermost-block start) (car body))
                           (not (cpp-devdocs--member-access-before-p start)))
                  (let* ((hover (cpp-devdocs--hover start))
                         (header (cpp-devdocs--hover-header hover)))
                    (when (and header
                               (eq (car header) 'field)
                               (equal (cdr header) member))
                      ;; Keep the location even when the field's type is
                      ;; too complex to parse.  The next step can ask clangd.
                      (setq found (or (cpp-devdocs--hover-type hover operator start)
                                      (list :at start)))))))))
          found))))))

(defun cpp-devdocs--chain-type (chain)
  "Return the type of the member expression CHAIN, or nil.
CHAIN comes from `cpp-devdocs--receiver-chain'.  The first name is a
variable and the rest are members of the class its type names, which has to
be defined in this buffer; each access uses its own `.` or `->' operator.
`ambiguous' when a class name along the chain cannot be settled."
  (when chain
    (let* ((base (car chain))
           (name (car (car base)))
           (base-pos (cdr (car base)))
           (decl (and (cpp-devdocs--plain-receiver-p base-pos)
                      (cpp-devdocs--declaration-position name base-pos)))
           (info (and decl
                      (or (cpp-devdocs--hover-type (cpp-devdocs--hover decl)
                                                   (cdr base) decl)
                          (list :at decl)))))
      (dolist (member (cdr chain))
        (when (and info (not (eq info 'ambiguous)))
          (setq info (cpp-devdocs--field-type
                      (plist-get info :name)
                      (plist-get info :namespace)
                      (car (car member))
                      (cdr member)
                      (or (plist-get info :at) decl)))))
      info)))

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
`save-excursion' matters here: `syntax-ppss' moves point to the paren it
reports, and callers keep searching from where they were."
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
    (forward-comment (- (point)))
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
                    (not cpp-devdocs--lsp-error)
                    (not cpp-devdocs--budget-exceeded)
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

(defconst cpp-devdocs--token-window 200
  "How far around a declaration the type it was written with is looked for.")

(defun cpp-devdocs--type-token-position (token position)
  "Find the spelling of TOKEN in the declaration at POSITION.
Do not take a later parameter or a constructor argument as evidence for
this variable's type.  For `auto v = vector<int>{}', inspect the type
immediately following the assignment."
  (save-excursion
    (goto-char position)
    (let ((case-fold-search nil)
          (start (max (point-min) (- position cpp-devdocs--token-window)))
          (type (concat "\\_<" (regexp-quote token) "\\_>")))
      (when (re-search-backward (concat type "\\|\\_<auto\\_>\\|[;{}]") start t)
        (cond
         ((looking-at type) (point))
         ((looking-at "\\_<auto\\_>")
          (goto-char position)
          (when (looking-at (concat "[[:alnum:]_]+[ \t\n]*=[ \t\n]*"
                                    "\\(?:std::\\)?\\(" type "\\)"))
            (match-beginning 1))))))))

;;;; Deciding on the type

(defun cpp-devdocs--stopped-p ()
  "Return non-nil when the lookup can no longer ask clangd."
  (or cpp-devdocs--lsp-error cpp-devdocs--budget-exceeded))

(defun cpp-devdocs--report-stopped ()
  "Signal the `user-error' explaining why the lookup stopped, or nil.
Nothing is signalled when it did not stop."
  (cond
   (cpp-devdocs--lsp-error
    (user-error "clangd request failed: %s" cpp-devdocs--lsp-error))
   (cpp-devdocs--budget-exceeded
    (user-error "Gave up after %d requests without a settled type; use M-x devdocs-lookup for a manual search"
                cpp-devdocs--request-count))
   (t nil)))

(defun cpp-devdocs--std-type-p (info position)
  "Return non-nil when the type in INFO is known to be a standard library one.
`:namespace' settles the question when clangd spelled one: only `std' counts,
so `my::vector' is never taken for `std::vector'.  An unqualified name
\(clangd drops `std::' under a using-directive) is confirmed by hovering the
type where the declaration spells it, which is where clangd writes
`provided by <header>' or names an alias target."
  (let ((namespace (plist-get info :namespace)))
    (cond
     ((equal namespace "std") t)
     (namespace nil)
     ((plist-get info :qualified) t)
     ((cpp-devdocs--stopped-p) nil)
     (t
      ;; A use can be next to an unrelated std::vector or shadow an older
      ;; declaration.  Only inspect the statement clangd resolves it to.
      (when-let* ((at position)
                  (decl (cpp-devdocs--local-target "textDocument/definition" at))
                  (token (or (plist-get info :raw-head) (plist-get info :name)))
                  (pos (cpp-devdocs--type-token-position token decl))
                  (owner (cpp-devdocs--hover-owner (cpp-devdocs--hover pos))))
        (and (plist-get owner :qualified)
             (equal (plist-get owner :name) (plist-get info :name))
             (member (plist-get owner :namespace) '(nil "std"))))))))

(defun cpp-devdocs--type-container (info position)
  "Return the container name documented for type INFO, or nil.
POSITION is where the type is used, for `cpp-devdocs--std-type-p'; a
declaration position recorded in INFO takes precedence.  A known type without
an article signals `user-error' instead of trying another name."
  (when (and info (plist-get info :name))
    (let ((name (plist-get info :name))
          (position (or (plist-get info :at) position)))
      (cond
       ((not (cpp-devdocs--documented-p name))
        (user-error "clangd reports type `%s' here; no local DevDocs article for it"
                    name))
       ((not (cpp-devdocs--std-type-p info position))
        ;; A type that could not be confirmed because the requests ran out is
        ;; not the same as one clangd says is not standard.
        (cpp-devdocs--report-stopped)
        (user-error "clangd reports type `%s' here, which is not a standard library type"
                    name))
       (t name)))))

;;;; Consulting the whole chain

(defun cpp-devdocs--field-container (position)
  "Return the documented container stored in a field at POSITION.
For a field without its own type article, keep looking up the enclosing
member as usual, e.g. `first' on a pair of integers."
  (when-let* ((hover (and position (cpp-devdocs--hover position)))
              (_ (eq (car (cpp-devdocs--hover-header hover)) 'field))
              (field (cpp-devdocs--hover-type hover nil position))
              (_ (cpp-devdocs--documented-p (plist-get field :name))))
    (cpp-devdocs--type-container field position)))

(defun cpp-devdocs--container-at-point (method method-pos receiver-pos receiver-name operator)
  "Return the documented container name for the member expression at point.
Try clangd's method owner, hover, the declaration and member completions.
A chain whose class name is ambiguous is an answer in itself: the completions
are not guessed from then."
  (let* ((hover-pos (or method-pos receiver-pos (point)))
         (hover (cpp-devdocs--hover hover-pos))
         (owner (and method (eq (car (cpp-devdocs--hover-header hover)) 'instance-method)
                     (cpp-devdocs--method-owner method method-pos)))
         (chain nil))
    (or
     (cpp-devdocs--type-container owner nil)
     ;; On a bare variable or type there is no member access to parse.
     (and (not method) (not receiver-pos)
          (cpp-devdocs--type-container
           (or (cpp-devdocs--hover-type hover nil hover-pos)
               (cpp-devdocs--hover-owner hover))
           hover-pos))
     (let* ((fallback (and method (cpp-devdocs--hover-owner hover)))
            (receiver (and receiver-pos
                           (cpp-devdocs--hover-type (cpp-devdocs--hover receiver-pos)
                                                    operator receiver-pos))))
       (cpp-devdocs--type-container
        (if (and fallback
                 (or (plist-get fallback :namespace)
                     (plist-get fallback :qualified)
                     (not (equal (plist-get receiver :name) (plist-get fallback :name)))))
            fallback
          receiver)
        nil))
     (let ((decl-pos (and receiver-pos
                          (cpp-devdocs--plain-receiver-p receiver-pos)
                          (cpp-devdocs--declaration-position receiver-name receiver-pos))))
       (and decl-pos
            (cpp-devdocs--type-container
             (cpp-devdocs--hover-type (cpp-devdocs--hover decl-pos) operator decl-pos)
             decl-pos)))
     ;; `chain' is set on the way to the completion guess below, so an
     ;; ambiguous class name stops before it.
     (and (setq chain (and receiver-pos
                           (not (cpp-devdocs--plain-receiver-p receiver-pos))
                           (cpp-devdocs--chain-type
                            (cpp-devdocs--receiver-chain receiver-pos))))
          (not (eq chain 'ambiguous))
          (cpp-devdocs--type-container chain receiver-pos))
     (and receiver-pos (null method)
          (not (eq chain 'ambiguous))
          (not cpp-devdocs--budget-exceeded)
          (not cpp-devdocs--lsp-error)
          (cpp-devdocs--container-from-completion)))))

;;;; Guessing from member completions

(defconst cpp-devdocs--min-score 0.45
  "The best member match must be strictly above this to be used.")

(defconst cpp-devdocs--ambiguity 0.05
  "How close two candidates may be before the user is asked.")

(defun cpp-devdocs--member-scores (labels containers members)
  "Return ((CONTAINER . SCORE) ...) for CONTAINERS, best first.
LABELS are clangd's completion labels and MEMBERS a hash table from container
to its member names.  SCORE is the Jaccard similarity of the two member
sets."
  (let (scores)
    (dolist (container containers)
      (let* ((article (or (cdr (assoc container cpp-devdocs-aliases)) container))
             (methods (delete-dups (copy-sequence (gethash article members))))
             (common (cl-count-if (lambda (label) (member label methods)) labels))
             (union (+ (length labels) (length methods) (- common))))
        (push (cons container
                    (if (or (null labels) (null methods) (<= union 0))
                        0.0
                      (/ (float common) union)))
              scores)))
    (sort scores (lambda (a b) (> (cdr a) (cdr b))))))

(defun cpp-devdocs--choose-container (scores)
  "Return the container chosen from SCORES, or `ambiguous', or nil.
The best score must be strictly above `cpp-devdocs--min-score'; a runner-up
closer than `cpp-devdocs--ambiguity' makes the choice ambiguous."
  (when (and scores (> (cdar scores) cpp-devdocs--min-score))
    (if (and (cadr scores)
             (< (- (cdar scores) (cdadr scores)) cpp-devdocs--ambiguity))
        'ambiguous
      (caar scores))))

(defun cpp-devdocs--ambiguous-candidates (scores)
  "Return the containers of SCORES within `cpp-devdocs--ambiguity' of the best.
Two names that resolve to the same article (a type and its alias) are offered
once."
  (let ((best (cdar scores))
        (seen (make-hash-table :test 'equal))
        candidates)
    (dolist (item scores)
      (when (< (- best (cdr item)) cpp-devdocs--ambiguity)
        (let* ((name (car item))
               (entry (cpp-devdocs--entry (concat "std::" name)))
               (key (or (and entry (alist-get 'path entry)) name)))
          (unless (gethash key seen)
            (puthash key t seen)
            (setq candidates (append candidates (list name)))))))
    candidates))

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
      (let* ((index (cpp-devdocs--index))
             (members (and index (plist-get index :members)))
             (scores (cpp-devdocs--member-scores labels cpp-devdocs-containers members)))
        (let ((choice (cpp-devdocs--choose-container scores)))
          (cond
           ((eq choice 'ambiguous)
            (completing-read "Container (clangd members are ambiguous): "
                             (cpp-devdocs--ambiguous-candidates scores) nil t))
           ((stringp choice) choice)))))))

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
    (user-error "%s" (or cpp-devdocs--index-error
                        (format "No C++ DevDocs dataset in %s; run M-x devdocs-install RET cpp or set `cpp-devdocs-data-dir'"
                                (or (cpp-devdocs--data-dir)
                                    "the DevDocs data directory")))))
  (let ((cpp-devdocs--lsp-error nil)
        (cpp-devdocs--budget-exceeded nil)
        (cpp-devdocs--request-count 0)
        (cpp-devdocs--request-limit cpp-devdocs-max-requests)
        (cpp-devdocs--deadline (and cpp-devdocs-time-budget
                                    (+ (float-time) cpp-devdocs-time-budget)))
        (cpp-devdocs--hover-cache (make-hash-table :test 'eql)))
    (pcase-let* ((`(,method ,method-pos ,receiver-pos)
                  (cpp-devdocs--member-at-point))
                 (field-type (cpp-devdocs--field-container method-pos))
                 (receiver-name (cpp-devdocs--receiver-name receiver-pos))
                 (operator (cpp-devdocs--operator-after receiver-pos))
                 (container (or field-type
                                (cpp-devdocs--container-at-point
                                 method method-pos receiver-pos receiver-name operator)))
                 (name (and container
                            (concat "std::" container
                                    (when (and method (not field-type))
                                      (concat "::" method)))))
                 (entry (and name (cpp-devdocs--entry name))))
      (unless container
        (cpp-devdocs--report-stopped)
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
                     "`lsp-mode' is missing; clangd is reached through LSP" :error))
  (unless (executable-find "clangd")
    (display-warning 'cpp-devdocs "clangd was not found in `exec-path'" :error))
  (unless (cpp-devdocs--documented-p "vector")
    (display-warning
     'cpp-devdocs
     (or cpp-devdocs--index-error
         (format "No C++ DevDocs dataset in %s; run M-x devdocs-install RET cpp or set `cpp-devdocs-data-dir'"
                 (or (cpp-devdocs--data-dir) "the DevDocs data directory")))
     :error)))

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
