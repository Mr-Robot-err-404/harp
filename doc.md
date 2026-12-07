# commands

build / install / control
make install
make restart
make status

disable stage manager
defaults write com.apple.WindowManager GloballyEnabled -bool false

stop/start daemon
launchctl unload ~/Library/LaunchAgents/com.mr_robot.harp.plist
launchctl load ~/Library/LaunchAgents/com.mr_robot.harp.plist
launchctl bootout gui/$(id -u)/com.mr_robot.harp 2>&1

Restart the daemon:
launchctl bootout gui/501/com.mr_robot.harp && launchctl bootstrap gui/501 ~/Library/LaunchAgents/com.mr_robot.harp.plist

logs
tail -f /tmp/harp.log

open accessibility pane
open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"

# signing

Accessibility grants are keyed to the binary's designated requirement.
Ad-hoc signatures pin it to the cdhash, so every rebuild revokes the grant.
harp is signed with a self-signed cert in a dedicated keychain:

  ~/Library/Keychains/harp-signing.keychain-db  (password: harp)
  identity: harp-local-signing
  requirement: identifier "com.mr_robot.harp" and certificate leaf = H"..."

./scripts/signing.sh recreates it on a new machine (make does this automatically).
A new cert means one re-grant of Accessibility.

# native fullscreen

Native fullscreen puts the window on its own Space. Switching Spaces always
animates and no public setting disables it. harp exits native fullscreen on
the target window before filling it, so after the first switch it snaps.

# private apis

SkyLight symbols are resolved at runtime via dlsym. If an OS update removes
one, harp logs it to /tmp/harp.log and falls back to public APIs.
