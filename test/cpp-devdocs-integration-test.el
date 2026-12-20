;;; cpp-devdocs-integration-test.el --- clangd end-to-end tests -*- lexical-binding: t; -*-

;;; Commentary:

;; These tests start a real clangd through lsp-mode and run the command on
;; real C++ code, so they need clangd in `exec-path', the `devdocs' package
;; with its C++ dataset and a working `lsp-mode'.  They are slow (one clangd
;; startup per case), so they only run when CPP_DEVDOCS_INTEGRATION is set:
;;
;;   CPP_DEVDOCS_INTEGRATION=1 emacs --batch -Q -L . -L test \
;;     --eval '(progn (package-initialize) (load "test/cpp-devdocs-integration-test.el"))' \
;;     -l ert -f ert-run-tests-batch-and-exit
;;
;; See README.md for the exact command used on macOS.

;;; Code:

(require 'ert)
(require 'cpp-devdocs)

(defvar lsp-auto-guess-root)
(defvar lsp-restart)
(defvar lsp-enable-snippet)
(defvar lsp-mode)

(declare-function lsp "lsp-mode" ())
(declare-function lsp-workspaces "lsp-mode" ())
(declare-function lsp-workspace-shutdown "lsp-mode" (&optional restart))
(declare-function lsp--workspace-status "lsp-mode" (workspace))
(declare-function lsp--workspace-server-id "lsp-mode" (workspace))
(declare-function lsp--text-document-identifier "lsp-mode" ())
(declare-function devdocs--doc-metadata "devdocs" (slug))

(defun cpp-devdocs-integration--available-p ()
  "Return non-nil when an integration run makes sense here."
  (and (getenv "CPP_DEVDOCS_INTEGRATION")
       (executable-find "clangd")
       (require 'lsp-mode nil t)
       (require 'devdocs nil t)
       (ignore-errors (and (devdocs--doc-metadata "cpp") t))))

(defun cpp-devdocs-integration--ready-p ()
  "Return non-nil when clangd has parsed the current buffer.
Asking for `textDocument/documentSymbol' is the readiness probe: it answers
only after clangd has read the file, and unlike hover it is non-empty even in
a file with an unfinished member access."
  (let ((cpp-devdocs--lsp-error nil))
    (and (seq-some (lambda (workspace)
                     (eq (lsp--workspace-status workspace) 'initialized))
                   (lsp-workspaces))
         (cpp-devdocs--request "textDocument/documentSymbol"
                               (list :textDocument (lsp--text-document-identifier))))))

(defun cpp-devdocs-integration--wait-ready (timeout test)
  "Wait until clangd answers for the current buffer, at most TIMEOUT seconds.
Signal an error naming TEST and the LSP state when it never does."
  (let ((deadline (+ (float-time) timeout))
        (ready nil))
    (while (and (not ready) (< (float-time) deadline))
      (setq ready (cpp-devdocs-integration--ready-p))
      (unless ready (accept-process-output nil 0.2)))
    (unless ready
      (error "clangd did not answer within %s seconds in %s (workspaces: %S, error: %S)"
             timeout test
             (mapcar (lambda (workspace)
                       (list (lsp--workspace-server-id workspace)
                             (lsp--workspace-status workspace)))
                     (lsp-workspaces))
             cpp-devdocs--lsp-error))))

(defun cpp-devdocs-integration--lookup (source search word test)
  "Open SOURCE in a temp project, wait for clangd and run `cpp-devdocs-at-point'.
Move point to the end of SEARCH, or to the start of WORD inside the match.
Return a plist with `:name' of the article opened, `:error' when the command
reported one, `:prompts' as the candidate lists it asked the user to choose
from and `:requests' as the number of LSP requests it sent.  TEST names the
caller for timeout messages."
  (let* ((dir (file-name-as-directory (make-temp-file "cpp-devdocs-it" t)))
         (file (expand-file-name "a.cpp" dir))
         (default-directory dir)
         (lsp-auto-guess-root t)
         (lsp-restart 'ignore)
         (lsp-enable-snippet nil)
         (prompts nil)
         (requests 0)
         (outcome nil)
         buffer)
    (unwind-protect
        (progn
          (with-temp-file file (insert source))
          (setq buffer (find-file-noselect file))
          (with-current-buffer buffer
            (c++-mode)
            (lsp)
            (cpp-devdocs-integration--wait-ready 60 test)
            (goto-char (point-min))
            (search-forward search)
            (goto-char (if word (progn (search-backward word) (match-beginning 0))
                         (match-end 0)))
            (cl-letf (((symbol-function 'lsp-request)
                       (let ((original (symbol-function 'lsp-request)))
                         (lambda (&rest args)
                           (setq requests (1+ requests))
                           (apply original args))))
                      ((symbol-function 'completing-read)
                       (lambda (_prompt choices &rest _)
                         (push choices prompts)
                         (car choices))))
              (condition-case e
                  (setq outcome
                        (list :name (alist-get 'name (save-window-excursion (cpp-devdocs-at-point)))))
                (error (setq outcome (list :error (error-message-string e))))))))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (ignore-errors (lsp-workspace-shutdown)))
        (let ((kill-buffer-query-functions nil))
          (kill-buffer buffer)))
      (when (file-directory-p dir)
        (ignore-errors (delete-directory dir t))))
    (append outcome (list :prompts (nreverse prompts) :requests requests))))

(defmacro cpp-devdocs-integration--test (name source search word expected)
  "Define an integration test NAME checking EXPECTED for SOURCE.
An unexpected prompt fails the test with the candidates it offered."
  `(ert-deftest ,name ()
     (skip-unless (cpp-devdocs-integration--available-p))
     (let ((result (cpp-devdocs-integration--lookup ,source ,search ,word ',name)))
       (when (plist-get result :prompts)
         (ert-fail (format "the command prompted instead of resolving the type: %S"
                           (plist-get result :prompts))))
       (should (equal (plist-get result :name) ,expected)))))

(defmacro cpp-devdocs-integration--test-error (name source search word pattern)
  "Define an integration test NAME expecting an error matching PATTERN."
  `(ert-deftest ,name ()
     (skip-unless (cpp-devdocs-integration--available-p))
     (let ((result (cpp-devdocs-integration--lookup ,source ,search ,word ',name)))
       (when (plist-get result :prompts)
         (ert-fail (format "the command prompted instead of reporting: %S"
                           (plist-get result :prompts))))
       (should (stringp (plist-get result :error)))
       (should (string-match-p ,pattern (plist-get result :error)))
       (should-not (plist-get result :name)))))

(defmacro cpp-devdocs-integration--test-prompt (name source search word candidates)
  "Define an integration test NAME expecting a prompt offering CANDIDATES."
  `(ert-deftest ,name ()
     (skip-unless (cpp-devdocs-integration--available-p))
     (let ((result (cpp-devdocs-integration--lookup ,source ,search ,word ',name)))
       (should (equal (plist-get result :prompts) (list ,candidates))))))

;;;; Bare dot: the type comes from the receiver's declaration

(cpp-devdocs-integration--test
 cpp-devdocs-it-priority-queue-bare-dot
 "#include <queue>\nusing namespace std;\nstruct Node { int v; };\nint main() {\n  priority_queue<Node *> que;\n  que.\n}\n"
 "que." nil "std::priority_queue")

(cpp-devdocs-integration--test
 cpp-devdocs-it-stack-bare-dot
 "#include <stack>\nusing namespace std;\nstruct Node { int v; };\nint main() {\n  stack<Node *> lifo;\n  lifo.\n}\n"
 "lifo." nil "std::stack")

(cpp-devdocs-integration--test
 cpp-devdocs-it-const-reference-param
 "#include <vector>\nvoid f(const std::vector<int>& x)\n{\n  x.\n}\n"
 "x." nil "std::vector")

(cpp-devdocs-integration--test
 cpp-devdocs-it-const-local
 "#include <vector>\nvoid f()\n{\n  const std::vector<int> x{};\n  x.\n}\n"
 "x." nil "std::vector")

(cpp-devdocs-integration--test
 cpp-devdocs-it-stack-reference-param
 "#include <stack>\nvoid f(std::stack<int>& x)\n{\n  x.\n}\n"
 "x." nil "std::stack")

(cpp-devdocs-integration--test
 cpp-devdocs-it-type-alias
 "#include <stack>\nusing Q = std::stack<int>;\nvoid f()\n{\n  Q x;\n  x.\n}\n"
 "x." nil "std::stack")

(cpp-devdocs-integration--test
 cpp-devdocs-it-type-alias-vector
 "#include <vector>\nusing Vec = std::vector<int>;\nvoid f()\n{\n  Vec x;\n  x.\n}\n"
 "x." nil "std::vector")

(cpp-devdocs-integration--test
 cpp-devdocs-it-auto-local
 "#include <vector>\nvoid f()\n{\n  auto x = std::vector<int>{};\n  x.\n}\n"
 "x." nil "std::vector")

(cpp-devdocs-integration--test
 cpp-devdocs-it-auto-short-name
 "#include <vector>\nusing namespace std;\nvoid f()\n{\n  auto v = vector<int>{};\n  v.\n}\n"
 "v." nil "std::vector")

(cpp-devdocs-integration--test
 cpp-devdocs-it-mutex-bare-dot
 "#include <mutex>\nvoid f()\n{\n  std::mutex mu;\n  mu.\n}\n"
 "mu." nil "std::mutex")

;;;; Receivers that are not a variable on their own

(cpp-devdocs-integration--test
 cpp-devdocs-it-field-receiver
 "#include <stack>\n#include <vector>\nstruct S { std::stack<int> x; };\nvoid f()\n{\n  std::vector<int> x;\n  S obj;\n  obj.x.\n}\n"
 "obj.x." nil "std::stack")

(cpp-devdocs-integration--test
 cpp-devdocs-it-class-namespace
 "#include <stack>\n#include <vector>\nnamespace a { struct S { std::vector<int> x; }; }\nnamespace b { struct S { std::stack<int> x; }; }\nvoid f()\n{\n  b::S obj;\n  obj.x.\n}\n"
 "obj.x." nil "std::stack")

(cpp-devdocs-integration--test
 cpp-devdocs-it-implicit-class-namespace
 "#include <stack>\n#include <vector>\nstruct S { std::vector<int> x; };\nnamespace b {\nstruct S { std::stack<int> x; };\nvoid f()\n{\n  S obj;\n  obj.x.\n}\n}\n"
 "obj.x." nil "std::stack")

(cpp-devdocs-integration--test
 cpp-devdocs-it-nested-field-scope
 "#include <stack>\n#include <vector>\nnamespace a {\nstruct Outer { struct Inner { std::vector<int> x; }; Inner inner; };\n}\nnamespace b {\nstruct Outer { struct Inner { std::stack<int> x; }; Inner inner; };\n}\nvoid f()\n{\n  b::Outer obj;\n  obj.inner.x.\n}\n"
 "obj.inner.x." nil "std::stack")

(cpp-devdocs-integration--test
 cpp-devdocs-it-using-declaration-in-function
 "#include <stack>\n#include <vector>\nstruct S { std::vector<int> x; };\nnamespace b {\nstruct S { std::stack<int> x; };\n}\nvoid f()\n{\n  using b::S;\n  S obj;\n  obj.x.\n}\n"
 "obj.x." nil "std::stack")

(cpp-devdocs-integration--test
 cpp-devdocs-it-reopened-namespace
 "#include <vector>\n#include <stack>\nstruct S { std::stack<int> x; };\nnamespace b {\nstruct S { const std::vector<int> x{}; };\n}\nnamespace c { int z; }\nnamespace b {\nvoid f()\n{\n  S obj;\n  obj.x.\n}\n}\n"
 "obj.x." nil "std::vector")

(cpp-devdocs-integration--test
 cpp-devdocs-it-pointer-chain
 "#include <stack>\nstruct S { std::stack<int> x; };\nvoid f()\n{\n  S* p = nullptr;\n  p->x.\n}\n"
 "p->x." nil "std::stack")

(cpp-devdocs-integration--test
 cpp-devdocs-it-unfinished-access-in-arguments
 "#include <stack>\n#include <vector>\nvoid g(std::stack<int> s, std::vector<int> x)\n{\n  s.push(x.\n}\n"
 "x." nil "std::vector")

;;;; Scoping and non-standard types

(cpp-devdocs-integration--test
 cpp-devdocs-it-shadowed-closed-block
 "#include <vector>\n#include <stack>\nvoid f()\n{\n  std::vector<int> x;\n  {\n    std::stack<int> x;\n  }\n  x.\n}\n"
 "x." nil "std::vector")

(cpp-devdocs-integration--test-error
 cpp-devdocs-it-shadowed-unknown-type
 "#include <vector>\nstruct Thing { int field; };\nvoid f()\n{\n  std::vector<int> x;\n  {\n    Thing x;\n    x.\n  }\n}\n"
 "x." nil "Thing")

(cpp-devdocs-integration--test-error
 cpp-devdocs-it-user-struct-named-like-std
 "#include <vector>\nstruct vector { void emit(); };\nvoid f()\n{\n  vector x;\n  x.\n}\n"
 "x." nil "not a standard library type")

(cpp-devdocs-integration--test-error
 cpp-devdocs-it-user-method-named-like-std
 "#include <vector>\nstruct vector { void emit(); };\nvoid f()\n{\n  vector x;\n  x.emit();\n}\n"
 "x.emit" "emit" "not a standard library type")

(cpp-devdocs-integration--test-error
 cpp-devdocs-it-foreign-namespace
 "#include <vector>\nnamespace my { struct vector { void emit(); }; }\nvoid f()\n{\n  my::vector x;\n  x.\n}\n"
 "x." nil "not a standard library type")

;;;; Member names

(cpp-devdocs-integration--test-error
 cpp-devdocs-it-shadowed-auto-method
 "#include <vector>\nstd::vector<int> v;\nstruct vector { bool empty(); };\nvector make();\nvoid f(){ auto v = make(); v.empty(); }\n"
 "v.empty" "empty" "not a standard library type")

(cpp-devdocs-integration--test-error
 cpp-devdocs-it-unrelated-standard-type-in-expression
 "#include <vector>\nstruct vector { bool empty(); };\nvoid f(){ vector v; bool r = std::vector<int>().empty() || v.empty(); }\n"
 "v.empty" "empty" "not a standard library type")

(cpp-devdocs-integration--test
 cpp-devdocs-it-unqualified-field-method
 "#include <queue>\nusing namespace std;\nstruct S { priority_queue<int> q; };\nvoid f(S& s){ s.q.empty(); }\n"
 "q.empty" "empty" "std::priority_queue::empty")

(cpp-devdocs-integration--test
 cpp-devdocs-it-unqualified-field
 "#include <queue>\nusing namespace std;\nstruct S { priority_queue<int> q; };\nvoid f(S& s){ (void)s.q; }\n"
 "s.q" "q" "std::priority_queue")

(cpp-devdocs-integration--test-error
 cpp-devdocs-it-other-parameter-same-type-name
 "#include <vector>\nstruct vector {};\nvoid f(vector v, std::vector<int> other){ (void)v; }\n"
 "(void)v" "v" "not a standard library type")

(cpp-devdocs-integration--test-error
 cpp-devdocs-it-auto-initializer-argument
 "#include <vector>\nstruct vector {};\nvector make(std::vector<int>);\nvoid f(){ auto v = make(std::vector<int>{}); (void)v; }\n"
 "(void)v" "v" "not a standard library type")

(cpp-devdocs-integration--test
 cpp-devdocs-it-unqualified-bare-variable
 "#include <queue>\nusing namespace std;\nvoid f(){ priority_queue<int> q; (void)q; }\n"
 "(void)q" "q" "std::priority_queue")

(cpp-devdocs-integration--test
 cpp-devdocs-it-method-on-index
 "#include <vector>\n#include <queue>\nvoid f(){ std::vector<std::priority_queue<int>> h(1); h[0].empty(); }\n"
 "h[0].empty" "empty" "std::priority_queue::empty")

(cpp-devdocs-integration--test
 cpp-devdocs-it-method-on-return
 "#include <queue>\nstd::priority_queue<int> make();\nvoid f(){ make().empty(); }\n"
 "make().empty" "empty" "std::priority_queue::empty")

(cpp-devdocs-integration--test
 cpp-devdocs-it-method-on-auto
 "#include <queue>\nusing namespace std;\npriority_queue<int> make();\nvoid f(){ auto q = make(); q.empty(); }\n"
 "q.empty" "empty" "std::priority_queue::empty")

(cpp-devdocs-integration--test
 cpp-devdocs-it-method-on-iterator
 "#include <vector>\nvoid f(){ std::vector<std::vector<int>> a(1); auto it = a.begin(); it->empty(); }\n"
 "it->empty" "empty" "std::vector::empty")

(cpp-devdocs-integration--test
 cpp-devdocs-it-method-across-lines
 "#include <queue>\nusing namespace std;\nvoid f(){ priority_queue<int> q; q\n  . /* comment */\n  empty(); }\n"
 "empty" "empty" "std::priority_queue::empty")

(cpp-devdocs-integration--test
 cpp-devdocs-it-priority-queue-method
 "#include <queue>\nusing namespace std;\nstruct Node { int v; };\nint main() {\n  priority_queue<Node *> que;\n  que.push(nullptr);\n}\n"
 "que.push" "push" "std::priority_queue::push")

(cpp-devdocs-integration--test
 cpp-devdocs-it-vector-method
 "#include <vector>\nint main() {\n  std::vector<int> v;\n  v.push_back(1);\n}\n"
 "v.push_back" "push_back" "std::vector::push_back")

(cpp-devdocs-integration--test
 cpp-devdocs-it-string-method
 "#include <string>\nint main() {\n  std::string s;\n  s.find(\"a\");\n}\n"
 "s.find" "find" "std::basic_string::find")

(cpp-devdocs-integration--test-error
 cpp-devdocs-it-call-result
 "#include <vector>\n#include <stack>\nstd::stack<int> foo();\nvoid f()\n{\n  foo().\n}\n"
 "foo()." nil "no documented standard type")

;;;; Request economy with a real server

(ert-deftest cpp-devdocs-it-many-previous-uses ()
  "Earlier uses of a receiver must not consume the lookup budget."
  (skip-unless (cpp-devdocs-integration--available-p))
  (let ((result (cpp-devdocs-integration--lookup
                 (concat "#include <queue>\nusing namespace std;\nvoid f(){ priority_queue<int> q;\n"
                         (apply #'concat (make-list 30 "q.push(1);\n"))
                         "q.empty(); }\n")
                 "q.empty" "empty" 'cpp-devdocs-it-many-previous-uses)))
    (should (equal (plist-get result :name) "std::priority_queue::empty"))
    (should (<= (plist-get result :requests) 3))))

(ert-deftest cpp-devdocs-it-request-count ()
  "A bare dot settles with a handful of requests against a real clangd."
  (skip-unless (cpp-devdocs-integration--available-p))
  (let ((result (cpp-devdocs-integration--lookup
                 "#include <vector>\nvoid f(const std::vector<int>& x)\n{\n  x.\n}\n"
                 "x." nil 'cpp-devdocs-it-request-count)))
    (should (equal (plist-get result :name) "std::vector"))
    (should (<= (plist-get result :requests) 4))))

(provide 'cpp-devdocs-integration-test)

;;; cpp-devdocs-integration-test.el ends here
