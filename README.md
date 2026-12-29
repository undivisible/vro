# vro

A small `micro`-inspired terminal text editor written in V.

<0.5MB binary • compiles in ~0.4s

![vro screenshot](media/vro.png)

## Features

- Open multiple files from argv
- Split files into left/right/top/bottom panes
- Insert and delete text
- Arrow/home/end/page navigation
- Save with `Ctrl-S`
- Incremental search with `Ctrl-F`
- Command bar with `Ctrl-E`
- Line numbers in the left gutter
- Dirty-file quit protection with `Ctrl-Q`
- Gutter mark rendering is present; live git detection is deferred
- Micro-style **YAML** syntax highlighting (V regex engine; see `syntax/`)

## Run

```sh
v -gc none run . [file ...]
```


## Build

```sh
v -gc none -prod -o vro .
./vro [file ...]
```

## Test

```sh
v -gc none test .
```

Plain `v test .` can fail with a missing `<gc.h>` when Boehm GC development headers are not installed. This repo is checked in CI with `-gc none`, so prefer that for local runs too.

## CLI (no TTY)

For scripts, CI, and quick checks, `vro` exits before touching the terminal when you pass:

- `-version` or `--version` — print version and exit
- `-h`, `-help`, or `--help` — print usage and exit

Example: `./vro -version`

