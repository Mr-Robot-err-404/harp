BIN        = harp
SHIM       = platform/macos.o
FRAMEWORKS = -Wl,-framework,Cocoa,-framework,ApplicationServices,-framework,CoreGraphics,-framework,CoreFoundation,-framework,Carbon

INSTALL_BIN   = /usr/local/bin/harp
PLIST_ID      = com.mr_robot.harp
PLIST_SRC     = $(PLIST_ID).plist
PLIST_DEST    = $(HOME)/Library/LaunchAgents/$(PLIST_ID).plist
GUI_SESSION   = gui/$(shell id -u)
SIGN_NAME     = harp-local-signing
SIGN_KC       = $(HOME)/Library/Keychains/harp-signing.keychain-db
SIGN_KC_PASS  = harp

$(BIN): $(SHIM) *.odin $(SIGN_KC)
	odin build . -out:$(BIN) -extra-linker-flags:"$(FRAMEWORKS)"
	security unlock-keychain -p $(SIGN_KC_PASS) $(SIGN_KC)
	codesign --force --keychain $(SIGN_KC) --sign "$(SIGN_NAME)" --identifier $(PLIST_ID) --options runtime $(BIN)

$(SHIM): platform/macos.m platform/api.h
	clang -c -fobjc-arc -w platform/macos.m -o $(SHIM)

$(SIGN_KC):
	./scripts/signing.sh

install: $(BIN) $(PLIST_SRC)
	rm -f $(INSTALL_BIN)
	cp $(BIN) $(INSTALL_BIN)
	cp $(PLIST_SRC) $(PLIST_DEST)
	-launchctl bootout $(GUI_SESSION)/$(PLIST_ID) 2>/dev/null
	@for i in 1 2 3 4 5 6 7 8 9 10; do \
		launchctl print $(GUI_SESSION)/$(PLIST_ID) >/dev/null 2>&1 || break; sleep 0.3; \
	done
	launchctl bootstrap $(GUI_SESSION) $(PLIST_DEST)
	@echo "[harp] installed and running"

uninstall:
	-launchctl bootout $(GUI_SESSION)/$(PLIST_ID)
	rm -f $(PLIST_DEST) $(INSTALL_BIN)
	@echo "[harp] uninstalled"

reinstall: uninstall install

restart:
	launchctl kickstart -k $(GUI_SESSION)/$(PLIST_ID) 2>/dev/null || launchctl bootstrap $(GUI_SESSION) $(PLIST_DEST)

status:
	@launchctl print $(GUI_SESSION)/$(PLIST_ID) 2>/dev/null | grep -E "^\s+(state|pid|last exit code) =" || echo "[harp] not loaded"
	@codesign -d -r- $(INSTALL_BIN) 2>&1 | tail -1
	@tail -5 /tmp/harp.log 2>/dev/null

clean:
	rm -f $(BIN) $(SHIM)

.PHONY: install uninstall reinstall restart status clean
