# screenshotter

A command-line tool that lets Claude see the screen.

When Claude builds UI it can only read code — it can't see whether the result actually looks right. `screenshotter` gives it eyes: a single command captures the screen as a PNG, writes it to a file, and prints the path. Claude reads the image, describes what it sees, and can iterate on the UI with real visual feedback.

```bash
screenshotter                                      # full screen, auto-named, prints path
screenshotter -o /tmp/shot.png                     # explicit output path
screenshotter --list                               # list capturable windows
screenshotter --window "swee.net"                  # capture just that window
screenshotter --window "Chrome" --width 1200       # window, downsampled to 1200px wide
screenshotter --display 1                          # specific display (0-based)
screenshotter --scale 0.5                          # half resolution

# capture path into a variable
SHOT=$(screenshotter --window "My App")
```

---

## Why this is harder than it sounds

### Problem 1: Screen Recording permission on macOS

macOS requires explicit Screen Recording permission (TCC — Transparency, Consent, and Control) for anything that reads the display. Permission is stored per-application identity. The obvious approach — grant permission to whatever binary runs the capture — breaks immediately because **the `claude` binary is auto-updated frequently**, and each update changes the binary hash, which invalidates the TCC entry. Every Claude update would silently lose screen capture access.

**Solution: a stable helper with its own identity.**

`screenshotter` is a separate compiled binary that never auto-updates. It's packaged as a macOS `.app` bundle (`Screenshotter.app`) with a `CFBundleIdentifier` (`io.sweeney.screenshotter`) in its `Info.plist`, so it has a stable identity of its own and is unaffected by `claude` updates.

The `Info.plist` also needs `NSScreenCaptureUsageDescription`. Without it, ScreenCaptureKit refuses to prompt for permission at all on newer macOS.

**The signing identity is what makes the grant stick.** TCC records the grant against a code signing requirement, not the bundle ID. With ad-hoc signing (`codesign -s -`) there is no stable identity to record, so TCC falls back to pinning the code directory hash — and every rebuild changes that hash, silently reverting the permission to denied. ScreenCaptureKit then reports the unhelpful `The user declined TCCs for application, window, display capture`.

Signing with a **self-signed code signing certificate** fixes this: TCC records `identifier "io.sweeney.screenshotter" and certificate leaf = H"…"`, which is unchanged by rebuilds. Run `make cert` for the one-time setup; the Makefile picks the identity up automatically and falls back to ad-hoc (with a warning) if it isn't there.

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

### Problem 5: the daemon has no window-server connection

`--window` used to abort the daemon outright:

```
Assertion failed: (did_initialize), function CGS_REQUIRE_INIT, file CGInitialization.c
```

`SCContentFilter(desktopIndependentWindow:)` calls into SkyLight (`SLSGetDisplaysWithRect`), which asserts that the process has already connected to the window server. launchd execs the binary directly rather than going through LaunchServices, so nothing sets that connection up — and `Info.plist` declared `LSBackgroundOnly`, which explicitly says *this process does not talk to the window server*.

The display path only worked by accident: it calls `CGMainDisplayID()` first, which initialises the connection as a side effect. So a fresh daemon captured the screen fine, but the first `--window` call SIGABRT'd — and because the crash killed the process before it could reply, the client just saw `invalid response from daemon`. `KeepAlive` then restarted it, so the failure looked intermittent.

Fix: drop `LSBackgroundOnly`, and initialise the connection explicitly at daemon start.

```swift
_ = CGMainDisplayID()
```

### Problem 6: window captures came back full-screen sized

`SCStreamConfiguration()` defaults to 1920×1080. The window path never set `width`/`height`, so a window was letterboxed into a full-screen-sized canvas instead of cropped to itself. The config now takes its size from the window frame multiplied by the backing scale of the display the window is on, with `scalesToFit = false`.

Window *selection* was also `first(where:)` over an unordered list, which for apps with many surfaces (Finder, browsers) often picked an off-screen or zero-size helper window. Capturing one of those fails with `Failed to start stream due to audio/video capture failure`. Matches are now filtered to plausible windows and ranked: exact app-name match first, then partial app, then title, preferring on-screen normal-layer windows and larger ones.

### Problem 7: enumerate-then-capture is a race

Listing windows and capturing one are two separate round trips to `screencaptured`. A window can be closed, minimised or moved in between, so the capture fails on a handle that was valid moments earlier. A failed capture is retried once, which re-enumerates and so picks up the current state.

The retry is deliberately narrow — only ScreenCaptureKit's own errors, never a denied permission (which fails identically on retry, just slower) and never a no-match (raised in this tool's own error domain). A blanket retry would have masked the crash and mis-selection bugs above rather than exposing them.

---

## Usage

```bash
screenshotter                              # capture main display, auto-named file
screenshotter -o PATH                      # write to a specific path
screenshotter --dir PATH                   # directory for auto-named files
screenshotter --list                       # list on-screen windows
screenshotter --list --all                 # also list background windows
screenshotter --window NAME                # capture a specific window
screenshotter --display N                  # capture display N (0-based)
screenshotter --width N                    # resize output to N pixels wide
screenshotter --scale N                    # resize by factor (e.g. 0.5)
```