**Benchmark** (optional, needs [hyperfine](https://github.com/sharkdp/hyperfine)—install with `wax install hyperfine`, your OS package manager, or the upstream instructions): `bash scripts/bench-cli.sh` compares `vro -version` vs `micro -version`.

## Syntax highlighting

Syntax rules load dynamically from YAML files named `<name>.yaml`, where `<name>` follows micro bundle names (`v`, `go`, `rust`, `cpp`, …) inferred from the file extension, or the extension without the dot if unknown (e.g. `nim.yaml` for `.nim`). Lookup order is `VRO_SYNTAX_DIR`, local `./syntax`, installed syntax dirs, `~/.local/share/vro/syntax`, then `~/.config/vro/syntax`. Same schema as below. Rules are a **subset** of [micro](https://github.com/micro-editor/micro/tree/master/runtime/syntax) YAML: `filetype`, `detect.filename`, and ordered `rules` of `- group: "regex"` patterns plus simple `- group:` / `start:` / `end:` / `skip:` regions. Region rules continue across newlines (e.g. `/* … */`). Patterns use V’s `regex` module (not PCRE); `\\b` word boundaries are emulated for identifier-aware rules and color only the word core of mixed matches like `name(`. Disable with `NO_COLOR` or `VRO_NO_HL=1`; `VRO_FORCE_COLOR=1` overrides `NO_COLOR`. Run `:syntax` in the command bar to see which syntax file loaded.

## Install

**One-liner (release tarball, needs checksum on asset)**

```sh
curl -fsSL https://raw.githubusercontent.com/undivisible/vro/main/install.sh | bash
```

Clone install (builds with `v` in `PATH`): run `./install.sh` from the repo root.  
`VRO_USE_RELEASE=1`, `VRO_VERSION=v1.0.0`, `VRO_INSTALL_DIR=…`, `VRO_NO_VERIFY=1` supported (see `install.sh`).

**Shell completions** (optional): copy `contrib/completions/vro.{bash,zsh,fish}` into your shell’s completion path.

**Prebuilt (GitHub Releases)**

Tarballs and `*.sha256` files are attached to each `v*` tag (see [`.github/workflows/release.yml`](.github/workflows/release.yml)). Verify with `shasum -a 256 -c vro-<platform>.sha256`, unpack, put `vro` on your `PATH`.

**Wax (recommended)**

```sh
wax tap undivisible/tap
wax install vro
```

**Homebrew (alternative)**

The [homebrew-tap](https://github.com/undivisible/homebrew-tap) formula tracks the same release tarballs and `sha256` values as Wax; use it if you standardize on `brew` instead of `wax`.

```sh
brew tap undivisible/tap https://github.com/undivisible/homebrew-tap
brew install vro
```

After you publish a release tag (e.g. `v1.0.0`), refresh the tap: `./scripts/print-release-shas.sh v1.0.0`, then paste the `sha256` values into `../homebrew-tap/Formula/vro.rb`. Do not point the formula at a tag until the release assets exist, or installs will 404.

## Keybindings

- `Ctrl-S`: save file
- `Ctrl-Q`: quit (if unsaved: three presses to force quit; wheel/mouse no longer resets the counter)
- `Ctrl-F`: search
- `Ctrl-E`: command bar
- `Ctrl-N`: insert a unique match or show a completion list. Use Up/Down or `Ctrl-N` to select, Tab or Enter to insert, and Esc to cancel.
- `Ctrl-C` / `Ctrl-X` / `Ctrl-V`: copy, cut, and paste with the system clipboard, falling back to vro's internal clipboard
- `Ctrl-Z` / `Ctrl-Y`: undo and redo
- `Tab`: expand an Emmet abbreviation when configured, expand a lone HTML tag, or indent with spaces
- In `.v` and `.vsh` files, typing `(`, `[`, `{`, `'` or `"` inserts its partner. Type the closer to step over it or press Backspace inside an empty pair to remove both.
- `Backspace` / `Delete`: delete character, or delete selected text
- `Ctrl-Delete`: delete next word
- `Ctrl-W` / `Option-Delete`: delete previous word
- `Ctrl-U`: delete to the start of the line
- `Shift-Arrows`: extend selection when the terminal sends shifted arrow keys
- `Enter`: new line
- Mouse: terminals with SGR mode (most modern terminals): left click moves cursor; drag selects text; double-click selects word; triple-click selects sentence; wheel scrolls (`VRO_NO_MOUSE=1` disables)

## Optional Emmet expansion

Press `Ctrl-E`, type `emmet`, and press Enter. On macOS and Linux, vro uses [Bun](https://bun.sh) to install the pinned [Emmet](https://github.com/emmetio/emmet) package in `$XDG_DATA_HOME/vro` (default `~/.local/share/vro`). This runs in the background and applies to future sessions. Run `emmet` again to check readiness. Opening a file or pressing Tab never installs packages.

Type `ul>li.item$*3` and press Tab to create a list with three numbered classes. In a `.css` file, `m10` expands to `margin: 10px;`. The cursor lands in the first field or at the end. Ctrl-Z undoes the whole expansion.

Supported files: HTML, HTM, JSX, TSX, CSS, SCSS, Less, Sass and Stylus. Set `VRO_EMMET` to an empty string to disable expansion or to an absolute path to override the installed adapter. Only use a trusted executable. It receives the syntax and the current line up to the cursor without leading indentation (1024-byte input limit). It returns the expanded text with one `0x01` byte marking the cursor. On failure, timeout (500 ms), or output of 4096 bytes or more, Tab expands a lone HTML tag or indents as usual.

## Local language servers

On macOS and Linux, `Ctrl-N` automatically looks for Bun and a matching local language server in absolute directories on `PATH`. Opening files and typing do not start servers. To check detection without sending text, press `Ctrl-E` and enter `lsp`. Nothing is installed automatically.

vro looks for `clangd` (C, C++ and Objective-C), `typescript-language-server` (JS/TS including JSX and TSX), `pyright-langserver` (Python), `v-analyzer` (V/VSH), `gopls` (Go), `rust-analyzer` (Rust), `zls` (Zig), `lua-language-server` (Lua), `vscode-html-language-server` (HTML) and `vscode-css-language-server` (CSS, SCSS and Less).

Use trusted servers: `Ctrl-N` sends the current buffer, including unsaved text, to the server. The first request starts a server in the background. Later requests reuse it and send the latest text. Switching files, changing the LSP setting, running `lsp off` or quitting stops the server.

Browsing the list leaves the text unchanged until you accept a match. Typing or moving discards pending results. If Bun or the server is missing, the server fails, returns no matches or takes over five seconds, vro tries buffer words. Only plain identifiers are supported, without snippets, imports or other edits.

## Command Bar

Press `Ctrl-E`, then type a command:

- `emmet` installs or checks the optional Emmet adapter
- `lsp` shows the server, `lsp off` uses only buffer words, and `lsp auto` restores detection for this buffer
- `lsp <server> [args]` overrides detection, e.g. `lsp pylsp`. Arguments are separated by whitespace, without shell expansion.
- `open <path>` or `o <path>` (`open!` / `o!` discards unsaved changes)
- `right <path>` / `left <path>` / `top <path>` / `bottom <path>` opens a file in a split
- `buffer <n|path>` or `b <n|path>` switches the active pane to an open buffer
- `bnext` / `bn` and `bprev` / `bp` cycle buffers in the active pane
- `close` closes the active split pane
- `git refresh` reports that live git gutter refresh is disabled
- `write` / `w` / `save` (or pass a path: `write <path>`)
- `saveas <path>`
- `find <text>` (or just `find` for interactive search)
- `goto <line>` or `g <line>`
- `quit` / `q` / `exit` / `x` (or `quit!` / `exit!` / `x!` to discard)
- `wq` — save and quit
- `help`

Terminal panes are not implemented yet; commands such as `top zsh` report that limitation instead of starting a shell.

## License

[MPL 2.0](LICENSE). Optional user syntax YAML may mirror micro’s MIT-licensed definition layout; vro ships its own highlighter, not micro’s Go engine.
