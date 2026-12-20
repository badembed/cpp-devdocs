;;; cpp-devdocs-test.el --- tests for cpp-devdocs -*- lexical-binding: t; -*-

;;; Commentary:

;; Fast tests for the parsing and resolution logic.  They use recorded clangd
;; hover payloads, a temporary C++ DevDocs dataset on disk and an
;; `lsp-request' stand-in, so they need neither clangd, nor an installed
;; dataset, nor a loaded lsp-mode.  End-to-end behaviour is covered by
;; cpp-devdocs-integration-test.el.

;;; Code:

(require 'ert)
(require 'devdocs nil t)
(require 'cpp-devdocs)

(defvar c++-mode-hook)
(defvar c++-ts-mode-hook)
(defvar lsp-response-timeout)

;;; Recorded clangd 21 payloads

(defconst cpp-devdocs-test--hover-method
  "### instance-method `push_back`  \nprovided by `<vector>`  \n\n---\n→ `void`  \nParameters:  \n- `value_type && __x (aka int &&)`\n\n---\n```cpp\n// In vector<int>\npublic: constexpr void push_back(value_type &&__x)\n```")
(defconst cpp-devdocs-test--hover-method-user
  "### instance-method `emit`  \n\n---\n→ `void`  \n\n---\n```cpp\n// In vector\npublic: void emit()\n```")
(defconst cpp-devdocs-test--hover-method-my
  "### instance-method `emit`  \n\n---\n→ `void`  \n\n---\n```cpp\n// In my::vector\npublic: void emit()\n```")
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
(defconst cpp-devdocs-test--hover-class-vector-std
  "### class `vector<int, std::allocator<int>>`  \nprovided by `<vector>`  \n\n---\n```cpp\n// In namespace std\ntemplate <> class vector<int, std::allocator<int>> {}\n```")
(defconst cpp-devdocs-test--hover-class-my
  "### struct `vector`  \n\n---\nSize: 4 bytes  \n\n---\n```cpp\n// In namespace my\nstruct vector {}\n```")
(defconst cpp-devdocs-test--hover-struct-user
  "### struct `vector`  \n\n---\nSize: 1 byte, alignment 1 byte  \n\n---\n```cpp\nstruct vector {}\n```")
(defconst cpp-devdocs-test--hover-var-user-vector
  "### variable `x`  \n\n---\nType: `vector`  \n\n---\n```cpp\n// In f\nvector x\n```")
(defconst cpp-devdocs-test--hover-var-my-vector
  "### variable `x`  \n\n---\nType: `my::vector`  \n\n---\n```cpp\n// In f\nmy::vector x\n```")
(defconst cpp-devdocs-test--hover-var-auto-vector
  "### variable `v`  \n\n---\nType: `vector<int>`  \n\n---\n```cpp\n// In f\nauto v = vector<int>{}\n```")
(defconst cpp-devdocs-test--hover-field-stack
  "### field `x`  \n\n---\nType: `std::stack<int>`  \n\n---\n```cpp\n// In S\nstd::stack<int> x\n```")
(defconst cpp-devdocs-test--hover-var-s
  "### variable `obj`  \n\n---\nType: `S`  \n\n---\n```cpp\n// In f\nS obj\n```")
(defconst cpp-devdocs-test--hover-field-vector
  "### field `x`  \n\n---\nType: `std::vector<int>`  \n\n---\n```cpp\n// In S\nstd::vector<int> x\n```")
(defconst cpp-devdocs-test--hover-var-b-s
  "### variable `obj`  \n\n---\nType: `b::S`  \n\n---\n```cpp\n// In f\nb::S obj\n```")
(defconst cpp-devdocs-test--hover-var-s-pointer
  "### variable `p`  \n\n---\nType: `S *`  \n\n---\n```cpp\n// In f\nS *p\n```")
(defconst cpp-devdocs-test--hover-var-b-outer
  "### variable `obj`  \n\n---\nType: `b::Outer`  \n\n---\n```cpp\n// In f\nb::Outer obj\n```")
(defconst cpp-devdocs-test--hover-field-inner
  "### field `inner`  \n\n---\nType: `Inner`  \nOffset: 0 bytes  \nSize: 48 bytes, alignment 8 bytes  \n\n---\n```cpp\n// In Outer\npublic: Inner inner\n```")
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
    "std::basic_string" "std::basic_string::find" "std::mutex" "std::mutex::lock"
    "std::optional" "std::sort")
  "Article names of the dataset the fast tests build on disk.")

;;; Fixture: a temporary DevDocs dataset

