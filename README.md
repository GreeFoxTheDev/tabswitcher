# TabSwitcher

A keyboard-driven window manager for macOS.

[Website](https://greefoxthedev.github.io/tabswitcher/)

## Build

```bash
git clone https://github.com/GreeFoxTheDev/tabswitcher.git
cd tabswitcher
./Scripts/build-app.sh release
open build/TabSwitcher.app
```

Requires macOS 14+ and Accessibility permission.

## Shortcuts

| Shortcut | Action |
| --- | --- |
| `⌥Z` | Toggle management mode |
| `⌥H` / `⌥L` | Focus left / right |
| `⌥⇧H` / `⌥⇧L` | Move window left / right |
| `⌥⇧=` / `⌥⇧-` | Grow / shrink window |
| `Esc` | Exit and restore (optional, off by default) |
