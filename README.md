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

The command asks clangd for the type at point. The lookup order depends on
how much of the expression clangd can parse.

1. **Completed method calls.** For an `instance-method` hover, the command
   requests `textDocument/symbolInfo`. Its `containerName` distinguishes
   `std::vector::` from a user-defined `vector::`, even if hover just says
   `// In vector<int>`. This works on fields, iterators, subscripts and
   function results such as `s.q.empty()`, `it->empty()`, `a[0].empty()` and
   `makeQueue().empty()`. If clangd returns no owner, the command checks
   the method and receiver hovers.
2. **Variables and fields.** Hover gives the declared type. When clangd
   omits the namespace under `using namespace std;`, the command follows
   `textDocument/definition` to the variable in the current buffer and
   checks the type written there. This avoids walking past a shadowing
   declaration or spending the request budget on previous uses of a name.
3. **Unfinished expressions.** At a bare dot such as `que.`, clangd often
   has no syntax tree for the expression. For a simple variable the command
   searches visible occurrences backwards and checks each candidate with
   hover. It skips comments, strings, closed sibling blocks and member names.
4. **Member chains.** For `obj.inner.x.` the command follows the fields of
   the class defined in the current buffer. It asks `textDocument/typeDefinition`
   for each local class body, including nested classes. If no local target
   is available, it checks the class name, scope and visible `using`
   declarations. Ambiguous names stop the lookup before completion matching.
5. **Member completions.** When no declaration is reachable, the command
   compares clangd's completion labels with the member lists of the installed
   container articles using the Jaccard score. The best score must exceed
   0.45. If two candidates are within 0.05 of the best score, the command
   asks you to choose. Cancelling opens nothing.

Three rules keep the chain honest:

* **A settled type is final.**  If clangd names a type, the command opens its
  article or says why it cannot (`no local DevDocs article for it`, or `… is
  not a standard library type`) — it never falls back to another container.
  A shadowed `std::vector<int> x` next to `Thing x` therefore reports `Thing`
  rather than opening `std::vector`.
* **Only `std` is standard.**  A namespace clangd spells is checked by name,
  so `my::vector` is refused instead of opening `std::vector`.  Under
  `using namespace std;` clangd writes `Type: \`stack<int>\`` with no
  namespace; the type is then confirmed by hovering its spelling inside the
  declaration (`auto v = vector<int>{}` included), where clangd can
  supply the namespace or the providing header.  A local `struct vector` has no
  such mark and is refused.
* **Requests are bounded.**  Each position is hovered at most once per command
  (a nil answer is remembered too), and `cpp-devdocs-max-requests` /
  `cpp-devdocs-time-budget` stop a lookup that cannot settle — the command
  then reports that it gave up rather than guessing — including when the
  budget runs out while a type is still being confirmed, which is not the
  same as clangd saying the type is not standard.  A failed LSP request is
  reported as such, and `C-g` still quits.  This matters because
  `lsp-request` is synchronous: it blocks Emacs until clangd answers or
  `lsp-response-timeout` expires (10 s by default, unbounded if a user set it
  to nil), so hovering every candidate declaration in a file with a hundred
  occurrences of a name could freeze Emacs for a hundred of those timeouts.
  A request is therefore also waited for only as long as the command's own
  budget allows, without touching `lsp-response-timeout`: a shorter server
  timeout is left to lsp-mode, and a nil one is replaced by the remaining
  budget for that wait.

Type aliases are mapped to their article: `std::string::find` lives under
`std::basic_string::find`, so `cpp-devdocs-aliases` handles `string`,
`wstring`, `(u16|u32)string`, `string_view` and friends.  The alias itself is
resolved through clangd's `(aka …)` hint and a hover on the alias name, so
`using Q = std::stack<int>; Q x; x.` works without a prompt.  An alias of an
unqualified name (`using Vec = vector<int>;` under `using namespace std;`)
can remain unresolved on a bare variable when clangd omits the namespace.

## The article index

The package reads `<data-dir>/cpp/metadata` and `<data-dir>/cpp/index`
itself and keeps the entries in hash tables by article name, type and member.
Nothing walks the 6588 entries again after the index is warm, and `devdocs`'s
own index cache is neither used nor reset.

