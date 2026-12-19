# cpp-devdocs.el — clangd-aware C++ reference lookup

Press `C-/` (or `C-?`, `C-_`) on a member expression or a bare dot in a C++
buffer and get the matching article from your local [DevDocs][] `cpp` dataset
in a side window:

```cpp
std::priority_queue<Node *> que;
que.            ; C-/  ->  std::priority_queue
que.push(node); ; C-/  ->  std::priority_queue::push
```

The container is *asked from clangd*, not guessed from the variable name —
`que.` resolves to `std::priority_queue` and `lifo.` to `std::stack` even
though both types expose exactly the same members.

## Requirements

| What | Why |
| --- | --- |
| Emacs ≥ 29.1 | `when-let*`, `pcase-let*`, `string-empty-p` |
| clangd in `exec-path` | answers hover / completion / type queries |
| [lsp-mode][] + a running clangd workspace | the LSP client |
| [devdocs][] package (MELPA) | index, rendering, `devdocs--render` |
| the DevDocs **C++ dataset** | the articles themselves |
| Evil (optional) | extra keybindings for normal/insert states |

The C++ dataset is not shipped here. Install it through the `devdocs` package,
e.g. `M-x devdocs-install` and pick `cpp`; the files land in
`devdocs-data-dir` (default `~/.emacs.d/devdocs`). Set `cpp-devdocs-data-dir`
if your data lives elsewhere.

## Installation

### Plain Emacs

```elisp
(add-to-list 'load-path "/path/to/cpp-devdocs")
(require 'cpp-devdocs)
(setq cpp-devdocs-data-dir "~/.emacs.d/devdocs") ; optional
(cpp-devdocs-setup)
```

### Spacemacs

`dotspacemacs/layers`:

```elisp
dotspacemacs-additional-packages
'((cpp-devdocs :location "~/sources/cpp-devdocs/")
  devdocs)
```

or straight from GitHub:

```elisp
(cpp-devdocs :location (recipe :fetcher github :repo "OWNER/cpp-devdocs"))
```

`dotspacemacs/user-config`:

```elisp
(setq cpp-devdocs-data-dir (expand-file-name "~/.emacs.d/devdocs"))
(cpp-devdocs-setup)
```

`cpp-devdocs-setup` checks the environment (devdocs package, `lsp-mode`,
clangd binary, C++ dataset) and warns in `*Warnings*` instead of failing on
the first keypress.  It also enables `cpp-devdocs-mode` in `c++-mode` and
`c++-ts-mode` buffers and sets `devdocs-current-docs` to `("cpp")` there.

## Keys

`cpp-devdocs-mode` (a buffer-local minor mode) binds the command to all three
spellings macOS uses for the slash chord:

| Key | Command |
| --- | --- |
| `C-/`, `C-_`, `C-?` | `cpp-devdocs-at-point` |

With Evil loaded the keys are registered for normal and insert states through
`evil-define-minor-mode-key`, so the minor mode map wins over Evil's state
maps.  See `examples/spacemacs.el` for the optional company-popup overrides
the author uses (and for rebinding the keys elsewhere).

## How the type is resolved

The command walks a chain of sources, strongest first, and stops at the first
documented type it gets:

1. **hover on the member** — clangd's `// In vector<int>` names the owning
   class (the `instance-method` hover header carries it);
2. **hover on the receiver** — works once the member access is complete,
   e.g. `que.pu`;
3. **hover at the receiver's declaration** — this is what makes a bare dot
   work: inside `que.` clangd returns *no* hover at all (no AST node for an
   unfinished member access), but at `que`'s declaration it answers
   `Type: `std::priority_queue<Node *>``, with `auto` and typedefs already
   resolved.  Each candidate occurrence is confirmed by its hover, so a wrong
   guess is skipped;
4. **member completion matching** — only when no declaration is in the buffer
   (e.g. a field declared in a header).  clangd's completion labels are
   compared against the member lists of the installed container articles
   (Jaccard score, threshold 0.45).  Two candidates within 0.05 of each other
   trigger `completing-read` instead of a silent guess.

Type aliases are mapped to their article: `std::string::find` lives under
`std::basic_string::find`, so `cpp-devdocs-aliases` handles `string`,
`wstring`, `(u16|u32)string`, `string_view` and friends.

## Limitations

* Only types with a local article resolve.  Anything else (your own classes,
  `std::vector<bool>::reference`, …) ends in
  `clangd found no documented standard type here`; `M-x devdocs-lookup`
  remains the manual fallback.
* A compound receiver (`foo().`, `a[i].`) has no declaration to hover and no
  AST at the dot, so the command refuses instead of guessing.  Typing one
  character (`foo().p`) makes hover work again.
* `cpp-devdocs-containers` only matters for step 4; hover answers are accepted
  for any documented type, whether or not it is listed there.
* C++ only, and the buffer must have a live clangd workspace.

## Tests

```sh
# unit tests: pure helpers + hover parsing (skipped without the dataset)
emacs --batch -Q -L . -L test \
  --eval '(progn (package-initialize) (setq devdocs-data-dir "/path/to/devdocs"))' \
  -l ert -l cpp-devdocs-test -f ert-run-tests-batch-and-exit
```

`test/cpp-devdocs-integration-test.el` drives a real clangd over temporary
projects (one startup per case, ~4 minutes for the eight cases). It is opt-in:

```sh
CPP_DEVDOCS_INTEGRATION=1 emacs --batch -Q -L . -L test \
  --eval '(progn (package-initialize) (setq devdocs-data-dir "/path/to/devdocs"))' \
  -l ert -l cpp-devdocs-integration-test -f ert-run-tests-batch-and-exit
```

Both commands call `package-initialize`, which assumes the packages live in the
default `~/.emacs.d/elpa`; with a versioned directory (as Spacemacs uses) set
it in the same `--eval`, e.g.
`(setq package-user-dir \"/Users/you/.emacs.d/elpa/31.1/develop\")` before
`(package-initialize)`.

## Customisation

| Variable | Default | Meaning |
| --- | --- | --- |
| `cpp-devdocs-data-dir` | `nil` | DevDocs data directory to use; `nil` keeps `devdocs-data-dir` |
| `cpp-devdocs-containers` | 26 names | candidates for step 4 only |
| `cpp-devdocs-aliases` | 8 aliases | type name → article name |

## License

GPL-3.0-or-later.

[DevDocs]: https://devdocs.io
[lsp-mode]: https://emacs-lsp.github.io/lsp-mode/
[devdocs]: https://melpa.org/#/devdocs
