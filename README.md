# wkview.el

Native macOS `WKWebView` buffers for Emacs NS via a dynamic module — no `--with-xwidgets` build required.

Each Emacs buffer owns a `WKWebView` positioned directly from `window-inside-pixel-edges`, so splits, resizes, popups, and workspace switches stay aligned.

## Requirements

- macOS 12.3+
- Graphical macOS NS Emacs 28.1+ built with dynamic modules (`--with-modules`)
- Xcode Command Line Tools (`clang`, `make`)

## Installation

### Doom Emacs

In `packages.el`:

```elisp
(package! wkview
  :recipe (:host github
           :repo "regadas/wkview.el"
           :files (:defaults "Makefile" "*.m")))
```

In `config.el` (optional — commands are autoloaded automatically):

```elisp
;; Make wkview the default browse-url browser
(setq browse-url-browser-function #'wkview-browse-url-other-window
      browse-url-secondary-browser-function #'wkview-browse-url-external
      browse-url-new-window-flag t)
```

`wkview-module.dylib` compiles automatically on first use (controlled by `wkview-auto-compile`) and rebuilds when `wkview-module.m` changes. You can also rebuild manually with `M-x wkview-compile-module`, or in the package directory:

```sh
make
```

Pass `EMACS_INCLUDE=/path/to/include` if `emacs-module.h` is not in a standard location.

## Keybindings (`wkview-mode`)

| Key | Action |
| --- | --- |
| `i` / `RET` | Focus WebKit view for page input |
| `ESC` / `C-g` / `` C-` `` | Blur WebKit view back to Emacs |
| `j` / `k` / `C-d` / `C-u` | Scroll down / up / half-page |
| `g g` / `G` (`<` / `>`) | Scroll top / bottom |
| `H` / `L` (`[` / `]`) | History back / forward |
| `r` | Reload |
| `g` / `g o` / `O` | Go to URL |
| `t` | Open URL in a new session |
| `+` / `-` / `0` | Zoom in / out / reset |
| `y` / `w` | Copy current URL |
| `o` | Open current URL in external browser |
| `/` | Find in page (`wkview-find`) |
| `n` / `N` (evil) or `C-s` / `C-r` | Next / previous find match (`wkview-find-next` / `wkview-find-previous`) |
| `q` | Quit window |

Use `M-x wkview-find-clear` (or search for an empty string) to clear the find highlight. In non-evil `wkview-mode`, `n`/`p` remain bound to scrolling.

While focused in the page, standard macOS `Cmd` shortcuts (`c`, `v`, `x`, `a`, `z`, `Shift-z`, `r`, `[`, `]`, `+`, `-`, `0`) work as expected.

## Configuration

### Web Inspector

Web Inspector support is enabled by default on macOS 13.3+ (`wkview-inspectable` is `t`), allowing Safari's Develop menu to inspect `wkview` sessions. Toggle it per buffer with `M-x wkview-toggle-inspectable`.

### Downloads

File downloads are handled automatically via `WKDownloadDelegate` and saved into `wkview-download-directory` (default `"~/Downloads"`). Existing files are never overwritten; conflicting names are deduplicated as `name (1).ext`, `name (2).ext`, etc.

### Cookie Profiles

Each `wkview` buffer can use the default persistent store (`nil`), an ephemeral incognito store (`'ephemeral`), or an isolated named persistent store (any non-empty string, requires macOS 14.0+):

- `wkview-default-profile` — default profile for `wkview-browse-url` and `wkview-browse-url-other-window`.
- `M-x wkview-browse-url-ephemeral` — open a URL in a non-persistent incognito session (shown as `WKView[INC]` in the mode line).
- `M-x wkview-browse-url-profile` — open a URL in a named persistent profile (shown as `WKView[<name>]` in the mode line).

Buffer reuse only matches existing buffers with the same profile.

### User Scripts, Custom CSS, and Content Blocking

Global content configuration applies to all new and existing `wkview` sessions:

- `wkview-user-scripts` — list of JavaScript strings, `.js` file paths, or plists `(:source "..." :file "/path/to/script.js" :at document-start|document-end :all-frames nil|t)`.
- `wkview-user-stylesheets` — list of CSS strings or `.css` file paths injected safely at document start.
- `wkview-content-block-rules` — WebKit Content Blocker JSON rules as a file path, raw JSON string, rule vector, or list of files/JSON arrays merged into one rule list.

Configuration is applied automatically on module load if any of the three variables is non-nil; call `M-x wkview-reload-content-config` to re-apply changes live. Reloaded user scripts and stylesheets take effect on the next navigation or page reload.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