The cache is keyed by the data directory and by the modification time and
size of those two files, so pointing `cpp-devdocs-data-dir` elsewhere or
updating the dataset in place is picked up without restarting Emacs.  A
missing or unreadable dataset is never cached as a failure: the reason stays
in `cpp-devdocs--index-error` and the lookup works as soon as the files
appear.

An article only counts as a type when it has member articles, is listed in
`cpp-devdocs-containers` or is an alias target: `std::sort` is a function, not
a type.  `cpp-devdocs-containers` and `cpp-devdocs-aliases` are read at lookup
time, so changing them affects an already warm index.

## Measurements

Historical measurements of the index and request cache, taken before the
qualified method lookup changes (Apple clangd 21.0.0, Emacs 31.1, 6588
articles). The baseline is `b06ca91`.

| what | before | after |
| --- | --- | --- |
| first lookup (index loaded) | 12.5 ms | 14.9 ms |
| repeated `documented-p`, 100 calls | 0.00 ms each | 0.04 ms each |
| `entry` lookup, 100 calls | 1.00 ms each (walks all entries) | 0.04 ms each (hash) |
| completion scoring, 7 labels | 7.81 ms, 1 index read | 0.79 ms, 0 reads |
| completion with empty labels | 0.44 ms, 0 reads | 1.12 ms, 0 reads |
| requests: `const std::vector<int> x{}; x.` | 3 (position asked twice) | 2 |
| requests: `void f(const std::vector<int>& x) { x. }` | 3 | 2 |
| requests: `my::vector x; x.` | 3 (wrong article) | 2 (refused) |
| requests: 100 `x;` before `x.`, no hover answers | 102 | 10 (limit) |

Request counts come from an `lsp-request` stand-in; the millisecond columns are
wall clock in `emacs --batch` (the first `c++-mode` call in a process adds
about 180 ms once, and is excluded from the averages above).

## Limitations

* Only types with a local article resolve.  Anything else (your own classes,
  `std::vector<bool>::reference`, …) ends in a `user-error` that names the
  type; `M-x devdocs-lookup` remains the manual fallback.
* A compound receiver resolves through the member chain only when the class
  definition is in the same buffer; otherwise `foo().` and `a[i].` end in a
  refusal or in the completion prompt instead of a guess.  A complete method name lets clangd
  identify the owner directly.
* A pointer member access only resolves through `->`; `p.` on a pointer is
  rejected rather than treated as the pointee (clangd would not compile it
  either).
* `std::vector<int>::iterator` and other member types are not the container:
  they are skipped instead of being reported as `vector`.
* If clangd omits the namespace and a declaration such as `auto q = make();`
  contains no type name, a lookup on `q` alone can fail. Try the method name
  in `q.empty()` or qualify the declared type with `std::`.
* `cpp-devdocs-containers` only matters for the completion step; hover answers
  are accepted for any documented type, whether or not it is listed there.
* C++ only, and the buffer must have a live clangd workspace.

## Tests

Unit tests need neither clangd nor an installed dataset: they build a small
dataset in a temporary directory, feed recorded clangd payloads through an
`lsp-request` stand-in and check the whole resolution chain, the request
counts and the index cache.

```sh
emacs --batch -Q -L . -L test \
  --eval '(progn (package-initialize))' \
  -l ert -l cpp-devdocs-test -f ert-run-tests-batch-and-exit
```

They also pass with an empty data directory (`(setq devdocs-data-dir "/tmp")`),
because nothing in them depends on the installed dataset or on the order in
which `devdocs` is loaded.  The `devdocs` package itself must be installed,
as it is a declared dependency.

`test/cpp-devdocs-integration-test.el` drives a real clangd over temporary
projects (one startup per case) and waits
for clangd to answer instead of sleeping.  It is opt-in:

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
| `cpp-devdocs-containers` | 30 names | candidates for the completion step only |
| `cpp-devdocs-aliases` | 8 aliases | type name → article name |
| `cpp-devdocs-max-requests` | 10 | LSP requests one lookup may send |
| `cpp-devdocs-time-budget` | 2.0 | seconds one lookup may spend waiting for clangd |

## License

GPL-3.0-or-later.

[DevDocs]: https://devdocs.io
[lsp-mode]: https://emacs-lsp.github.io/lsp-mode/
[devdocs]: https://melpa.org/#/devdocs