The command always writes to a file and prints the path to stdout, so the path is right there in the output — no command substitution needed.

`--list` prints on-screen windows as `app  WxH  title`. Use it to find the name to pass to `--window`; you don't need to trigger a failed match to discover what's available. `--all` adds background windows, which is mostly untitled helper surfaces — useful when the window you want isn't frontmost, noisy otherwise.

`--dir` sets where auto-named shots go, overriding `SCREENSHOTTER_DIR`. It exists so output can be redirected **within a single `screenshotter` invocation**: prefixing a command with `env VAR=... screenshotter` changes the first word of the command, which defeats tool allowlists matching on `screenshotter`. `--dir` keeps the invocation matching.

`--window` matches against both window title and app name as a case-insensitive substring. When several windows match, the most likely one wins: an exact app-name match beats a partial one, which beats a title match, and on-screen normal windows beat background and helper windows. Windows smaller than 40px in either dimension are never selected.

`--width` and `--scale` downsample the image before writing, which is useful for reducing the size passed to the model. `--width` takes precedence if both are given.

### Environment

| Variable | Default | Meaning |
|---|---|---|
| `SCREENSHOTTER_DIR` | `/tmp` | Directory for auto-named shots, so `-o` is optional without landing files in `/tmp`. Created if missing. `--dir` takes precedence. |
| `SCREENSHOTTER_RETENTION_DAYS` | `7` | Auto-named shots older than this are deleted on daemon start and after each auto-named capture. `0` disables pruning. |

Pruning only ever deletes files named `screenshotter_*.png`, so pointing `SCREENSHOTTER_DIR` at a directory containing other files is safe.

Because the daemon is started by launchd it does not inherit your shell environment, so the client resolves `SCREENSHOTTER_DIR` itself and tells the daemon which directory to prune. Setting the variable in your shell profile is enough; you don't need to configure the LaunchAgent.

Relative `-o` paths are resolved against your current directory by the client before being sent — the daemon's own working directory is `/`.

---

## Installation

Requires Xcode Command Line Tools (`xcode-select --install`).

```bash
make cert           # one-time: set up a stable signing identity (prints GUI steps)
make
make install        # installs to ~/Applications, ~/.local/bin, ~/Library/LaunchAgents
```

`make cert` is optional but strongly recommended — without it the build is ad-hoc signed and you have to re-grant Screen Recording after every rebuild.

### Signing: build on the Mac, not over SSH

Once a signing identity exists, **`make` must run in a terminal on the machine's own desktop.** The signing key's Access Control is left at its default, "Confirm before allowing access", so `codesign` has to raise a keychain prompt. An SSH session cannot display one, so signing fails with:

```
Screenshotter.app: errSecInternalComponent
```

The build then falls back to ad-hoc (loudly — it says so), and that fallback silently revokes the Screen Recording grant, because the signature changed. Check which session you're in:

```bash
launchctl managername     # Aqua = GUI session, Background = SSH
```

Everything else — captures, `--list`, restarting the daemon — works fine over SSH. Only signing needs the GUI.

Click **Allow** at the prompt, once per build. Avoid **Always Allow**: it writes `codesign` into the key's ACL permanently, and because an ACL authorises the *calling binary* while any process can invoke `/usr/bin/codesign`, that is close to granting every process access to the key. That matters here specifically — the TCC grant is bound to this certificate, so anything able to sign with it, under this bundle ID, inherits Screen Recording permission.

### If the certificate changes

The grant is bound to the certificate's leaf hash, so deleting and recreating `Screenshotter Signing` invalidates it exactly like an ad-hoc rebuild does. Re-grant once after recreating; rebuilds after that are free again.

A maintenance note on the Makefile: it deliberately looks the identity up with `security find-identity -p codesigning` and **not** `-v`. Unless a self-signed root has been explicitly trusted for code signing, it is reported `CSSMERR_TP_NOT_TRUSTED` and is missing from the "valid identities" list, even though it signs perfectly well. Filtering on `-v` made the build fall back to ad-hoc for no visible reason. Dropping `-v` means setup works whether or not the certificate is trusted.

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

Run this in a terminal **on the Mac itself** — see [Signing](#signing-build-on-the-mac-not-over-ssh):

```bash
make clean && make && make install
# restart the daemon:
launchctl kickstart -k gui/$(id -u)/io.sweeney.screenshotter
```

If you ran `make cert`, the Screen Recording grant carries over and there's nothing else to do. If the build was ad-hoc signed, the changed signature invalidates the grant (see [Problem 1](#problem-1-screen-recording-permission-on-macos)): in System Settings → Privacy & Security → Screen Recording, remove the existing `Screenshotter` entry, add `~/Applications/Screenshotter.app` again, and restart the daemon. `screenshotter` prints these steps itself when it hits the denied state.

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
