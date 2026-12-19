;;; cpp-devdocs-test.el --- tests for cpp-devdocs -*- lexical-binding: t; -*-

;;; Commentary:

;; Fast tests for the parsing and resolution logic.  They use recorded clangd
;; hover payloads and a small fake index, so they neither start clangd nor
;; read the installed DevDocs dataset.  End-to-end behaviour is covered by
;; cpp-devdocs-integration-test.el.

;;; Code:

(require 'ert)
(require 'cpp-devdocs)

(defvar c++-mode-hook)
(defvar c++-ts-mode-hook)

;;; Recorded clangd 21 payloads

(defconst cpp-devdocs-test--hover-method
  "### instance-method `push_back`  \nprovided by `<vector>`  \n\n---\n→ `void`  \nParameters:  \n- `value_type && __x (aka int &&)`\n\n---\n```cpp\n// In vector<int>\npublic: constexpr void push_back(value_type &&__x)\n```")
(defconst cpp-devdocs-test--hover-method-user
  "### instance-method `emit`  \n\n---\n→ `void`  \n\n---\n```cpp\n// In vector\npublic: void emit()\n```")
(defconst cpp-devdocs-test--hover-param-const-ref
  "### param `x`  \n\n---\nType: `const std::vector<int> &`  \n\n---\n```cpp\n// In f\nconst std::vector<int> &x\n```")
(defconst cpp-devdocs-test--hover-param-stack
  "### param `x`  \n\n---\nType: `std::stack<int> &`  \n\n---\n```cpp\n// In f\nstd::stack<int> &x\n```")
(defconst cpp-devdocs-test--hover-var-const
  "### variable `x`  \n\n---\nType: `const std::vector<int>`  \n\n---\n```cpp\n// In f\nconst std::vector<int> x {}\n```")
(defconst cpp-devdocs-test--hover-var-stack
  "### variable `x`  \n\n---\nType: `std::stack<int>`  \n\n---\n```cpp\n// In f\nstd::stack<int> x\n```")
(defconst cpp-devdocs-test--hover-var-aka-stack
  "### variable `x`  \n\n---\nType: `Q (aka stack<int>)`  \n\n---\n```cpp\n// In f\nQ x\n```")
(defconst cpp-devdocs-test--hover-var-aka-vector
  "### variable `x`  \n\n---\nType: `Vec (aka vector<int>)`  \n\n---\n```cpp\n// In f\nVec x\n```")
(defconst cpp-devdocs-test--hover-alias-q
  "### type-alias `Q`  \n\n---\nType: `class std::stack<int>`  \n\n---\n```cpp\nusing Q = std::stack<int>\n```")
(defconst cpp-devdocs-test--hover-alias-vec
  "### type-alias `Vec`  \n\n---\nType: `class std::vector<int>`  \n\n---\n```cpp\nusing Vec = std::vector<int>\n```")
(defconst cpp-devdocs-test--hover-class-std
  "### class `stack<int, std::deque<int>>`  \nprovided by `<stack>`  \n\n---\n```cpp\n// In namespace std\ntemplate <> class stack<int, std::deque<int>> {}\n```")
(defconst cpp-devdocs-test--hover-struct-user
  "### struct `vector`  \n\n---\nSize: 1 byte, alignment 1 byte  \n\n---\n```cpp\nstruct vector {}\n```")
(defconst cpp-devdocs-test--hover-var-user-vector
  "### variable `x`  \n\n---\nType: `vector`  \n\n---\n```cpp\n// In f\nvector x\n```")
(defconst cpp-devdocs-test--hover-var-thing
  "### variable `x`  \n\n---\nType: `Thing`  \n\n---\n```cpp\n// In f\nThing x\n```")

(defconst cpp-devdocs-test--entries
  '("std::vector" "std::vector::push_back" "std::vector::empty" "std::vector::size"
    "std::stack" "std::stack::push" "std::stack::pop" "std::stack::top"
    "std::stack::empty" "std::stack::size" "std::stack::swap" "std::stack::emplace"
    "std::priority_queue" "std::priority_queue::push" "std::priority_queue::pop"
    "std::priority_queue::top" "std::priority_queue::empty" "std::priority_queue::size"
    "std::priority_queue::swap" "std::priority_queue::emplace"
    "std::array" "std::array::at" "std::array::size"
    "std::basic_string" "std::basic_string::find" "std::mutex" "std::optional")
  "Article names of the fake index used by the fast tests.")

;;; Fixtures

(defmacro cpp-devdocs-test--with-index (&rest body)
  "Run BODY against the fake index instead of the installed dataset."
  (declare (indent 0))
  `(let ((cpp-devdocs--documented-cache nil)
         (cpp-devdocs--index-error nil)
         (cpp-devdocs--lsp-error nil)
         (cpp-devdocs-data-dir "/cpp-devdocs-test/"))
     (cl-letf (((symbol-function 'devdocs--doc-metadata)
                (lambda (slug) (and (equal slug "cpp") 'fake-doc)))
               ((symbol-function 'devdocs--index)
                (lambda (_doc kind)
                 (and (eq kind 'entries)
                      (mapcar (lambda (name) (list (cons 'name name)))
                              cpp-devdocs-test--entries)))))
       ,@body)))

(defun cpp-devdocs-test--symbol-at (position)
  "Return the symbol at POSITION."
  (save-excursion
    (goto-char position)
    (when-let* ((bounds (bounds-of-thing-at-point 'symbol)))
      (buffer-substring-no-properties (car bounds) (cdr bounds)))))

(defun cpp-devdocs-test--hover (table)
  "Return a `cpp-devdocs--hover' stand-in answering from TABLE.
TABLE is an alist keyed by (SYMBOL . TRIMMED-LINE); anything it does not
mention has no hover, as clangd answers for an unfinished member access."
  (lambda (position)
    (save-excursion
      (goto-char position)
      (let* ((symbol (cpp-devdocs-test--symbol-at position))
             (line (string-trim
                    (buffer-substring-no-properties (line-beginning-position)
                                                    (line-end-position)))))
        (cdr (assoc (cons symbol line) table))))))

(defmacro cpp-devdocs-test--expect (table source search)
  "Run `cpp-devdocs-at-point' in SOURCE after SEARCH with hover TABLE.
Return the article name.  Any clangd request other than hover - including a
completion used as a fallback - fails the test, and so does a prompt."
  (declare (indent 1))
  `(cpp-devdocs-test--with-index
     (with-temp-buffer
       (c++-mode)
       (insert ,source)
       (setq-local lsp-mode t)
       (goto-char (point-min))
       (search-forward ,search)
       (goto-char (match-end 0))
       (save-window-excursion
         (cl-letf (((symbol-function 'cpp-devdocs--hover)
                    (cpp-devdocs-test--hover ,table))
                   ((symbol-function 'lsp-request)
                    (lambda (method &rest _)
                      (ert-fail (format "unexpected LSP request: %s" method))))
                   ((symbol-function 'cpp-devdocs--request)
                    (lambda (method &rest _)
                      (ert-fail (format "unexpected LSP request: %s" method))))
                   ((symbol-function 'completing-read)
                    (lambda (&rest _) (ert-fail "unexpected completing-read")))
                   ((symbol-function 'devdocs--render)
                    (lambda (_entry) (generate-new-buffer " *cpp-devdocs-render*")))
                   ((symbol-function 'display-buffer) (lambda (&rest _) nil)))
           (alist-get 'name (cpp-devdocs-at-point)))))))

(defun cpp-devdocs-test--error (table source search)
  "Run `cpp-devdocs-test--expect' and return the error it signals as a string."
  (prin1-to-string (should-error (cpp-devdocs-test--expect table source search)
                                 :type 'user-error)))

;;; Member expression detection

(defun cpp-devdocs-test--member (text search)
  "Return `cpp-devdocs--member-at-point' in a C++ buffer with TEXT at SEARCH."
  (with-temp-buffer
    (c++-mode)
    (insert text)
    (goto-char (point-min))
    (if search
        (progn (search-forward search) (goto-char (match-beginning 0)))
      (goto-char (point-max)))
    (cpp-devdocs--member-at-point)))

(ert-deftest cpp-devdocs-test-member-method ()
  (should (equal (cpp-devdocs-test--member "  v.push_back(1)" "push_back")
                 '("push_back" 5 3))))

(ert-deftest cpp-devdocs-test-member-arrow ()
  (should (equal (cpp-devdocs-test--member "  p->size()" "size")
                 '("size" 6 3))))

(ert-deftest cpp-devdocs-test-member-bare-dot ()
  (should (equal (cpp-devdocs-test--member "  v." nil) '(nil nil 3))))

(ert-deftest cpp-devdocs-test-member-space-before-dot ()
  (should (equal (cpp-devdocs-test--member "  v .push_back(1)" "push_back")
                 '("push_back" 6 3))))

(ert-deftest cpp-devdocs-test-member-call-result ()
  (should (equal (cpp-devdocs-test--member "  foo().bar()" "bar")
                 '("bar" 9 nil))))

(ert-deftest cpp-devdocs-test-member-unfinished-access-in-arguments ()
  ;; `v.push_back(x.│)' is about x, not about push_back.
  (should (equal (cpp-devdocs-test--member "  v.push_back(x." nil) '(nil nil 15)))
  ;; A plain argument still belongs to the enclosing call.
  (should (equal (cpp-devdocs-test--member "  v.push_back(1" nil)
                 '("push_back" 5 3))))

(ert-deftest cpp-devdocs-test-receiver-name ()
  (with-temp-buffer
    (insert "  lifo.")
    (goto-char (point-min))
    (search-forward "lifo")
    (should (equal (cpp-devdocs--receiver-name (match-beginning 0)) "lifo"))
    (should-not (cpp-devdocs--receiver-name nil))))

;;; Type parsing

(ert-deftest cpp-devdocs-test-parse-type-qualifiers ()
  (let ((type (cpp-devdocs--parse-type "const std::vector<int> &" ".")))
    (should (equal (plist-get type :name) "vector"))
    (should (plist-get type :qualified))
    (should (equal (plist-get type :raw-head) "vector")))
  (should (equal (plist-get (cpp-devdocs--parse-type "const std::vector<int>" ".") :name)
                 "vector"))
  (should (equal (plist-get (cpp-devdocs--parse-type "volatile int" ".") :name) "int")))

(ert-deftest cpp-devdocs-test-parse-type-aka ()
  (let ((type (cpp-devdocs--parse-type "Q (aka stack<int>)" ".")))
    (should (equal (plist-get type :name) "stack"))
    (should-not (plist-get type :qualified))
    (should (equal (plist-get type :raw-head) "Q"))
    (should (plist-get type :aka)))
  (let ((type (cpp-devdocs--parse-type "std::vector<Q, std::allocator<Q>>" ".")))
    (should (equal (plist-get type :name) "vector"))
    (should (plist-get type :qualified))))

(ert-deftest cpp-devdocs-test-parse-type-pointer-in-template ()
  "A `*' inside template arguments is not a pointer to the container."
  (should (equal (plist-get (cpp-devdocs--parse-type "priority_queue<Node *>" ".") :name)
                 "priority_queue"))
  (should (equal (plist-get (cpp-devdocs--parse-type "stack<Node *>" ".") :name)
                 "stack"))
  (should (equal (plist-get (cpp-devdocs--parse-type "std::stack<Node *> &" ".") :name)
                 "stack"))
  (should (equal (plist-get (cpp-devdocs--parse-type "stack<Node *> *" "->") :name)
                 "stack")))

(ert-deftest cpp-devdocs-test-parse-type-nested-and-members ()
  (should (equal (plist-get (cpp-devdocs--parse-type "std::vector<std::stack<int>>" ".") :name)
                 "vector"))
  ;; `X::iterator' is another type, not the container itself.
  (should-not (cpp-devdocs--parse-type "std::vector<int>::iterator" "."))
  (should-not (cpp-devdocs--parse-type "std::string::iterator" "."))
  ;; Pointers only go with `->'.
  (should-not (cpp-devdocs--parse-type "std::vector<int> *" "."))
  (should (equal (plist-get (cpp-devdocs--parse-type "std::vector<int> *" "->") :name)
                 "vector"))
  (should-not (cpp-devdocs--parse-type "int[3]" "."))
  (should-not (cpp-devdocs--parse-type "void (*)(int)" ".")))

;;; Hover parsing

(ert-deftest cpp-devdocs-test-hover-type-variable-and-param ()
  (cpp-devdocs-test--with-index
    (dolist (hover (list cpp-devdocs-test--hover-param-const-ref
                         cpp-devdocs-test--hover-var-const))
      (should (equal (plist-get (cpp-devdocs--hover-type hover ".") :name) "vector")))
    (should (equal (plist-get (cpp-devdocs--hover-type cpp-devdocs-test--hover-param-stack ".")
                              :name)
                   "stack"))
    ;; A variable hover carries a type; a method hover never does.
    (should-not (cpp-devdocs--hover-type cpp-devdocs-test--hover-method "."))
    (should-not (cpp-devdocs--hover-type nil "."))))

(ert-deftest cpp-devdocs-test-hover-owner-method-and-class ()
  (cpp-devdocs-test--with-index
    (let ((owner (cpp-devdocs--hover-owner cpp-devdocs-test--hover-method)))
      (should (equal (plist-get owner :name) "vector"))
      (should (plist-get owner :qualified)))
    (let ((owner (cpp-devdocs--hover-owner cpp-devdocs-test--hover-method-user)))
      (should (equal (plist-get owner :name) "vector"))
      ;; No `provided by <header>' means a user type.
      (should-not (plist-get owner :qualified)))
    (let ((owner (cpp-devdocs--hover-owner cpp-devdocs-test--hover-class-std)))
      (should (equal (plist-get owner :name) "stack"))
      (should (plist-get owner :qualified)))
    (let ((owner (cpp-devdocs--hover-owner cpp-devdocs-test--hover-struct-user)))
      (should (equal (plist-get owner :name) "vector"))
      (should-not (plist-get owner :qualified)))
    (let ((owner (cpp-devdocs--hover-owner cpp-devdocs-test--hover-alias-q)))
      (should (equal (plist-get owner :name) "stack"))
      (should (plist-get owner :qualified)))
    ;; A method header alone, and `// In <function>', are not containers.
    (should-not (cpp-devdocs--hover-owner "### instance-method `find`"))
    (should-not (cpp-devdocs--hover-owner nil))))

(ert-deftest cpp-devdocs-test-hover-extracts-text ()
  "`cpp-devdocs--hover' returns the hover text in both LSP shapes.
lsp-mode builds its payloads either as hash tables or as plists, and a
`MarkupContent' answer wraps the text in a `value' field."
  (cpp-devdocs-test--with-index
    (with-temp-buffer
      (insert "x")
      (cl-letf (((symbol-function 'lsp--text-document-position-params) (lambda () nil))
                ((symbol-function 'lsp-get)
                 (lambda (from key) (and (listp from) (plist-get from key)))))
        (cl-letf (((symbol-function 'cpp-devdocs--request)
                   (lambda (&rest _) '(:contents (:value "### variable `x`")))))
          (should (equal (cpp-devdocs--hover (point-min)) "### variable `x`")))
        (cl-letf (((symbol-function 'cpp-devdocs--request)
                   (lambda (&rest _) '(:contents "plain text"))))
          (should (equal (cpp-devdocs--hover (point-min)) "plain text")))
        (cl-letf (((symbol-function 'cpp-devdocs--request) (lambda (&rest _) nil)))
          (should-not (cpp-devdocs--hover (point-min))))))))

;;; Index

(ert-deftest cpp-devdocs-test-documented-p ()
  (cpp-devdocs-test--with-index
    (should (cpp-devdocs--documented-p "stack"))
    (should (cpp-devdocs--documented-p "priority_queue"))
    (should-not (cpp-devdocs--documented-p "Thing"))
    (should-not (cpp-devdocs--documented-p "main"))))

(ert-deftest cpp-devdocs-test-entry-and-alias ()
  (cpp-devdocs-test--with-index
    (should (equal (alist-get 'name (cpp-devdocs--entry "std::vector::push_back"))
                   "std::vector::push_back"))
    (should (equal (alist-get 'name (cpp-devdocs--entry "std::string::find"))
                   "std::basic_string::find"))
    (should (equal (alist-get 'name (cpp-devdocs--entry "std::string"))
                   "std::basic_string"))))

(ert-deftest cpp-devdocs-test-entry-alias-cycle ()
  (cpp-devdocs-test--with-index
    (let ((cpp-devdocs-aliases '(("string" . "string"))))
      (should-not (cpp-devdocs--entry "std::string")))))

(ert-deftest cpp-devdocs-test-index-failure-is-not-cached ()
  (let ((cpp-devdocs--documented-cache nil)
        (cpp-devdocs--index-error nil)
        (cpp-devdocs-data-dir "/cpp-devdocs-test/"))
    (cl-letf (((symbol-function 'devdocs--doc-metadata)
               (lambda (_slug) (user-error "no devdocs data"))))
      (should-not (cpp-devdocs--documented-p "vector"))
      (should (stringp cpp-devdocs--index-error))
      (should-not cpp-devdocs--documented-cache))))

;;; End-to-end resolution with recorded payloads

(ert-deftest cpp-devdocs-test-param-const-reference ()
  "A1: `const std::vector<int>& x' resolves to vector, not to array."
  (should (equal (cpp-devdocs-test--expect
                     `((("x" . "void f(const std::vector<int>& x)")
                        . ,cpp-devdocs-test--hover-param-const-ref))
                   "void f(const std::vector<int>& x)\n{\n  x.\n}\n"
                   "x.")
                 "std::vector")))

(ert-deftest cpp-devdocs-test-local-const-variable ()
  "A2: a const local variable resolves by its declaration."
  (should (equal (cpp-devdocs-test--expect
                     `((("x" . "const std::vector<int> x{};")
                        . ,cpp-devdocs-test--hover-var-const))
                   "void f()\n{\n  const std::vector<int> x{};\n  x.\n}\n"
                   "x.")
                 "std::vector")))

(ert-deftest cpp-devdocs-test-param-stack ()
  "A3: a parameter resolves without asking the user."
  (should (equal (cpp-devdocs-test--expect
                     `((("x" . "void f(std::stack<int>& x)")
                        . ,cpp-devdocs-test--hover-param-stack))
                   "void f(std::stack<int>& x)\n{\n  x.\n}\n"
                   "x.")
                 "std::stack")))

(ert-deftest cpp-devdocs-test-alias-variable ()
  "A4: a variable declared through an alias resolves via the alias hover."
  (should (equal (cpp-devdocs-test--expect
                     `((("x" . "Q x;") . ,cpp-devdocs-test--hover-var-aka-stack)
                       (("Q" . "Q x;") . ,cpp-devdocs-test--hover-alias-q))
                   "using Q = std::stack<int>;\nvoid f()\n{\n  Q x;\n  x.\n}\n"
                   "x.")
                 "std::stack")))

(ert-deftest cpp-devdocs-test-alias-vector-variable ()
  "A5: an alias of a vector resolves without asking completion."
  (should (equal (cpp-devdocs-test--expect
                     `((("x" . "Vec x;") . ,cpp-devdocs-test--hover-var-aka-vector)
                       (("Vec" . "Vec x;") . ,cpp-devdocs-test--hover-alias-vec))
                   "using Vec = std::vector<int>;\nvoid f()\n{\n  Vec x;\n  x.\n}\n"
                   "x.")
                 "std::vector")))

(ert-deftest cpp-devdocs-test-auto-local ()
  "A5: `auto' resolves at the declaration, without a completion fallback."
  (should (equal (cpp-devdocs-test--expect
                     `((("x" . "auto x = std::vector<int>{};")
                        . ,cpp-devdocs-test--hover-var-const))
                   "void f()\n{\n  auto x = std::vector<int>{};\n  x.\n}\n"
                   "x.")
                 "std::vector")))

(ert-deftest cpp-devdocs-test-shadowed-closed-block ()
  "B1: a declaration from a closed sibling block is not used."
  (should (equal (cpp-devdocs-test--expect
                     `((("x" . "std::vector<int> x;")
                        . ,cpp-devdocs-test--hover-var-const))
                   "void f()\n{\n  std::vector<int> x;\n  {\n    std::stack<int> x;\n  }\n  x.\n}\n"
                   "x.")
                 "std::vector")))

(ert-deftest cpp-devdocs-test-shadowed-unknown-type ()
  "B2: the nearest visible declaration wins, even without an article."
  (let ((error (cpp-devdocs-test--error
                `((("x" . "std::vector<int> x;") . ,cpp-devdocs-test--hover-var-const)
                  (("x" . "Thing x;") . ,cpp-devdocs-test--hover-var-thing))
                "struct Thing { int field; };\nvoid f()\n{\n  std::vector<int> x;\n  {\n    Thing x;\n    x.\n  }\n}\n"
                "x.")))
    (should (string-match-p "Thing" error))
    (should (string-match-p "no local DevDocs article" error))))

(ert-deftest cpp-devdocs-test-user-type-named-like-std ()
  "B3: a user type that shares a standard name is not a standard type."
  (let ((error (cpp-devdocs-test--error
                `((("x" . "vector x;") . ,cpp-devdocs-test--hover-var-user-vector)
                  (("vector" . "vector x;") . ,cpp-devdocs-test--hover-struct-user))
                "struct vector { void emit(); };\nvoid f()\n{\n  vector x;\n  x.\n}\n"
                "x.")))
    (should (string-match-p "not a standard library type" error))))

(ert-deftest cpp-devdocs-test-user-method-named-like-std ()
  "B3: a method of a user type named like a standard one is not ours."
  (let ((error (cpp-devdocs-test--error
                `((("emit" . "x.emit();") . ,cpp-devdocs-test--hover-method-user))
                "struct vector { void emit(); };\nvoid f()\n{\n  vector x;\n  x.emit();\n}\n"
                "x.emit")))
    (should (string-match-p "not a standard library type" error))))

(ert-deftest cpp-devdocs-test-std-method-still-works ()
  "A std method keeps working through `provided by <header>'."
  (should (equal (cpp-devdocs-test--expect
                     `((("push_back" . "v.push_back(1);") . ,cpp-devdocs-test--hover-method))
                   "void f()\n{\n  std::vector<int> v;\n  v.push_back(1);\n}\n"
                   "push_back")
                 "std::vector::push_back")))

;;; Request economy

(ert-deftest cpp-devdocs-test-one-hover-per-position ()
  "D1: a single command asks clangd at most once for any position."
  (cpp-devdocs-test--with-index
    (with-temp-buffer
      (c++-mode)
      (insert "void f()\n{\n  std::vector<int> x;\n  x.\n}\n")
      (setq-local lsp-mode t)
      (goto-char (point-min))
      (search-forward "x.")
      (goto-char (match-end 0))
      (let ((positions nil))
        (cl-letf (((symbol-function 'cpp-devdocs--hover)
                   (lambda (position) (push position positions) nil))
                  ((symbol-function 'cpp-devdocs--request) (lambda (&rest _) nil))
                  ((symbol-function 'lsp--text-document-position-params) (lambda () nil))
                  ((symbol-function 'completing-read)
                   (lambda (&rest _) (ert-fail "unexpected completing-read")))
                  ((symbol-function 'devdocs--render)
                   (lambda (_entry) (generate-new-buffer " *cpp-devdocs-render*"))))
          (should-error (cpp-devdocs-at-point) :type 'user-error))
        (should positions)
        (should (= (length positions) (length (delete-dups (copy-sequence positions)))))))))

;;; Setup and diagnostics

(ert-deftest cpp-devdocs-test-setup-warns-and-keeps-hooks ()
  "C1: a missing dataset warns, and both hooks are installed anyway."
  (let ((warnings nil)
        (old-mode c++-mode-hook)
        (old-ts (bound-and-true-p c++-ts-mode-hook)))
    (unwind-protect
        (progn
          (setq c++-mode-hook nil
                c++-ts-mode-hook nil)
          (cl-letf (((symbol-function 'display-warning)
                     (lambda (_type message &optional level)
                       (push (cons level message) warnings)))
                    ((symbol-function 'cpp-devdocs--documented-p)
                     (lambda (_name) nil)))
            (cpp-devdocs-setup)
            (should (memq #'cpp-devdocs--setup-buffer c++-mode-hook))
            (should (memq #'cpp-devdocs--setup-buffer c++-ts-mode-hook))
            (should (cl-find-if (lambda (w) (string-match-p "devdocs-install" (cdr w)))
                                warnings))
            (cpp-devdocs-setup)
            (should (= 1 (cl-count #'cpp-devdocs--setup-buffer c++-mode-hook)))))
      (setq c++-mode-hook old-mode
            c++-ts-mode-hook old-ts))))

(ert-deftest cpp-devdocs-test-command-without-dataset ()
  "C1: without a dataset the command fails before asking clangd."
  (with-temp-buffer
    (c++-mode)
    (setq-local lsp-mode t)
    (cl-letf (((symbol-function 'lsp-request)
               (lambda (&rest _) (ert-fail "LSP must not be queried")))
              ((symbol-function 'cpp-devdocs--documented-p) (lambda (_name) nil)))
      (should-error (cpp-devdocs-at-point) :type 'user-error))))

;;; Completion fallback

(ert-deftest cpp-devdocs-test-completion-empty-labels ()
  (skip-unless (require 'lsp-mode nil t))
  (cpp-devdocs-test--with-index
    (with-temp-buffer
      (c++-mode)
      (insert "x.")
      (goto-char (point-max))
      (cl-letf (((symbol-function 'cpp-devdocs--request) (lambda (&rest _) nil))
              ((symbol-function 'lsp--text-document-position-params) (lambda () nil)))
        (should-not (cpp-devdocs--container-from-completion))))))

(ert-deftest cpp-devdocs-test-completion-tie-asks ()
  (skip-unless (require 'lsp-mode nil t))
  (cpp-devdocs-test--with-index
    (with-temp-buffer
      (c++-mode)
      (insert "x.")
      (goto-char (point-max))
      (let ((asked nil)
            (labels '("push" "pop" "top" "empty" "size" "swap" "emplace")))
        (cl-letf (((symbol-function 'lsp--text-document-position-params)
                   (lambda () nil))
                  ((symbol-function 'cpp-devdocs--request)
                   (lambda (&rest _)
                     (mapcar (lambda (label)
                               (let ((item (make-hash-table :test 'equal)))
                                 (puthash "label" label item)
                                 item))
                             labels)))
                  ((symbol-function 'completing-read)
                   (lambda (_prompt choices &rest _)
                     (setq asked choices)
                     (car choices))))
          (let ((container (cpp-devdocs--container-from-completion)))
            (should asked)
            (should (member container '("stack" "priority_queue")))))))))

(provide 'cpp-devdocs-test)

;;; cpp-devdocs-test.el ends here
