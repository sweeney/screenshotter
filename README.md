# screenshotter

A command-line tool that lets Claude see the screen.

When Claude builds UI it can only read code — it can't see whether the result actually looks right. `screenshotter` gives it eyes: a single command captures the screen as a PNG, writes it to a file, and prints the path. Claude reads the image, describes what it sees, and can iterate on the UI with real visual feedback.

```bash
screenshotter                                      # full screen, auto-named, prints path
screenshotter -o /tmp/shot.png                     # explicit output path
screenshotter --window "swee.net"                  # capture just that window
screenshotter --window "Chrome" --width 1200       # window, downsampled to 1200px wide
screenshotter --display 1                          # specific display (0-based)
screenshotter --scale 0.5                          # half resolution

# capture path into a variable
PATH=$(screenshotter --window "My App")
```

---

## Why this is harder than it sounds

### Problem 1: Screen Recording permission on macOS

macOS requires explicit Screen Recording permission (TCC — Transparency, Consent, and Control) for anything that reads the display. Permission is stored per-application identity. The obvious approach — grant permission to whatever binary runs the capture — breaks immediately because **the `claude` binary is auto-updated frequently**, and each update changes the binary hash, which invalidates the TCC entry. Every Claude update would silently lose screen capture access.

**Solution: a stable helper with its own identity.**

`screenshotter` is a separate compiled binary that never auto-updates. More importantly, it's packaged as a macOS `.app` bundle (`Screenshotter.app`) with a `CFBundleIdentifier` (`io.sweeney.screenshotter`) in its `Info.plist`. TCC tracks permission by bundle ID, not binary hash — so the permission survives rebuilds as long as the bundle ID stays the same. Grant it once; it stays granted.

The `Info.plist` also needs `NSScreenCaptureUsageDescription`. Without it, ScreenCaptureKit refuses to prompt for permission at all on newer macOS.

### Problem 2: SSH sessions can't touch the window server

Claude runs over SSH. SSH sessions are in a different audit session from the GUI login session. ScreenCaptureKit internally calls `SCShareableContent`, which communicates with `screencaptured` — a system daemon that only serves processes in the GUI audit session. Any attempt to call it from an SSH session gets:

```
Could not switch to audit session 0x...: Operation not permitted
```

This is not a permissions problem. It's a session boundary. `launchctl asuser` — the standard tool for crossing that boundary — requires root when called from a different session, so it's not usable here either.

**Solution: a daemon that lives in the GUI session.**

`screenshotter` runs in two modes:

- `--daemon`: listens on a Unix socket (`/tmp/screenshotter-<uid>.sock`). This mode is launched automatically at login as a **LaunchAgent** — which runs in the user's GUI session, where ScreenCaptureKit works.
- client (default): connects to the socket, sends a JSON request, receives the PNG. This mode works from anywhere — SSH, Claude, scripts — because Unix sockets are accessible across session boundaries.

```
SSH session (Claude)               GUI session (LaunchAgent)
──────────────────────             ─────────────────────────
PATH=$(screenshotter --window X)
  │
  └─ connect to socket ──────────► daemon receives request
                                   calls SCScreenshotManager
                                   writes PNG to file
  ◄─ {"ok": true} ───────────────  sends response
  │
  prints file path to stdout
```

### Problem 3: CGDisplayCreateImage is gone on macOS 16

The old, simple `CGDisplayCreateImage` API that's in every screen capture tutorial is marked `unavailable` on macOS 16 (Darwin 25). The replacement is **ScreenCaptureKit**, Apple's modern framework introduced in macOS 12.3.

The relevant API for one-shot captures:
- macOS 14+: `SCScreenshotManager.captureSampleBuffer(contentFilter:configuration:)` 
- macOS 15+: `SCScreenshotManager.captureImage(contentFilter:configuration:)` (returns `CGImage` directly)

The code uses `#available` to pick the right one.

### Problem 4: The symlink/overwrite trap

During development, the install process went through two iterations:

1. First version: `ln -sf <app-bundle-binary> ~/.local/bin/screenshotter` — created a symlink
2. Second version: `printf '#!/bin/sh\nexec ...' > ~/.local/bin/screenshotter` — replaced with a wrapper script

The bug: when `~/.local/bin/screenshotter` is a **symlink**, shell `>` redirection **follows it**. Writing the wrapper script to the symlink path silently overwrote the compiled Swift binary inside the app bundle with shell script text. The result: the wrapper script exec'd itself in an infinite loop, which looked like a hang with no error output.

Fix: `rm -f` the path before writing to it, so the shell always creates a fresh regular file rather than following whatever was there before.

```makefile
rm -f $(BINDIR)/screenshotter
printf '#!/bin/sh\nexec "%s" "$$@"\n' "$(AGENT_BIN)" > $(BINDIR)/screenshotter
```

---

## Usage

```bash
screenshotter                              # capture main display, auto-named file
screenshotter -o PATH                      # write to a specific path
screenshotter --window NAME                # capture a specific window
screenshotter --display N                  # capture display N (0-based)
screenshotter --width N                    # resize output to N pixels wide
screenshotter --scale N                    # resize by factor (e.g. 0.5)
```

The command always writes to a file and prints the path to stdout, so you can capture it:

```bash
PATH=$(screenshotter --window "swee.net" --width 1200)
```

`--window` matches against both window title and app name as a case-insensitive substring. If no window matches, the error lists all available windows to help you find the right name.

`--width` and `--scale` downsample the image before writing, which is useful for reducing the size passed to the model. `--width` takes precedence if both are given.

---

## Installation

Requires Xcode Command Line Tools (`xcode-select --install`).

```bash
make
make install        # installs to ~/Applications, ~/.local/bin, ~/Library/LaunchAgents
```

Then grant Screen Recording permission **once**:

> System Settings → Privacy & Security → Screen Recording → `+` → add `~/Applications/Screenshotter.app`

The LaunchAgent starts automatically at login. After granting permission it will work immediately and survive all future `claude` updates.

### If permission stops working

A stale "denied" TCC entry (from test runs before the permission was granted) can block even an approved app. Reset it:

```bash
tccutil reset ScreenCapture io.sweeney.screenshotter
# then re-grant in System Settings
```

### Rebuild and reinstall

```bash
make clean && make && make install
# restart the daemon:
launchctl bootout gui/$(id -u) ~/Library/LaunchAgents/io.sweeney.screenshotter.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/io.sweeney.screenshotter.plist
```

---

## Project structure

```
Sources/main.swift                  Swift source (daemon + client in one binary)
Contents/Info.plist                 App bundle metadata (bundle ID, usage description)
Contents/LaunchAgent.plist.template LaunchAgent plist template (path substituted at install)
Makefile                            Build, install, uninstall
```

## Daemon logs

```bash
cat /tmp/screenshotter-daemon.log
```
