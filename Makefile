BINDIR      ?= $(HOME)/.local/bin
APP_DIR     ?= $(HOME)/Applications
BUNDLE       = Screenshotter.app
BUNDLE_BIN   = $(BUNDLE)/Contents/MacOS/screenshotter
SRC          = Sources/main.swift
PLIST_SRC    = Contents/LaunchAgent.plist.template
PLIST_DST    = $(HOME)/Library/LaunchAgents/io.sweeney.screenshotter.plist
AGENT_BIN    = $(APP_DIR)/$(BUNDLE)/Contents/MacOS/screenshotter

# Screen Recording permission is pinned to the code signature. Ad-hoc signing (-)
# has no stable identity, so TCC pins to the code hash and every rebuild revokes the
# grant. Signing with a self-signed code-signing certificate instead pins to the
# certificate, which survives rebuilds. `make cert` explains how to create one.
CERT_NAME   ?= Screenshotter Signing
# No -v: a self-signed root is reported CSSMERR_TP_NOT_TRUSTED and so is absent from
# the "valid identities" list, but it signs perfectly well. Requiring -v here made
# the build fall back to ad-hoc without saying so.
SIGN_ID      = $(shell security find-identity -p codesigning 2>/dev/null \
                 | grep -F '"$(CERT_NAME)"' | head -1 | awk '{print $$2}')
CODESIGN_ID  = $(if $(SIGN_ID),$(SIGN_ID),-)

.PHONY: all install uninstall clean cert

all: $(BUNDLE_BIN)

$(BUNDLE_BIN): $(SRC) Contents/Info.plist
	@command -v swiftc >/dev/null 2>&1 || \
		{ echo "error: swiftc not found — run: xcode-select --install"; exit 1; }
	mkdir -p $(BUNDLE)/Contents/MacOS
	cp Contents/Info.plist $(BUNDLE)/Contents/Info.plist
	swiftc -O -o $(BUNDLE_BIN) $(SRC)
	@if [ "$(CODESIGN_ID)" != "-" ] && codesign --force -s $(CODESIGN_ID) $(BUNDLE) 2>/dev/null; then \
		echo "signed with '$(CERT_NAME)' — Screen Recording grant survives rebuilds"; \
	else \
		codesign --force -s - $(BUNDLE); \
		echo ""; \
		if [ "$(CODESIGN_ID)" != "-" ]; then \
			echo "warning: '$(CERT_NAME)' could not sign (errSecInternalComponent);"; \
			echo "         fell back to ad-hoc. See 'make cert'."; \
		else \
			echo "note: signed ad-hoc — run 'make cert' for a stable signing identity."; \
		fi; \
		echo "      Screen Recording must be re-granted after this build."; \
	fi

cert:
	@if [ -n "$(SIGN_ID)" ]; then \
		echo "Signing identity '$(CERT_NAME)' is present — builds already use it."; \
	elif security find-certificate -c "$(CERT_NAME)" >/dev/null 2>&1; then \
		printf '%s\n' \
		"Certificate '$(CERT_NAME)' exists, but its private key is not reachable" \
		"from this session — signing fails with errSecInternalComponent." \
		"" \
		"This is what happens over SSH: the login keychain can't prompt for access." \
		"Run the build once from a terminal in the Mac's GUI session:" \
		"" \
		"  cd $(CURDIR) && make clean && make && make install" \
		"" \
		"Click 'Always Allow' when macOS asks about the signing key. Later builds" \
		"over SSH will then work without prompting."; \
	else \
		printf '%s\n' \
		"No '$(CERT_NAME)' identity found. Create one (one-time, GUI required):" \
		"" \
		"  1. Open Keychain Access" \
		"  2. Menu: Keychain Access -> Certificate Assistant -> Create a Certificate..." \
		"  3. Name:            $(CERT_NAME)" \
		"     Identity Type:   Self Signed Root" \
		"     Certificate Type: Code Signing" \
		"  4. Create, then Done" \
		"" \
		"Then re-run 'make && make install' and grant Screen Recording once more." \
		"Every rebuild after that keeps the grant."; \
	fi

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
