;;; cpp-devdocs-integration-test.el --- clangd end-to-end tests -*- lexical-binding: t; -*-

;;; Commentary:

;; These tests start a real clangd through lsp-mode and press the command on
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

(defun cpp-devdocs-integration--available-p ()
  "Return non-nil when an integration run makes sense here."
  (and (getenv "CPP_DEVDOCS_INTEGRATION")
       (executable-find "clangd")
       (require 'lsp-mode nil t)
       (require 'devdocs nil t)
       (ignore-errors (and (devdocs--doc-metadata "cpp") t))))

(defun cpp-devdocs-integration--lookup (source search word)
  "Open SOURCE in a temp project and run `cpp-devdocs-at-point'.
Move point to the end of SEARCH, or to the start of WORD inside the match.
Return the opened article name or the error string."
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
            (sit-for 30)
            (goto-char (point-min))
            (search-forward search)
            (goto-char (if word (progn (search-backward word) (match-beginning 0))
                         (match-end 0)))
            (cl-letf (((symbol-function 'completing-read)
                       (lambda (&rest _) "PROMPTED")))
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

(cpp-devdocs-integration--test
 cpp-devdocs-it-priority-queue-bare-dot
 "#include <queue>\nusing namespace std;\nstruct Node { int v; };\nint main() {\n  priority_queue<Node *> que;\n  que.\n}\n"
 "que." nil "std::priority_queue")

(cpp-devdocs-integration--test
 cpp-devdocs-it-stack-bare-dot
 "#include <stack>\nusing namespace std;\nstruct Node { int v; };\nint main() {\n  stack<Node *> lifo;\n  lifo.\n}\n"
 "lifo." nil "std::stack")

(cpp-devdocs-integration--test
 cpp-devdocs-it-priority-queue-method
 "#include <queue>\nusing namespace std;\nstruct Node { int v; };\nint main() {\n  priority_queue<Node *> que;\n  que.push(nullptr);\n}\n"
 "que.push" "push" "std::priority_queue::push")

(cpp-devdocs-integration--test
 cpp-devdocs-it-vector-method
 "#include <vector>\nint main() {\n  std::vector<int> v;\n  v.push_back(1);\n}\n"
 "v.push_back" "push_back" "std::vector::push_back")

(cpp-devdocs-integration--test
 cpp-devdocs-it-auto-receiver
 "#include <vector>\nint main() {\n  auto x = std::vector<int>{};\n  x.\n}\n"
 "x." nil "std::vector")

(cpp-devdocs-integration--test
 cpp-devdocs-it-string-alias
 "#include <string>\nint main() {\n  std::string s;\n  s.find(\"a\");\n}\n"
 "s.find" "find" "std::basic_string::find")

(cpp-devdocs-integration--test
 cpp-devdocs-it-non-template-type
 "#include <mutex>\nint main() {\n  std::mutex mu;\n  mu.\n}\n"
 "mu." nil "std::mutex")

(cpp-devdocs-integration--test
 cpp-devdocs-it-unresolvable-expression
 "#include <vector>\nstd::vector<int> foo() { return {}; }\nint main() {\n  foo().\n}\n"
 "foo()." nil "clangd found no documented standard type here; use M-x devdocs-lookup for a manual search")

(provide 'cpp-devdocs-integration-test)

;;; cpp-devdocs-integration-test.el ends here