(defun cpp-devdocs-test--write-dataset (dir entries)
  "Write a minimal C++ DevDocs dataset with ENTRIES into DIR."
  (make-directory (expand-file-name "cpp" dir) t)
  (with-temp-file (expand-file-name "cpp/metadata" dir)
    (prin1 '(1 (name . "C++") (slug . "cpp") (type . "cppref")) (current-buffer)))
  (with-temp-file (expand-file-name "cpp/index" dir)
    (prin1 (list (cons 'entries
                       (vconcat
                        (mapcar (lambda (name)
                                  (list (cons 'name name)
                                        (cons 'path "cpp/x")
                                        (cons 'type "cppref")))
                                entries))))
           (current-buffer))
    (insert "\n"))
  dir)

(defmacro cpp-devdocs-test--with-dataset (&rest body)
  "Run BODY with a temporary C++ dataset and a cold index cache."
  (declare (indent 0))
  `(let* ((dir (file-name-as-directory (make-temp-file "cpp-devdocs-ds" t)))
          (cpp-devdocs-data-dir dir)
          (cpp-devdocs--index nil)
          (cpp-devdocs--index-error nil))
     (unwind-protect
         (progn
           (cpp-devdocs-test--write-dataset dir cpp-devdocs-test--entries)
           ,@body)
       (ignore-errors (delete-directory dir t)))))

;;; Fixture: an `lsp-request' stand-in

(defvar cpp-devdocs-test--requests nil
  "Requests of the lookup in progress or just finished, newest first.")

(defvar cpp-devdocs-test--delay nil
  "Seconds each stand-in answer takes, for the time budget tests.")

(defvar cpp-devdocs-test--completion nil
  "Labels the stand-in returns for a completion request, or nil.")

(defvar cpp-devdocs-test--definition nil
  "Text starting at the definition, or nil to model a self-definition.")

(defvar cpp-devdocs-test--symbols nil
  "Response to clangd's symbolInfo request.")

(defvar cpp-devdocs-test--prompt 'fail
  "What `completing-read' does inside `cpp-devdocs-test--lookup'.
`fail' means no prompt is expected; a function is called with the prompt and
the offered candidates, and its value becomes the answer.")

(defun cpp-devdocs-test--symbol-at (position)
  "Return the symbol at POSITION."
  (save-excursion
    (goto-char position)
    (when-let* ((bounds (bounds-of-thing-at-point 'symbol)))
      (buffer-substring-no-properties (car bounds) (cdr bounds)))))

(defun cpp-devdocs-test--completion-item (label)
  "Return a completion item for LABEL in the shape lsp-mode uses."
  (if (and (boundp 'lsp-use-plists) lsp-use-plists)
      (list :label label)
    (let ((item (make-hash-table :test 'equal)))
      (puthash "label" label item)
      item)))

(defun cpp-devdocs-test--completion-list (items)
  "Return a `CompletionList' object holding ITEMS in the shape lsp-mode uses."
  (if (and (boundp 'lsp-use-plists) lsp-use-plists)
      (list :items (vconcat items) :isIncomplete :json-false)
    (let ((list (make-hash-table :test 'equal)))
      (puthash "items" (vconcat items) list)
      (puthash "isIncomplete" :json-false list)
      list)))

(defun cpp-devdocs-test--lsp-stub (table)
  "Return an `lsp-request' stand-in answering from TABLE and the fixtures.
TABLE is an alist keyed by (SYMBOL . TRIMMED-LINE); anything it does not
mention has no hover, as clangd answers for an unfinished member access.
Requests are recorded in `cpp-devdocs-test--requests'."
  (lambda (method params)
    (push (list method params) cpp-devdocs-test--requests)
    (when cpp-devdocs-test--delay (sleep-for cpp-devdocs-test--delay))
    (pcase method
      ("textDocument/symbolInfo" cpp-devdocs-test--symbols)
      ("textDocument/definition"
       (let ((pos (if cpp-devdocs-test--definition
                      (save-excursion
                        (goto-char (point-min))
                        (search-forward cpp-devdocs-test--definition)
                        (match-beginning 0))
                    (plist-get (plist-get params :position) :point))))
         (vector (list :uri "file:///test.cpp" :range (list :start (list :point pos))))))
      ("textDocument/hover"
       (save-excursion
         (goto-char (plist-get (plist-get params :position) :point))
         (let* ((symbol (cpp-devdocs-test--symbol-at (point)))
                (line (string-trim
                       (buffer-substring-no-properties (line-beginning-position)
                                                       (line-end-position)))))
           (when-let* ((text (cdr (assoc (cons symbol line) table))))
             (list :contents (list :value text))))))
      ("textDocument/completion"
       (mapcar #'cpp-devdocs-test--completion-item cpp-devdocs-test--completion))
      (_ nil))))

(defmacro cpp-devdocs-test--lookup (table source search)
  "Run `cpp-devdocs-at-point' in SOURCE after SEARCH with hover TABLE.
Return a plist with `:name' of the article opened, `:error' when the command
reported one, and `:requests' as sent through the stand-in.  A prompt fails
the test."
  (declare (indent 1))
  `(cpp-devdocs-test--with-dataset
     (with-temp-buffer
       (c++-mode)
       (insert ,source)
       (setq-local lsp-mode t)
       (goto-char (point-min))
       (search-forward ,search)
       (goto-char (match-end 0))
       (let ((cpp-devdocs-test--requests nil))
         (save-window-excursion
           (cl-letf (((symbol-function 'lsp-request)
                      (cpp-devdocs-test--lsp-stub ,table))
                     ((symbol-function 'lsp-get)
                      (lambda (from key) (and (consp from) (plist-get from key))))
                     ((symbol-function 'lsp--text-document-position-params)
                      (lambda () (list :textDocument '(:uri "file:///test.cpp")
                                       :position (list :point (point)))))
                     ((symbol-function 'lsp--position-to-point)
                      (lambda (pos) (plist-get pos :point)))
                     ((symbol-function 'completing-read)
                      (lambda (prompt choices &rest _)
                        (if (eq cpp-devdocs-test--prompt 'fail)
                            (ert-fail "unexpected completing-read")
                          (funcall cpp-devdocs-test--prompt prompt choices))))
                     ((symbol-function 'devdocs--render)
                      (lambda (_entry) (generate-new-buffer " *cpp-devdocs-render*")))
                     ((symbol-function 'display-buffer) (lambda (&rest _) nil)))
             (condition-case err
                 (let ((entry (cpp-devdocs-at-point)))
                   (list :name (alist-get 'name entry)
                         :requests cpp-devdocs-test--requests))
               (user-error
                (list :error (error-message-string err)
                      :requests cpp-devdocs-test--requests)))))))))

(defun cpp-devdocs-test--request-points (result)
  "Return the buffer positions RESULT asked clangd about."
  (mapcar (lambda (request)
            (plist-get (plist-get (cadr request) :position) :point))
          (plist-get result :requests)))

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

(ert-deftest cpp-devdocs-test-plain-receiver ()
  "A receiver that is part of a larger expression is not a variable name."
  (with-temp-buffer
    (c++-mode)
    (dolist (case '(("  x." . t)
                    ("  obj.x." . nil)
                    ("  p->x." . nil)
                    ("  ns::x." . nil)
                    ("  a[i]." . nil)
                    ("  f(x)." . nil)
                    ("  (x)." . nil)))
      (erase-buffer)
      (insert (car case))
      (goto-char (point-max))
      (let ((receiver (nth 2 (cpp-devdocs--member-at-point))))
        (should (equal (and receiver (and (cpp-devdocs--plain-receiver-p receiver) t))
                       (cdr case)))))))

;;; Type parsing

(ert-deftest cpp-devdocs-test-parse-type-qualifiers ()
  (let ((type (cpp-devdocs--parse-type "const std::vector<int> &" ".")))
    (should (equal (plist-get type :name) "vector"))
    (should (equal (plist-get type :namespace) "std"))
    (should (plist-get type :qualified))
    (should (equal (plist-get type :raw-head) "vector")))
  (should (equal (plist-get (cpp-devdocs--parse-type "const std::vector<int>" ".") :name)
                 "vector"))
  (should (equal (plist-get (cpp-devdocs--parse-type "volatile int" ".") :name) "int")))

(ert-deftest cpp-devdocs-test-parse-type-namespace ()
  "Only `std' makes a type standard; another namespace is kept by name."
  (let ((type (cpp-devdocs--parse-type "my::vector" ".")))
    (should (equal (plist-get type :name) "vector"))
    (should (equal (plist-get type :namespace) "my"))
    (should-not (plist-get type :qualified)))
  (let ((type (cpp-devdocs--parse-type "vector<int>" ".")))
    (should (equal (plist-get type :name) "vector"))
    (should-not (plist-get type :namespace))
    (should-not (plist-get type :qualified)))
  (should (equal (plist-get (cpp-devdocs--parse-type "std::vector<int>" ".") :namespace)
                 "std")))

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
  (dolist (hover (list cpp-devdocs-test--hover-param-const-ref
                       cpp-devdocs-test--hover-var-const))
    (should (equal (plist-get (cpp-devdocs--hover-type hover ".") :name) "vector")))
  (should (equal (plist-get (cpp-devdocs--hover-type cpp-devdocs-test--hover-param-stack ".")
                            :name)
                 "stack"))
  ;; A variable hover carries a type; a method hover never does.
  (should-not (cpp-devdocs--hover-type cpp-devdocs-test--hover-method "."))
  (should-not (cpp-devdocs--hover-type nil ".")))

(ert-deftest cpp-devdocs-test-hover-owner-method-and-class ()
  (let ((owner (cpp-devdocs--hover-owner cpp-devdocs-test--hover-method)))
    (should (equal (plist-get owner :name) "vector"))
    (should (plist-get owner :qualified)))
  (let ((owner (cpp-devdocs--hover-owner cpp-devdocs-test--hover-method-user)))
    (should (equal (plist-get owner :name) "vector"))
    ;; No `provided by <header>' means a user type.
    (should-not (plist-get owner :qualified)))
  (let ((owner (cpp-devdocs--hover-owner cpp-devdocs-test--hover-class-std)))
    (should (equal (plist-get owner :name) "stack"))
    (should (equal (plist-get owner :namespace) "std"))
    (should (plist-get owner :qualified)))
  (let ((owner (cpp-devdocs--hover-owner cpp-devdocs-test--hover-class-my)))
    (should (equal (plist-get owner :name) "vector"))
    (should (equal (plist-get owner :namespace) "my"))
    (should-not (plist-get owner :qualified)))
  (let ((owner (cpp-devdocs--hover-owner cpp-devdocs-test--hover-struct-user)))
    (should (equal (plist-get owner :name) "vector"))
    (should-not (plist-get owner :namespace))
    (should-not (plist-get owner :qualified)))
  (let ((owner (cpp-devdocs--hover-owner cpp-devdocs-test--hover-alias-q)))
    (should (equal (plist-get owner :name) "stack"))
    (should (plist-get owner :qualified)))
  ;; A method header alone, and `// In <function>', are not containers.
  (should-not (cpp-devdocs--hover-owner "### instance-method `find`"))
  (should-not (cpp-devdocs--hover-owner nil)))

;;; Index

(ert-deftest cpp-devdocs-test-documented-p ()
  "Only type articles count; a function article of the same shape does not."
  (cpp-devdocs-test--with-dataset
    (should (cpp-devdocs--documented-p "stack"))
    (should (cpp-devdocs--documented-p "priority_queue"))
    (should (cpp-devdocs--documented-p "vector"))
    (should-not (cpp-devdocs--documented-p "Thing"))
    (should-not (cpp-devdocs--documented-p "main"))
    ;; `std::sort' is an article, but a function, not a type.
    (should-not (cpp-devdocs--documented-p "sort"))))

(ert-deftest cpp-devdocs-test-entry-and-alias ()
  (cpp-devdocs-test--with-dataset
    (should (equal (alist-get 'name (cpp-devdocs--entry "std::vector::push_back"))
                   "std::vector::push_back"))
    (should (equal (alist-get 'name (cpp-devdocs--entry "std::string::find"))
                   "std::basic_string::find"))
    (should (equal (alist-get 'name (cpp-devdocs--entry "std::string"))
                   "std::basic_string"))
    ;; Rendering needs the document metadata in the entry.
    (should (equal (alist-get 'slug (alist-get 'doc (cpp-devdocs--entry "std::vector")))
                   "cpp"))))

(ert-deftest cpp-devdocs-test-entry-alias-cycle ()
  (cpp-devdocs-test--with-dataset
    (let ((cpp-devdocs-aliases '(("string" . "string"))))
      (should-not (cpp-devdocs--entry "std::string")))))

(ert-deftest cpp-devdocs-test-index-reused ()
  "A warm index is not read again while the dataset files do not change."
  (cpp-devdocs-test--with-dataset
    (let ((reads 0))
      (cl-letf* ((original (symbol-function 'cpp-devdocs--read-data))
                 ((symbol-function 'cpp-devdocs--read-data)
                  (lambda (file) (setq reads (1+ reads)) (funcall original file))))
        (should (cpp-devdocs--documented-p "vector"))
        (should (= reads 2))              ; metadata + index, once
        (should (cpp-devdocs--documented-p "stack"))
        (should (cpp-devdocs--entry "std::vector::push_back"))
        (should (= reads 2))))))

(ert-deftest cpp-devdocs-test-index-reloaded-on-directory-change ()
  (cpp-devdocs-test--with-dataset
    (let ((first cpp-devdocs-data-dir)
          (second (file-name-as-directory (make-temp-file "cpp-devdocs-ds2" t))))
      (unwind-protect
          (progn
            (cpp-devdocs-test--write-dataset second '("std::deque" "std::deque::push_back"))
            (should (cpp-devdocs--documented-p "vector"))
            (let ((cpp-devdocs-data-dir second))
              (should (cpp-devdocs--documented-p "deque"))
              (should-not (cpp-devdocs--documented-p "vector")))
            ;; and back again
            (let ((cpp-devdocs-data-dir first))
              (should (cpp-devdocs--documented-p "vector"))))
        (ignore-errors (delete-directory second t))))))

(ert-deftest cpp-devdocs-test-index-reloaded-on-file-change ()
  "Updating the dataset in place is picked up without restarting Emacs."
  (cpp-devdocs-test--with-dataset
    (should (cpp-devdocs--documented-p "vector"))
    (should-not (cpp-devdocs--documented-p "deque"))
    (cpp-devdocs-test--write-dataset cpp-devdocs-data-dir '("std::deque" "std::deque::push_back"))
    (should (cpp-devdocs--documented-p "deque"))
    (should-not (cpp-devdocs--documented-p "vector"))))

(ert-deftest cpp-devdocs-test-index-survives-missing-dataset ()
  "A missing dataset is reported by name and is not cached as a failure."
  (cpp-devdocs-test--with-dataset
    (let ((cpp-devdocs-data-dir (file-name-as-directory
                                 (make-temp-file "cpp-devdocs-empty" t))))
      (unwind-protect
          (progn
            (should-not (cpp-devdocs--documented-p "vector"))
            (should (string-match-p "No C\\+\\+ DevDocs dataset" cpp-devdocs--index-error))
            ;; Installing the dataset later works without a restart.
            (cpp-devdocs-test--write-dataset cpp-devdocs-data-dir cpp-devdocs-test--entries)
            (should (cpp-devdocs--documented-p "vector"))
            (should-not cpp-devdocs--index-error))
        (ignore-errors (delete-directory cpp-devdocs-data-dir t))))))

(ert-deftest cpp-devdocs-test-index-uses-current-aliases-and-containers ()
  "Settings changed after the index is warm take effect immediately."
  (cpp-devdocs-test--with-dataset
    (should (cpp-devdocs--documented-p "vector"))
    (let ((cpp-devdocs-aliases '(("myvec" . "vector"))))
      (should (cpp-devdocs--documented-p "myvec"))
      (should (cpp-devdocs--entry "std::myvec")))
    (should-not (cpp-devdocs--documented-p "myvec"))
    (let ((cpp-devdocs-containers '()))
      ;; `vector' still has member articles, so it is still a type.
      (should (cpp-devdocs--documented-p "vector")))))

(ert-deftest cpp-devdocs-test-index-incompatible-format ()
  (cpp-devdocs-test--with-dataset
    (with-temp-file (expand-file-name "cpp/metadata" cpp-devdocs-data-dir)
      (prin1 '(99 (name . "C++") (slug . "cpp")) (current-buffer)))
    (should-not (cpp-devdocs--documented-p "vector"))
    (should (string-match-p "format version" cpp-devdocs--index-error))))

;;; Completion scoring

(ert-deftest cpp-devdocs-test-member-scores ()
  (let* ((members (make-hash-table :test 'equal))
         (labels '("push" "pop" "top")))
    (puthash "stack" '("push" "pop" "top") members)
    (puthash "vector" '("push_back" "pop_back" "begin") members)
    (let ((scores (cpp-devdocs--member-scores labels '("stack" "vector") members)))
      (should (equal (car scores) '("stack" . 1.0)))
      (should (equal (cdr (cadr scores)) 0.0)))
    ;; Duplicated members on the article side do not change the score.
    (puthash "heap" '("push" "push" "pop" "top") members)
    (should (equal (cdr (car (cpp-devdocs--member-scores labels '("heap") members))) 1.0))
    ;; Nothing in common, and an empty label list.
    (puthash "other" '("a" "b") members)
    (should (equal (cdr (car (cpp-devdocs--member-scores '("x") '("other") members))) 0.0))
    (should (equal (cdr (car (cpp-devdocs--member-scores nil '("stack") members))) 0.0))))

(ert-deftest cpp-devdocs-test-choose-container ()
  "The threshold and the ambiguity rule are strict, and match the prompt."
  (should-not (cpp-devdocs--choose-container nil))
  (should-not (cpp-devdocs--choose-container '(("vector" . 0.45))))
  (should (equal (cpp-devdocs--choose-container '(("vector" . 0.46))) "vector"))
  (should (equal (cpp-devdocs--choose-container '(("stack" . 0.6) ("vector" . 0.5)))
                 "stack"))
  ;; Closer than 0.05 the choice is ambiguous ...
  (should (eq (cpp-devdocs--choose-container '(("stack" . 0.64) ("priority_queue" . 0.60)))
              'ambiguous))
  ;; ... farther apart it is not.
  (should (equal (cpp-devdocs--choose-container '(("stack" . 0.66) ("priority_queue" . 0.60)))
                 "stack"))
  ;; The offered list uses the same window as the ambiguity test.
  (should (equal (cpp-devdocs--ambiguous-candidates
                  '(("stack" . 0.64) ("priority_queue" . 0.60) ("vector" . 0.1)))
                 '("stack" "priority_queue")))
  (should (equal (cpp-devdocs--ambiguous-candidates
                  '(("stack" . 0.66) ("priority_queue" . 0.60)))
                 '("stack"))))

;;; End-to-end resolution with recorded payloads

(ert-deftest cpp-devdocs-test-param-const-reference ()
  "A1: `const std::vector<int>& x' resolves to vector, not to array."
  (let ((result (cpp-devdocs-test--lookup
                    `((("x" . "void f(const std::vector<int>& x)")
                       . ,cpp-devdocs-test--hover-param-const-ref))
                  "void f(const std::vector<int>& x)\n{\n  x.\n}\n"
                  "x.")))
    (should (equal (plist-get result :name) "std::vector"))))

(ert-deftest cpp-devdocs-test-local-const-variable ()
  "A2: a const local variable resolves by its declaration."
  (let ((result (cpp-devdocs-test--lookup
                    `((("x" . "const std::vector<int> x{};")
                       . ,cpp-devdocs-test--hover-var-const))
                  "void f()\n{\n  const std::vector<int> x{};\n  x.\n}\n"
                  "x.")))
    (should (equal (plist-get result :name) "std::vector"))))

(ert-deftest cpp-devdocs-test-param-stack ()
  "A3: a parameter resolves without asking the user."
  (let ((result (cpp-devdocs-test--lookup
                    `((("x" . "void f(std::stack<int>& x)")
                       . ,cpp-devdocs-test--hover-param-stack))
                  "void f(std::stack<int>& x)\n{\n  x.\n}\n"
                  "x.")))
    (should (equal (plist-get result :name) "std::stack"))))

(ert-deftest cpp-devdocs-test-alias-variable ()
  "A4: a variable declared through an alias resolves via the alias hover."
  (let ((result (cpp-devdocs-test--lookup
                    `((("x" . "Q x;") . ,cpp-devdocs-test--hover-var-aka-stack)
                      (("Q" . "Q x;") . ,cpp-devdocs-test--hover-alias-q))
                  "using Q = std::stack<int>;\nvoid f()\n{\n  Q x;\n  x.\n}\n"
                  "x.")))
    (should (equal (plist-get result :name) "std::stack"))))

(ert-deftest cpp-devdocs-test-alias-vector-variable ()
  "A5: an alias of a vector resolves without asking completion."
  (let ((result (cpp-devdocs-test--lookup
                    `((("x" . "Vec x;") . ,cpp-devdocs-test--hover-var-aka-vector)
                      (("Vec" . "Vec x;") . ,cpp-devdocs-test--hover-alias-vec))
                  "using Vec = std::vector<int>;\nvoid f()\n{\n  Vec x;\n  x.\n}\n"
                  "x.")))
    (should (equal (plist-get result :name) "std::vector"))
    ;; The completion fallback was never asked.
    (should-not (cl-find "textDocument/completion" (plist-get result :requests)
                         :key #'car :test #'equal))))

(ert-deftest cpp-devdocs-test-auto-local ()
  "A6: `auto' resolves at the declaration, without a completion fallback."
  (let ((result (cpp-devdocs-test--lookup
                    `((("x" . "auto x = std::vector<int>{};")
                       . ,cpp-devdocs-test--hover-var-const))
                  "void f()\n{\n  auto x = std::vector<int>{};\n  x.\n}\n"
                  "x.")))
    (should (equal (plist-get result :name) "std::vector"))))

(ert-deftest cpp-devdocs-test-auto-under-using-namespace ()
  "An `auto' initialised with a short standard name is still standard.
clangd writes `Type: vector<int>' with no namespace, and the type name is
spelled after the variable, not before it."
  (let ((result (cpp-devdocs-test--lookup
                    `((("v" . "auto v = vector<int>{};")
                       . ,cpp-devdocs-test--hover-var-auto-vector)
                      (("vector" . "auto v = vector<int>{};")
                       . ,cpp-devdocs-test--hover-class-vector-std))
                  "using namespace std;\nvoid f()\n{\n  auto v = vector<int>{};\n  v.\n}\n"
                  "v.")))
    (should (equal (plist-get result :name) "std::vector"))))

(ert-deftest cpp-devdocs-test-foreign-namespace-is-not-std ()
  "`my::vector' is not `std::vector', however documented the name is."
  (let ((result (cpp-devdocs-test--lookup
                    `((("x" . "my::vector x;") . ,cpp-devdocs-test--hover-var-my-vector)
                      (("vector" . "my::vector x;") . ,cpp-devdocs-test--hover-class-my))
                  "namespace my { struct vector { void emit(); }; }\nvoid f()\n{\n  my::vector x;\n  x.\n}\n"
                  "x.")))
    (should (string-match-p "not a standard library type" (plist-get result :error)))
    (should-not (plist-get result :name))))

(ert-deftest cpp-devdocs-test-field-receiver-type ()
  "`obj.x.' resolves to the field's type, not to a local variable of that name."
  (let ((result (cpp-devdocs-test--lookup
                    `((("x" . "std::vector<int> x;") . ,cpp-devdocs-test--hover-var-const)
                      (("obj" . "S obj;") . ,cpp-devdocs-test--hover-var-s)
                      (("x" . "struct S { std::stack<int> x; };")
                       . ,cpp-devdocs-test--hover-field-stack))
                  "struct S { std::stack<int> x; };\nvoid f()\n{\n  std::vector<int> x;\n  S obj;\n  obj.x.\n}\n"
                  "obj.x.")))
    (should (equal (plist-get result :name) "std::stack"))
    ;; The local `x' is never asked about.
    (should-not (equal (plist-get result :name) "std::vector"))))

(ert-deftest cpp-devdocs-test-field-receiver-without-class-definition ()
  "A field of a class defined elsewhere is not guessed from a local variable."
  (let ((result (cpp-devdocs-test--lookup
                    `((("x" . "std::vector<int> x;") . ,cpp-devdocs-test--hover-var-const)
                      (("obj" . "S obj;") . ,cpp-devdocs-test--hover-var-s))
                  "void f()\n{\n  std::vector<int> x;\n  S obj;\n  obj.x.\n}\n"
                  "obj.x.")))
    (should-not (plist-get result :name))
    (should (string-match-p "no documented standard type" (or (plist-get result :error) "")))))

(ert-deftest cpp-devdocs-test-unfinished-class-definition ()
  "An unfinished class definition ends the search instead of spinning."
  (with-temp-buffer
    (c++-mode)
    (insert "struct S { std::stack<int> x;\n")
    (should-not (cpp-devdocs--class-body "S" nil))))

(ert-deftest cpp-devdocs-test-class-definition-needs-one-candidate ()
  "Two `struct S' definitions and an unqualified `S' resolve to nothing."
  (let ((result (cpp-devdocs-test--lookup
                    `((("obj" . "S obj;") . ,cpp-devdocs-test--hover-var-s)
                      (("x" . "namespace a { struct S { std::vector<int> x; }; }")
                       . ,cpp-devdocs-test--hover-field-vector)
                      (("x" . "namespace b { struct S { std::stack<int> x; }; }")
                       . ,cpp-devdocs-test--hover-field-stack))
                  "namespace a { struct S { std::vector<int> x; }; }\nnamespace b { struct S { std::stack<int> x; }; }\nvoid f()\n{\n  S obj;\n  obj.x.\n}\n"
                  "obj.x.")))
    (should-not (plist-get result :name))
    (should (string-match-p "no documented standard type" (or (plist-get result :error) "")))))

(ert-deftest cpp-devdocs-test-class-namespace-disambiguates ()
  "`b::S obj; obj.x.' takes the field of `b::S', not of `a::S'."
  (let ((result (cpp-devdocs-test--lookup
                    `((("obj" . "b::S obj;") . ,cpp-devdocs-test--hover-var-b-s)
                      (("x" . "namespace a { struct S { std::vector<int> x; }; }")
                       . ,cpp-devdocs-test--hover-field-vector)
                      (("x" . "namespace b { struct S { std::stack<int> x; }; }")
                       . ,cpp-devdocs-test--hover-field-stack))
                  "namespace a { struct S { std::vector<int> x; }; }\nnamespace b { struct S { std::stack<int> x; }; }\nvoid f()\n{\n  b::S obj;\n  obj.x.\n}\n"
                  "obj.x.")))
    (should (equal (plist-get result :name) "std::stack"))))

(ert-deftest cpp-devdocs-test-unqualified-class-in-enclosing-namespace ()
  "An unqualified `S' inside `namespace b' means `b::S', not the global `S'."
  (let ((result (cpp-devdocs-test--lookup
                    `((("obj" . "S obj;") . ,cpp-devdocs-test--hover-var-s)
                      (("x" . "struct S { std::stack<int> x; };")
                       . ,cpp-devdocs-test--hover-field-stack)
                      (("x" . "struct S { std::vector<int> x; };")
                       . ,cpp-devdocs-test--hover-field-vector))
                  (concat "struct S { std::vector<int> x; };\n"
                          "namespace b {\n"
                          "struct S { std::stack<int> x; };\n"
                          "void f()\n{\n  S obj;\n  obj.x.\n}\n}\n")
                  "obj.x.")))
    (should (equal (plist-get result :name) "std::stack"))))

(ert-deftest cpp-devdocs-test-using-declaration-leaves-class-unknown ()
  "`using b::S;' makes an unqualified `S' uncertain, so the class is not guessed."
  (let ((result (cpp-devdocs-test--lookup
                    `((("obj" . "S obj;") . ,cpp-devdocs-test--hover-var-s)
                      (("x" . "struct S { std::stack<int> x; };")
                       . ,cpp-devdocs-test--hover-field-stack)
                      (("x" . "struct S { std::vector<int> x; };")
                       . ,cpp-devdocs-test--hover-field-vector))
                  (concat "namespace b {\n"
                          "struct S { std::stack<int> x; };\n"
                          "}\n"
                          "struct S { std::vector<int> x; };\n"
                          "using b::S;\n"
                          "void f()\n{\n  S obj;\n  obj.x.\n}\n")
                  "obj.x.")))
    (should-not (plist-get result :name))
    (should (string-match-p "no documented standard type"
                            (or (plist-get result :error) "")))))

(ert-deftest cpp-devdocs-test-nested-field-scope ()
  "`b::Outer obj; obj.inner.x.' follows `Inner' as declared inside `b::Outer'."
  (let ((result (cpp-devdocs-test--lookup
                    `((("obj" . "b::Outer obj;") . ,cpp-devdocs-test--hover-var-b-outer)
                      (("inner" . "struct Outer { struct Inner { std::stack<int> x; }; Inner inner; };")
                       . ,cpp-devdocs-test--hover-field-inner)
                      (("inner" . "struct Outer { struct Inner { std::vector<int> x; }; Inner inner; };")
                       . ,cpp-devdocs-test--hover-field-inner)
                      (("x" . "struct Outer { struct Inner { std::stack<int> x; }; Inner inner; };")
                       . ,cpp-devdocs-test--hover-field-stack)
                      (("x" . "struct Outer { struct Inner { std::vector<int> x; }; Inner inner; };")
                       . ,cpp-devdocs-test--hover-field-vector))
                  (concat "namespace a {\n"
                          "struct Outer { struct Inner { std::vector<int> x; }; Inner inner; };\n"
                          "}\n"
                          "namespace b {\n"
                          "struct Outer { struct Inner { std::stack<int> x; }; Inner inner; };\n"
                          "}\n"
                          "void f()\n{\n  b::Outer obj;\n  obj.inner.x.\n}\n")
                  "obj.inner.x.")))
    (should (equal (plist-get result :name) "std::stack"))))

(ert-deftest cpp-devdocs-test-reopened-namespace-is-not-guessed ()
  "A `namespace b' reopened around the use holds the class C++ would find.
The global `struct S' is not that class, so nothing is opened in its place,
and the member completions clangd would offer are not guessed from either."
  (skip-unless (require 'lsp-mode nil t))
  (let ((cpp-devdocs-test--completion
         '("at" "back" "begin" "data" "empty" "end" "fill" "front" "size" "swap")))
    (let ((result (cpp-devdocs-test--lookup
                      `((("obj" . "S obj;") . ,cpp-devdocs-test--hover-var-s)
                        (("x" . "struct S { std::stack<int> x; };")
                         . ,cpp-devdocs-test--hover-field-stack)
                        (("x" . "struct S { std::vector<int> x; };")
                         . ,cpp-devdocs-test--hover-field-vector))
                    (concat "struct S { std::vector<int> x; };\n"
                            "namespace b {\n"
                            "struct S { std::stack<int> x; };\n"
                            "}\n"
                            "namespace c { int z; }\n"
                            "namespace b {\n"
                            "void f()\n{\n  S obj;\n  obj.x.\n}\n}\n")
                    "obj.x.")))
      (should-not (plist-get result :name))
      (should (string-match-p "no documented standard type"
                              (or (plist-get result :error) "")))
      (should-not (cl-find "textDocument/completion" (plist-get result :requests)
                           :key #'car :test #'equal)))))

(ert-deftest cpp-devdocs-test-class-lookup-tells-ambiguous-from-unknown ()
  "`cpp-devdocs--class-body' separates `ambiguous' from nothing found."
  (with-temp-buffer
    (c++-mode)
    (insert (concat "namespace b {\n"
                    "struct S { std::stack<int> x; };\n"
                    "struct S { std::vector<int> x; };\n"
                    "void g() { S obj; }\n"
                    "}\n"
                    "namespace c {\n"
                    "struct T { int y; };\n"
                    "}\n"))
    ;; Defined once and in scope: the body is returned.
    (goto-char (point-min))
    (search-forward "int y")
    (let ((in-c (point)))
      (should (consp (cpp-devdocs--class-body "T" nil in-c))))
    ;; No definition of `U' here at all: no information, not ambiguity.
    (should-not (cpp-devdocs--class-body "U" nil (point-min)))
    ;; Two definitions of `S' visible from `g': neither a qualified nor an
    ;; unqualified name can tell which one is meant.
    (goto-char (point-min))
    (search-forward "S obj")
    (let ((in-b (match-beginning 0)))
      (should (eq 'ambiguous (cpp-devdocs--class-body "S" nil in-b)))
      (should (eq 'ambiguous (cpp-devdocs--class-body "S" "b" in-b))))))

(ert-deftest cpp-devdocs-test-using-declaration-in-function ()
  "A `using b::S;' inside the function makes an unqualified `S' that class.
Unlike a namespace-scope declaration it hides the global `struct S' instead
of conflicting with it, so the code is valid and the field is `b::S's."
  (let ((result (cpp-devdocs-test--lookup
                    `((("obj" . "S obj;") . ,cpp-devdocs-test--hover-var-s)
                      (("x" . "struct S { std::stack<int> x; };")
                       . ,cpp-devdocs-test--hover-field-stack)
                      (("x" . "struct S { std::vector<int> x; };")
                       . ,cpp-devdocs-test--hover-field-vector))
                  (concat "struct S { std::vector<int> x; };\n"
                          "namespace b {\n"
                          "struct S { std::stack<int> x; };\n"
                          "}\n"
                          "void f()\n{\n  using b::S;\n  S obj;\n  obj.x.\n}\n")
                  "obj.x.")))
    (should (equal (plist-get result :name) "std::stack"))))

(ert-deftest cpp-devdocs-test-using-in-comment-does-not-count ()
  "A `using b::S;' inside a comment or a string is not a declaration."
  (let ((result (cpp-devdocs-test--lookup
                    `((("obj" . "S obj;") . ,cpp-devdocs-test--hover-var-s)
                      (("x" . "struct S { std::stack<int> x; };")
                       . ,cpp-devdocs-test--hover-field-stack)
                      (("x" . "struct S { std::vector<int> x; };")
                       . ,cpp-devdocs-test--hover-field-vector))
                  (concat "struct S { std::stack<int> x; };\n"
                          "namespace b {\n"
                          "struct S { std::vector<int> x; };\n"
                          "}\n"
                          "void f()\n{\n"
                          "  // using b::S;\n"
                          "  const char *s = \"using b::S;\";\n"
                          "  S obj;\n  obj.x.\n}\n")
                  "obj.x.")))
    (should (equal (plist-get result :name) "std::stack"))))

(ert-deftest cpp-devdocs-test-using-after-declaration-does-not-count ()
  "A `using' written after the declaration cannot name its class."
  (let ((result (cpp-devdocs-test--lookup
                    `((("obj" . "S obj;") . ,cpp-devdocs-test--hover-var-s)
                      (("x" . "struct S { std::stack<int> x; };")
                       . ,cpp-devdocs-test--hover-field-stack)
                      (("x" . "struct S { std::vector<int> x; };")
                       . ,cpp-devdocs-test--hover-field-vector))
                  (concat "struct S { std::stack<int> x; };\n"
                          "namespace b {\n"
                          "struct S { std::vector<int> x; };\n"
                          "}\n"
                          "void f()\n{\n  S obj;\n  obj.x.\n  using b::S;\n}\n")
                  "obj.x.")))
    (should (equal (plist-get result :name) "std::stack"))))

(ert-deftest cpp-devdocs-test-pointer-chain ()
  "`p->x.' resolves the field through the arrow, pointer included."
  (let ((result (cpp-devdocs-test--lookup
                    `((("p" . "S* p;") . ,cpp-devdocs-test--hover-var-s-pointer)
                      (("x" . "struct S { std::stack<int> x; };")
                       . ,cpp-devdocs-test--hover-field-stack))
                  "struct S { std::stack<int> x; };\nvoid f()\n{\n  S* p;\n  p->x.\n}\n"
                  "p->x.")))
    (should (equal (plist-get result :name) "std::stack"))))

(ert-deftest cpp-devdocs-test-budget-exhausted-while-confirming ()
  "Running out of requests while confirming a type reports the budget."
  (let ((cpp-devdocs-max-requests 2))
    (let ((result (cpp-devdocs-test--lookup
                      `((("v" . "auto v = vector<int>{};") . ,cpp-devdocs-test--hover-var-auto-vector)
                        (("vector" . "auto v = vector<int>{};") . ,cpp-devdocs-test--hover-class-vector-std))
                    "using namespace std;\nvoid f()\n{\n  auto v = vector<int>{};\n  v.\n}\n"
                    "v.")))
      (should (string-match-p "Gave up" (or (plist-get result :error) "")))
      (should-not (string-match-p "not a standard library type"
                                  (or (plist-get result :error) ""))))))

(ert-deftest cpp-devdocs-test-shadowed-closed-block ()
  "B1: a declaration from a closed sibling block is not used."
  (let ((result (cpp-devdocs-test--lookup
                    `((("x" . "std::vector<int> x;")
                       . ,cpp-devdocs-test--hover-var-const))
                  "void f()\n{\n  std::vector<int> x;\n  {\n    std::stack<int> x;\n  }\n  x.\n}\n"
                  "x.")))
    (should (equal (plist-get result :name) "std::vector"))))

(ert-deftest cpp-devdocs-test-shadowed-unknown-type ()
  "B2: the nearest visible declaration wins, even without an article."
  (let ((result (cpp-devdocs-test--lookup
                    `((("x" . "std::vector<int> x;") . ,cpp-devdocs-test--hover-var-const)
                      (("x" . "Thing x;") . ,cpp-devdocs-test--hover-var-thing))
                  "struct Thing { int field; };\nvoid f()\n{\n  std::vector<int> x;\n  {\n    Thing x;\n    x.\n  }\n}\n"
                  "x.")))
    (should (string-match-p "Thing" (plist-get result :error)))
    (should-not (plist-get result :name))))

(ert-deftest cpp-devdocs-test-user-type-named-like-std ()
  "B3: a user type that shares a standard name is not a standard type."
  (let ((result (cpp-devdocs-test--lookup
                    `((("x" . "vector x;") . ,cpp-devdocs-test--hover-var-user-vector)
                      (("vector" . "vector x;") . ,cpp-devdocs-test--hover-struct-user))
                  "struct vector { void emit(); };\nvoid f()\n{\n  vector x;\n  x.\n}\n"
                  "x.")))
    (should (string-match-p "not a standard library type" (plist-get result :error)))
    (should-not (plist-get result :name))))

(ert-deftest cpp-devdocs-test-user-method-named-like-std ()
  "B3: a method of a user type named like a standard one is not ours."
  (let ((result (cpp-devdocs-test--lookup
                    `((("emit" . "x.emit();") . ,cpp-devdocs-test--hover-method-user))
                  "struct vector { void emit(); };\nvoid f()\n{\n  vector x;\n  x.emit();\n}\n"
                  "x.emit")))
    (should (string-match-p "not a standard library type" (plist-get result :error)))))

(ert-deftest cpp-devdocs-test-std-method-still-works ()
  "A std method keeps working through `provided by <header>'."
  (let ((result (cpp-devdocs-test--lookup
                    `((("push_back" . "v.push_back(1);") . ,cpp-devdocs-test--hover-method))
                  "void f()\n{\n  std::vector<int> v;\n  v.push_back(1);\n}\n"
                  "push_back")))
    (should (equal (plist-get result :name) "std::vector::push_back"))))

(ert-deftest cpp-devdocs-test-method-without-provider ()
  "Use the receiver when clangd omits the header and namespace."
  (let ((result (cpp-devdocs-test--lookup
                 '((("push_back" . "v.push_back(1);")
                    . "### instance-method `push_back`\n// In vector<int>\n")
                   (("v" . "v.push_back(1);")
                    . "### variable `v`\nType: `std::vector<int>`\n"))
                 "void f(){
  std::vector<int> v;
  v.push_back(1);
}"
                 "push_back")))
    (should (equal (plist-get result :name) "std::vector::push_back"))))

(ert-deftest cpp-devdocs-test-priority-queue-using-namespace ()
  "Only the type at the declaration identifies the standard namespace."
  (let* ((cpp-devdocs-test--definition "bheap;")
         (var "### variable `bheap`\nType: `priority_queue<int>`\n")
         (result (cpp-devdocs-test--lookup
                  `((("empty" . "bheap.empty()")
                     . "### instance-method `empty`\n// In priority_queue<int, vector<int>, less<int>>\n")
                    (("bheap" . "bheap.empty()") . ,var)
                    (("bheap" . "bheap.push(1);") . ,var)
                    (("bheap" . "priority_queue<int> bheap;") . ,var)
                    (("priority_queue" . "priority_queue<int> bheap;")
                     . "### class `priority_queue<int>`\n// In namespace std\n"))
                  "using namespace std;\nint main() {\n  priority_queue<int> bheap;\n  bheap.push(1);\n  bheap.empty()\n}"
                  "bheap.emp")))
    (should (equal (plist-get result :name) "std::priority_queue::empty"))))

;;; Request economy

(ert-deftest cpp-devdocs-test-symbol-owner-takes-precedence ()
  "A local vector and std::vector can have indistinguishable method hovers."
  (dolist (scope '("std::vector::" "vector::" "my::vector::"))
    (let* ((cpp-devdocs-test--symbols (vector (list :name "empty" :containerName scope)))
           (result (cpp-devdocs-test--lookup
                    '((("empty" . "v.empty();") .
                       "### instance-method `empty`\n// In vector\n"))
                    "void f() {\n  v.empty();\n}" "v.emp")))
      (if (equal scope "std::vector::")
          (should (equal (plist-get result :name) "std::vector::empty"))
        (should (string-match-p "not a standard library type" (plist-get result :error))))
      (should (equal (mapcar #'car (reverse (plist-get result :requests)))
                     '("textDocument/hover" "textDocument/symbolInfo"))))))

(ert-deftest cpp-devdocs-test-local-target ()
  "Reject external and ambiguous locations.  Accept a local LocationLink."
  (with-temp-buffer
    (let* ((here '(:uri "file:///test.cpp" :range (:start (:point 1))))
           (away '(:uri "file:///header.h" :range (:start (:point 1))))
           (link '(:targetUri "file:///test.cpp" :targetSelectionRange (:start (:point 1))))
           (reply nil))
      (cl-letf (((symbol-function 'cpp-devdocs--request) (lambda (&rest _) reply))
                ((symbol-function 'lsp--text-document-position-params)
                 (lambda () '(:textDocument (:uri "file:///test.cpp"))))
                ((symbol-function 'lsp-get) #'plist-get)
                ((symbol-function 'lsp--position-to-point)
                 (lambda (pos) (plist-get pos :point))))
        (dolist (value (list nil [] away (vector away) (vector here away)))
          (setq reply value)
          (should-not (cpp-devdocs--local-target "textDocument/definition" 1)))
        (dolist (value (list here (vector here) (list here) (vector link)))
          (setq reply value)
          (should (= 1 (cpp-devdocs--local-target "textDocument/definition" 1))))))))

(ert-deftest cpp-devdocs-test-one-hover-per-position ()
  "D1: a successful declaration hover is asked once, not twice."
  (let* ((result (cpp-devdocs-test--lookup
                     `((("x" . "const std::vector<int> x{};")
                        . ,cpp-devdocs-test--hover-var-const))
                   "void f()\n{\n  const std::vector<int> x{};\n  x.\n}\n"
                   "x."))
         (points (cpp-devdocs-test--request-points result)))
    (should (equal (plist-get result :name) "std::vector"))
    (should points)
    (should (= (length points) (length (delete-dups (copy-sequence points)))))))

(ert-deftest cpp-devdocs-test-request-limit ()
  "A hundred empty answers stop at the request limit."
  (let* ((lines (mapconcat (lambda (_n) "  x;") (number-sequence 1 100) "\n"))
         (source (format "void f()\n{\n%s\n  x.\n}\n" lines))
         (result (cpp-devdocs-test--lookup nil source "x.")))
    (should (<= (length (plist-get result :requests)) cpp-devdocs-max-requests))
    (should (string-match-p "gave up\\|no documented" (or (plist-get result :error) "")))))

(ert-deftest cpp-devdocs-test-time-budget ()
  "The command stops asking once its time budget is spent."
  (let ((cpp-devdocs-time-budget 0.05)
        (cpp-devdocs-test--delay 0.02)
        (lines (mapconcat (lambda (_n) "  x;") (number-sequence 1 100) "\n")))
    (let ((result (cpp-devdocs-test--lookup nil (format "void f()\n{\n%s\n  x.\n}\n" lines) "x.")))
      (should (< (length (plist-get result :requests)) 10))
      (should (string-match-p "gave up" (or (plist-get result :error) ""))))))

;;; Completion fallback

(ert-deftest cpp-devdocs-test-request-timeout ()
  "The wait is bounded by the command's deadline and the server timeout."
  (skip-unless (require 'lsp-mode nil t))
  (let ((cpp-devdocs--deadline (+ (float-time) 0.5)))
    (let ((lsp-response-timeout nil))
      (should (<= 0.3 (cpp-devdocs--request-timeout) 0.6)))
    (let ((lsp-response-timeout 5))
      (should (<= 0.3 (cpp-devdocs--request-timeout) 0.6)))
    ;; A shorter server timeout is left to lsp-mode itself.
    (let ((lsp-response-timeout 0.1))
      (should-not (cpp-devdocs--request-timeout))))
  ;; Without a deadline there is nothing to bound.
  (let ((cpp-devdocs--deadline nil)
        (lsp-response-timeout nil))
    (should-not (cpp-devdocs--request-timeout))))

(ert-deftest cpp-devdocs-test-time-budget-bounds-a-blocking-request ()
  "A request that does not answer cannot hold the command past its budget,
even when `lsp-response-timeout' tells lsp-mode to wait for ever."
  (skip-unless (require 'lsp-mode nil t))
  (let ((lsp-response-timeout nil)
        (cpp-devdocs-time-budget 0.15)
        (cpp-devdocs-test--delay 1.5)
        (started (float-time)))
    (let ((result (cpp-devdocs-test--lookup nil "void f()\n{\n  x.\n}\n" "x.")))
      (should (< (- (float-time) started) 1.0))
      (should (string-match-p "Gave up" (or (plist-get result :error) "")))
      ;; The user's setting is untouched.
      (should (null lsp-response-timeout)))))

(ert-deftest cpp-devdocs-test-timed-out-request-returns-nothing ()
  "A request the budget cuts returns nil and marks the budget as spent.
`lsp-request' and `lsp-get' are the real ones here: only the asynchronous
send is replaced by one that never calls back, as an unresponsive server
would, so the value the timeout handler produces is what `lsp-get' sees."
  (skip-unless (require 'lsp-mode nil t))
  (let ((lsp-response-timeout nil)
        (cpp-devdocs--request-limit nil)
        (cpp-devdocs--request-count 0)
        (cpp-devdocs--deadline (+ (float-time) 0.2))
        (cpp-devdocs--budget-exceeded nil)
        (cpp-devdocs--lsp-error nil)
        (started (float-time)))
    (cl-letf (((symbol-function 'lsp-request-async) (lambda (&rest _) nil)))
      (should (null (cpp-devdocs--request "textDocument/hover" nil)))
      (should (eq cpp-devdocs--budget-exceeded t))
      (should (null cpp-devdocs--lsp-error))
      (should (< (- (float-time) started) 1.0)))))

(ert-deftest cpp-devdocs-test-unanswered-request-reports-gave-up ()
  "An unanswered server costs the budget: the command gives up and says so.
The value a cut-short request returns must not reach `lsp-get', which
rejects anything but a hash table."
  (skip-unless (require 'lsp-mode nil t))
  (cpp-devdocs-test--with-dataset
    (with-temp-buffer
      (c++-mode)
      (insert "void f()\n{\n  std::vector<int> v;\n  v.\n}\n")
      (setq-local lsp-mode t)
      (goto-char (point-max))
      (let ((lsp-response-timeout nil)
            (cpp-devdocs-time-budget 0.2)
            (started (float-time))
            (outcome nil))
        (save-window-excursion
          (cl-letf (((symbol-function 'lsp-request-async) (lambda (&rest _) nil))
                    ((symbol-function 'lsp--text-document-position-params)
                     (lambda () (list :position (list :point (point)))))
                    ((symbol-function 'completing-read)
                     (lambda (&rest _) (ert-fail "unexpected completing-read")))
                    ((symbol-function 'devdocs--render)
                     (lambda (_entry) (generate-new-buffer " *cpp-devdocs-render*")))
                    ((symbol-function 'display-buffer) (lambda (&rest _) nil)))
            (setq outcome
                  (condition-case err
                      (progn (cpp-devdocs-at-point) :opened)
                    (user-error (error-message-string err))
                    (error (format "unexpected: %S" err))))))
        (should (string-match-p "Gave up" (format "%s" outcome)))
        (should (< (- (float-time) started) 1.0))
        (should (null lsp-response-timeout))))))

(ert-deftest cpp-devdocs-test-completion-empty-labels ()
  (skip-unless (require 'lsp-mode nil t))
  (cpp-devdocs-test--with-dataset
    (with-temp-buffer
      (c++-mode)
      (insert "x.")
      (goto-char (point-max))
      (cl-letf (((symbol-function 'lsp--text-document-position-params) (lambda () nil))
                ((symbol-function 'cpp-devdocs--request) (lambda (&rest _) nil)))
        (should-not (cpp-devdocs--container-from-completion))))))

(ert-deftest cpp-devdocs-test-completion-tie-asks ()
  (skip-unless (require 'lsp-mode nil t))
  (cpp-devdocs-test--with-dataset
    (with-temp-buffer
      (c++-mode)
      (insert "x.")
      (goto-char (point-max))
      (let ((asked nil)
            (cpp-devdocs-test--completion
             '("push" "pop" "top" "empty" "size" "swap" "emplace")))
        (cl-letf (((symbol-function 'lsp--text-document-position-params) (lambda () nil))
                  ((symbol-function 'lsp-request)
                   (lambda (&rest _)
                     (mapcar #'cpp-devdocs-test--completion-item
                             cpp-devdocs-test--completion)))
                  ((symbol-function 'lsp-get)
                   (lambda (from key) (and (consp from) (plist-get from key))))
                  ((symbol-function 'completing-read)
                   (lambda (_prompt choices &rest _)
                     (setq asked choices)
                     (car choices))))
          (let ((container (cpp-devdocs--container-from-completion)))
            (should asked)
            (should (member container '("stack" "priority_queue")))))))))

(ert-deftest cpp-devdocs-test-alias-candidates-offered-once ()
  "A type and its alias are one article, so the prompt offers them once."
  (let* ((dir (file-name-as-directory (make-temp-file "cpp-devdocs-ds3" t)))
         (cpp-devdocs-data-dir dir)
         (cpp-devdocs--index nil)
         (cpp-devdocs--index-error nil)
         (cpp-devdocs-containers '("string_view" "basic_string_view" "vector")))
    (unwind-protect
        (progn
          (cpp-devdocs-test--write-dataset
           dir '("std::basic_string_view" "std::basic_string_view::substr"
                 "std::vector" "std::vector::size"))
          (let* ((members (plist-get (cpp-devdocs--index) :members))
                 (scores (cpp-devdocs--member-scores '("substr" "size")
                                                     cpp-devdocs-containers members)))
            ;; The alias scores with the members of its article ...
            (should (equal (cdr (assoc "string_view" scores))
                           (cdr (assoc "basic_string_view" scores))))
            ;; ... which makes the choice ambiguous ...
            (should (eq (cpp-devdocs--choose-container scores) 'ambiguous))
            ;; ... and the offered list names the article once.
            (should (= 1 (length (cpp-devdocs--ambiguous-candidates scores))))))
      (ignore-errors (delete-directory dir t)))))

(ert-deftest cpp-devdocs-test-completion-cancel-opens-nothing ()
  "Cancelling the prompt must not open an article."
  (skip-unless (require 'lsp-mode nil t))
  (let ((cpp-devdocs-test--prompt (lambda (&rest _) nil))
        (cpp-devdocs-test--completion '("push" "pop" "top" "empty" "size" "swap" "emplace")))
    (let ((result (cpp-devdocs-test--lookup nil "void f()\n{\n  x.\n}\n" "x.")))
      (should-not (plist-get result :name))
      (should (string-match-p "no documented" (or (plist-get result :error) ""))))))

(ert-deftest cpp-devdocs-test-completion-array-form ()
  "A completion response as a plain array is read as well."
  (skip-unless (require 'lsp-mode nil t))
  (cpp-devdocs-test--with-dataset
    (with-temp-buffer
      (c++-mode)
      (insert "x.")
      (goto-char (point-max))
      (let ((cpp-devdocs-test--completion '("push_back" "empty" "size")))
        (cl-letf (((symbol-function 'lsp--text-document-position-params) (lambda () nil))
                  ((symbol-function 'lsp-request)
                   (lambda (&rest _)
                     (vconcat (mapcar #'cpp-devdocs-test--completion-item
                                      cpp-devdocs-test--completion))))
                  ((symbol-function 'lsp-get)
                   (lambda (from key) (and (consp from) (plist-get from key)))))
          (should (equal (cpp-devdocs--container-from-completion) "vector")))))))

(ert-deftest cpp-devdocs-test-completion-list-form ()
  "A `CompletionList' object is read as well."
  (skip-unless (require 'lsp-mode nil t))
  (cpp-devdocs-test--with-dataset
    (with-temp-buffer
      (c++-mode)
      (insert "x.")
      (goto-char (point-max))
      (let ((cpp-devdocs-test--completion '("push_back" "empty" "size")))
        (cl-letf (((symbol-function 'lsp--text-document-position-params) (lambda () nil))
                  ((symbol-function 'lsp-request)
                   (lambda (&rest _)
                     (cpp-devdocs-test--completion-list
                      (mapcar #'cpp-devdocs-test--completion-item
                              cpp-devdocs-test--completion))))
                  ((symbol-function 'lsp-get)
                   (lambda (from key) (and (consp from) (plist-get from key)))))
          (should (equal (cpp-devdocs--container-from-completion) "vector")))))))

;;; Setup and diagnostics

(ert-deftest cpp-devdocs-test-hover-extracts-text ()
  "The hover text is read from both shapes of a `MarkupContent' answer."
  (cpp-devdocs-test--with-dataset
    (with-temp-buffer
      (insert "x")
      (cl-letf (((symbol-function 'lsp--text-document-position-params) (lambda () nil))
                ((symbol-function 'lsp-get)
                 (lambda (from key) (and (listp from) (plist-get from key)))))
        (cl-letf (((symbol-function 'cpp-devdocs--request)
                   (lambda (&rest _) '(:contents (:value "### variable `x`")))))
          (let ((cpp-devdocs--hover-cache nil))
            (should (equal (cpp-devdocs--hover (point-min)) "### variable `x`"))))
        (cl-letf (((symbol-function 'cpp-devdocs--request)
                   (lambda (&rest _) '(:contents "plain text"))))
          (let ((cpp-devdocs--hover-cache nil))
            (should (equal (cpp-devdocs--hover (point-min)) "plain text"))))
        (cl-letf (((symbol-function 'cpp-devdocs--request) (lambda (&rest _) nil)))
          (let ((cpp-devdocs--hover-cache nil))
            (should-not (cpp-devdocs--hover (point-min)))))))))

(ert-deftest cpp-devdocs-test-setup-warns-and-keeps-hooks ()
  "C1: a missing dataset warns, and both hooks are installed anyway."
  (let ((warnings nil)
        (old-mode c++-mode-hook)
        (old-ts (bound-and-true-p c++-ts-mode-hook))
        (cpp-devdocs-data-dir (file-name-as-directory (make-temp-file "cpp-devdocs-empty" t))))
    (unwind-protect
        (progn
          (setq c++-mode-hook nil
                c++-ts-mode-hook nil)
          (cl-letf (((symbol-function 'display-warning)
                     (lambda (_type message &optional level)
                       (push (cons level message) warnings))))
            (cpp-devdocs-setup)
            (should (memq #'cpp-devdocs--setup-buffer c++-mode-hook))
            (should (memq #'cpp-devdocs--setup-buffer c++-ts-mode-hook))
            (should (cl-find-if (lambda (w) (string-match-p "devdocs-install" (cdr w)))
                                warnings))
            (cpp-devdocs-setup)
            (should (= 1 (cl-count #'cpp-devdocs--setup-buffer c++-mode-hook)))))
      (setq c++-mode-hook old-mode
            c++-ts-mode-hook old-ts)
      (ignore-errors (delete-directory cpp-devdocs-data-dir t)))))

(ert-deftest cpp-devdocs-test-command-without-dataset ()
  "C1: without a dataset the command fails before asking clangd."
  (let ((cpp-devdocs-data-dir (file-name-as-directory (make-temp-file "cpp-devdocs-empty" t))))
    (unwind-protect
        (progn
          (cpp-devdocs--documented-p "vector")
          (with-temp-buffer
            (c++-mode)
            (setq-local lsp-mode t)
            (cl-letf (((symbol-function 'lsp-request)
                       (lambda (&rest _) (ert-fail "LSP must not be queried"))))
              (should-error (cpp-devdocs-at-point) :type 'user-error))))
      (ignore-errors (delete-directory cpp-devdocs-data-dir t)))))

(provide 'cpp-devdocs-test)

;;; cpp-devdocs-test.el ends here
