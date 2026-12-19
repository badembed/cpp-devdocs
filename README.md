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

The command walks a chain of sources, strongest first, and works with the
first type clangd actually reports:

1. **hover on the member** — an `instance-method` hover names the owning class
   in its `// In vector<int>` line and marks a standard library type with
   `provided by \`<vector>\``;
2. **hover on the receiver** — only useful once the member access is complete,
   e.g. `que.pu`, because clangd has no AST node at a bare dot;
3. **hover at the receiver's declaration** — this is what makes `que.` work.
   Inside an unfinished member access clangd answers *nothing*, but at the
   declaration it gives `Type: \`priority_queue<Node *>\``, with `auto` and
   `using` aliases already expanded.  The nearest declaration that C++ name
   lookup would pick is used: occurrences in closed sibling blocks, comments,
   strings and after `.`/`->`/`::` are skipped, while function parameters count
   as visible.  Every candidate is confirmed by its own hover;
4. **member completion matching** — only when no declaration is reachable
   (e.g. a field declared in a header).  clangd's completion labels are
   compared against the member lists of the installed container articles
   (Jaccard score, threshold 0.45).  Two candidates within 0.05 of each other
   trigger `completing-read` instead of a silent guess.

Two rules keep the chain honest:

* **A settled type is final.**  If clangd names a type, the command opens its
  article or says why it cannot (`no local DevDocs article for it`, or `… is
  not a standard library type`) — it never falls back to another container.
  A shadowed `std::vector<int> x` next to `Thing x` therefore reports `Thing`
  rather than opening `std::vector`.
* **`std::` is checked, not assumed.**  Under `using namespace std;` clangd
  writes `Type: \`stack<int>\`` with no namespace, so an unqualified name is
  confirmed by hovering the type token, where clangd answers
  `provided by <stack>` for standard types.  A local `struct vector` has no
  such mark and is refused instead of opening `std::vector`.

Type aliases are mapped to their article: `std::string::find` lives under
`std::basic_string::find`, so `cpp-devdocs-aliases` handles `string`,
`wstring`, `(u16|u32)string`, `string_view` and friends.  The alias itself is
resolved through clangd's `(aka …)` hint and a hover on the alias name, so
`using Q = std::stack<int>; Q x; x.` works without a prompt.

## Limitations

* Only types with a local article resolve.  Anything else (your own classes,
  `std::vector<bool>::reference`, …) ends in a `user-error` that names the
  type; `M-x devdocs-lookup` remains the manual fallback.
* A compound receiver (`foo().`, `a[i].`) has no declaration to hover and no
  AST at the dot, so the command refuses instead of guessing.  Typing one
  character (`foo().p`) makes hover work again.
* A pointer member access only resolves through `->`; `p.` on a pointer is
  rejected rather than treated as the pointee (clangd would not compile it
  either).
* `std::vector<int>::iterator` and other member types are not the container:
  they are skipped instead of being reported as `vector`.
* `cpp-devdocs-containers` only matters for step 4; hover answers are accepted
  for any documented type, whether or not it is listed there.
* C++ only, and the buffer must have a live clangd workspace.  A failed LSP
  request is reported as such instead of looking like an unknown type.

## Tests

Unit tests need neither clangd nor the dataset: they run the parsing and the
whole resolution chain against recorded clangd payloads and a fake index.

```sh
emacs --batch -Q -L . -L test \
  --eval '(progn (package-initialize))' \
  -l ert -l cpp-devdocs-test -f ert-run-tests-batch-and-exit
```

`test/cpp-devdocs-integration-test.el` drives a real clangd over temporary
projects (one startup per case, about 15 seconds for the 17 cases).  It is
opt-in:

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
| `cpp-devdocs-containers` | 30 names | candidates for step 4 only |
| `cpp-devdocs-aliases` | 8 aliases | type name → article name |

## License

GPL-3.0-or-later.

[DevDocs]: https://devdocs.io
[lsp-mode]: https://emacs-lsp.github.io/lsp-mode/
[devdocs]: https://melpa.org/#/devdocs
