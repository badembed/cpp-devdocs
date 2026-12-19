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
   as visible.  Every candidate is confirmed by its own hover.  This step only
   runs for a receiver that is a variable on its own — `obj.x.`, `a[i].` and
   `f(x).` are not looked up by name, because the name would find an unrelated
   variable;
4. **the receiver's member chain** — `obj.x.` resolves through the type of
   `obj` and the declaration of the field `x` in the definition of that class
   when the class is defined in the same buffer, each step using its own `.`
   or `->` operator and the scope where its own type is written, so
   `obj.inner.x.` follows `Inner` inside the class that named it.  The
   definition is taken only when exactly one matches: `b::S obj;` looks at
   `struct S` inside `namespace b`, and an unqualified `S` is looked up where
   it is written — `S obj;` inside `namespace b` means the `b::S` declared
   around it, not the global `struct S`.  A `using b::S;` in an enclosing
   scope, written before the type and outside comments and strings, settles
   the name as that class (inside a function it hides the global class, which
   is valid C++; at namespace scope next to a `struct S` it is ill-formed and
   settles nothing).  Everything else that leaves the name uncertain — a tie
   between definitions, a conflicting `using`, or a `namespace b` reopened in
   another block around the use — is ambiguity rather than missing
   information: the command opens nothing rather than a foreign type and does
   not fall through to member completions;
5. **member completion matching** — only when no declaration is reachable
   (e.g. a field of a class defined in a header; the lookup must have said
   that the buffer knows nothing about the class name, not that it is
   ambiguous).  clangd's completion labels are compared against the member
   lists of the installed container articles (Jaccard score).  Two candidates
   closer than 0.05 to the best score (which must be above 0.45) make the
   command ask instead of guessing, and a cancelled prompt opens nothing.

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
  declaration (`auto v = vector<int>{}` included), where clangd answers
  `provided by <stack>` for standard types.  A local `struct vector` has no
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
stays unresolved, because clangd gives no evidence that it is standard.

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

Same machine (Apple clangd 21.0.0, Emacs 31.1), same installed dataset
(`~/.emacs.d/devdocs`, 6588 articles), `b06ca91` vs this version:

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
  refusal or in the completion prompt instead of a guess.  Typing one more
  character (`foo().p`) makes hover work again.
* A pointer member access only resolves through `->`; `p.` on a pointer is
  rejected rather than treated as the pointee (clangd would not compile it
  either).
* `std::vector<int>::iterator` and other member types are not the container:
  they are skipped instead of being reported as `vector`.
* An alias of an unqualified type name is not confirmed as standard (see
  above); qualify the alias target with `std::`.
* `cpp-devdocs-containers` only matters for the completion step; hover answers
  are accepted for any documented type, whether or not it is listed there.
* C++ only, and the buffer must have a live clangd workspace.

## Tests

Unit tests need neither clangd nor an installed dataset: they build a small
dataset in a temporary directory, feed recorded clangd payloads through an
`lsp-request` stand-in and check the whole resolution chain, the request
counts and the index cache (70 tests, about 3 s).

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
projects (one startup per case, about 20 seconds for the 28 cases) and waits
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
