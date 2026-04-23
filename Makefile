BINDIR      ?= $(HOME)/.local/bin
APP_DIR     ?= $(HOME)/Applications
BUNDLE       = Screenshotter.app
BUNDLE_BIN   = $(BUNDLE)/Contents/MacOS/screenshotter
SRC          = Sources/main.swift
PLIST_SRC    = Contents/LaunchAgent.plist.template
PLIST_DST    = $(HOME)/Library/LaunchAgents/io.sweeney.screenshotter.plist
AGENT_BIN    = $(APP_DIR)/$(BUNDLE)/Contents/MacOS/screenshotter

.PHONY: all install uninstall clean

all: $(BUNDLE_BIN)

$(BUNDLE_BIN): $(SRC) Contents/Info.plist
	@command -v swiftc >/dev/null 2>&1 || \
		{ echo "error: swiftc not found — run: xcode-select --install"; exit 1; }
	mkdir -p $(BUNDLE)/Contents/MacOS
	cp Contents/Info.plist $(BUNDLE)/Contents/Info.plist
	swiftc -O -o $(BUNDLE_BIN) $(SRC)
	codesign -s - $(BUNDLE)

install: $(BUNDLE_BIN)
	# App bundle
	mkdir -p $(APP_DIR)
	rm -rf $(APP_DIR)/$(BUNDLE)
	cp -r $(BUNDLE) $(APP_DIR)/$(BUNDLE)

	# CLI wrapper — remove first so we never follow a stale symlink from a previous install
	rm -f $(BINDIR)/screenshotter
	printf '#!/bin/sh\nexec "%s" "$$@"\n' "$(AGENT_BIN)" > $(BINDIR)/screenshotter
	chmod +x $(BINDIR)/screenshotter

	# LaunchAgent: runs the daemon in your GUI login session
	mkdir -p $(HOME)/Library/LaunchAgents
	sed 's|BINARY_PATH|$(AGENT_BIN)|' $(PLIST_SRC) > $(PLIST_DST)
	launchctl bootout gui/$$(id -u) $(PLIST_DST) 2>/dev/null || true
	launchctl bootstrap gui/$$(id -u) $(PLIST_DST)

	@echo ""
	@echo "Installed: $(APP_DIR)/$(BUNDLE)"
	@echo "Daemon:    loaded as io.sweeney.screenshotter (LaunchAgent)"
	@echo "CLI:       $(BINDIR)/screenshotter"
	@echo ""
	@echo "One-time permission grant:"
	@echo "  System Settings → Privacy & Security → Screen Recording → +"
	@echo "  Add: $(APP_DIR)/$(BUNDLE)"

uninstall:
	launchctl bootout gui/$$(id -u) $(PLIST_DST) 2>/dev/null || true
	rm -f $(PLIST_DST)
	rm -rf $(APP_DIR)/$(BUNDLE)
	rm -f $(BINDIR)/screenshotter

clean:
	rm -rf $(BUNDLE)
