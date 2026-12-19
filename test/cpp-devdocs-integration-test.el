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

(defun cpp-devdocs-integration--wait-ready (timeout)
  "Wait until clangd answers for the current buffer, at most TIMEOUT seconds."
  (let ((deadline (+ (float-time) timeout))
        (ready nil))
    (while (and (not ready) (< (float-time) deadline))
      (setq ready (cpp-devdocs-integration--ready-p))
      (unless ready (accept-process-output nil 0.2)))
    (unless ready
      (error "clangd did not answer within %s seconds" timeout))))

(defun cpp-devdocs-integration--lookup (source search word)
  "Open SOURCE in a temp project, wait for clangd and run `cpp-devdocs-at-point'.
Move point to the end of SEARCH, or to the start of WORD inside the match.
Return the opened article name, or the error string when the command
reported one.  An unexpected prompt is an error too."
  (let* ((dir (file-name-as-directory (make-temp-file "cpp-devdocs-it" t)))
         (file (expand-file-name "a.cpp" dir))
         (default-directory dir)
         (lsp-auto-guess-root t)
         (lsp-restart 'ignore)
         (lsp-enable-snippet nil)
         buffer)
    (unwind-protect
        (progn
          (with-temp-file file (insert source))
          (setq buffer (find-file-noselect file))
          (with-current-buffer buffer
            (c++-mode)
            (lsp)
            (cpp-devdocs-integration--wait-ready 60)
            (goto-char (point-min))
            (search-forward search)
            (goto-char (if word (progn (search-backward word) (match-beginning 0))
                         (match-end 0)))
            (cl-letf (((symbol-function 'completing-read)
                       (lambda (&rest _)
                         (error "the command prompted instead of resolving the type"))))
              (condition-case e
                  (let ((result (save-window-excursion (cpp-devdocs-at-point))))
                    (alist-get 'name result))
                (error (error-message-string e))))))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (ignore-errors (lsp-workspace-shutdown)))
        (let ((kill-buffer-query-functions nil))
          (kill-buffer buffer)))
      (ignore-errors (delete-directory dir t)))))

(defmacro cpp-devdocs-integration--test (name source search word expected)
  "Define an integration test NAME checking EXPECTED for SOURCE."
  `(ert-deftest ,name ()
     (skip-unless (cpp-devdocs-integration--available-p))
     (should (equal (cpp-devdocs-integration--lookup ,source ,search ,word)
                    ,expected))))

(defmacro cpp-devdocs-integration--test-error (name source search word pattern)
  "Define an integration test NAME expecting an error matching PATTERN."
  `(ert-deftest ,name ()
     (skip-unless (cpp-devdocs-integration--available-p))
     (let ((result (cpp-devdocs-integration--lookup ,source ,search ,word)))
       (should (stringp result))
       (should (string-match-p ,pattern result))
       (should-not (string-prefix-p "std::" result)))))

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
 cpp-devdocs-it-mutex-bare-dot
 "#include <mutex>\nvoid f()\n{\n  std::mutex mu;\n  mu.\n}\n"
 "mu." nil "std::mutex")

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

;;;; Member names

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

(provide 'cpp-devdocs-integration-test)

;;; cpp-devdocs-integration-test.el ends here
