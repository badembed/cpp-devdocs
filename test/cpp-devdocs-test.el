;;; cpp-devdocs-test.el --- tests for cpp-devdocs -*- lexical-binding: t; -*-

;;; Commentary:

;; Unit tests for the pure helpers.  Tests that read the DevDocs index are
;; skipped when the C++ dataset is not installed.

;;; Code:

(require 'ert)
(require 'cpp-devdocs)

;; Recorded clangd 21 hover payloads.
(defconst cpp-devdocs-test--hover-method
  "### instance-method `push_back`  \nprovided by `<vector>`  \n\n---\n→ `void`  \nParameters:  \n- `value_type && __x (aka int &&)`\n\n---\n```cpp\n// In vector<int>\npublic: constexpr void push_back(value_type &&__x)\n```")
(defconst cpp-devdocs-test--hover-variable
  "### variable `v`  \n\n---\nType: `std::vector<int>`  \n\n---\n```cpp\n// In main\nstd::vector<int> v\n```")
(defconst cpp-devdocs-test--hover-string-method
  "### instance-method `find`  \nprovided by `<string>`  \n\n---\n→ `size_type (aka unsigned long)`  \n\n---\n```cpp\n// In string\npublic: constexpr size_type find(const value_type *__s, size_type __pos = 0) const noexcept\n```")
(defconst cpp-devdocs-test--hover-class
  "### class `stack<Node *, std::deque<Node *>>`  \nprovided by `<stack>`  \n\n---\n```cpp\n// In namespace std\ntemplate <> class stack<Node *, std::deque<Node *>> {}\n```")
(defconst cpp-devdocs-test--hover-lifield
  "### field `items`  \n\n---\nType: `std::vector<int>`  \n\n---\n```cpp\n// In struct S\nstd::vector<int> items\n```")

(defun cpp-devdocs-test--have-dataset-p ()
  "Return non-nil when the C++ DevDocs dataset is installed."
  (and (require 'devdocs nil t)
       (ignore-errors (and (devdocs--doc-metadata "cpp") t))))

(defmacro cpp-devdocs-test--with-dataset (&rest body)
  "Run BODY, skipping the test when the C++ dataset is missing."
  (declare (indent 0))
  `(progn
     (skip-unless (cpp-devdocs-test--have-dataset-p))
     ,@body))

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

(ert-deftest cpp-devdocs-test-receiver-name ()
  (with-temp-buffer
    (insert "  lifo.")
    (goto-char (point-min))
    (search-forward "lifo")
    (should (equal (cpp-devdocs--receiver-name (match-beginning 0)) "lifo"))
    (goto-char (point-max))
    (should-not (cpp-devdocs--receiver-name nil))))

(ert-deftest cpp-devdocs-test-container-from-hover-method ()
  (cpp-devdocs-test--with-dataset
    (should (equal (cpp-devdocs--container-from-hover cpp-devdocs-test--hover-method)
                   "vector"))))

(ert-deftest cpp-devdocs-test-container-from-hover-variable ()
  (cpp-devdocs-test--with-dataset
    (should (equal (cpp-devdocs--container-from-hover cpp-devdocs-test--hover-variable)
                   "vector"))
    (should (equal (cpp-devdocs--container-from-hover cpp-devdocs-test--hover-lifield)
                   "vector"))))

(ert-deftest cpp-devdocs-test-container-from-hover-non-template ()
  ;; clangd spells the owner of `std::string' members without template args.
  (cpp-devdocs-test--with-dataset
    (should (equal (cpp-devdocs--container-from-hover
                    cpp-devdocs-test--hover-string-method)
                   "string"))))

(ert-deftest cpp-devdocs-test-container-from-hover-class ()
  (cpp-devdocs-test--with-dataset
    (should (equal (cpp-devdocs--container-from-hover cpp-devdocs-test--hover-class)
                   "stack"))))

(ert-deftest cpp-devdocs-test-container-from-hover-ignores-noise ()
  ;; "// In main" and the "instance-method `find`" header must not be read as
  ;; container names, even though `std::find' has an article.
  (cpp-devdocs-test--with-dataset
    (should-not (cpp-devdocs--container-from-hover "### instance-method `find`"))
    (should-not (cpp-devdocs--container-from-hover
                 "### variable `x`  \n\n---\nType: `int`  \n\n---\n```cpp\n// In main\nint x\n```"))
    (should-not (cpp-devdocs--container-from-hover nil))))

(ert-deftest cpp-devdocs-test-documented-p ()
  (cpp-devdocs-test--with-dataset
    (should (cpp-devdocs--documented-p "stack"))
    (should (cpp-devdocs--documented-p "priority_queue"))
    (should (cpp-devdocs--documented-p "string"))   ; via alias
    (should-not (cpp-devdocs--documented-p "Node"))
    (should-not (cpp-devdocs--documented-p "main"))))

(ert-deftest cpp-devdocs-test-entry-aliases ()
  (cpp-devdocs-test--with-dataset
    (should (equal (alist-get 'name (cpp-devdocs--entry "std::basic_string::find"))
                   "std::basic_string::find"))
    (should (equal (alist-get 'name (cpp-devdocs--entry "std::string::find"))
                   "std::basic_string::find"))
    (should (equal (alist-get 'name (cpp-devdocs--entry "std::string"))
                   "std::basic_string"))))

(provide 'cpp-devdocs-test)

;;; cpp-devdocs-test.el ends here
