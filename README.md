<p align="center"><img src="assets/icon.png" width="128" alt="Hyperspace icon"></p>

# Hyperspace

A personal fork of [Interspace](https://github.com/cnrad/interspace) by cnrad, a fast space switcher for
macOS. It replaces the slow macOS desktop-switch animation with one you choose, or with none. Hyperspace
keeps the transition engine as it is and changes the design around it. It is signed with your own local
identity.

<img src="assets/settings.png" width="680" alt="The Hyperspace settings window">

## Changes from Interspace

**Design**
- **A new settings window.** Transitions are a grid of cards, each with a live preview, a short tagline,
  and a clear selected state. Controls sit in grouped panels (Motion, Behavior) beside the grid instead
  of below it, so the window is wide rather than tall.
- **A live status header** with the app icon, a master on/off switch, and a status line: *Active ·
  Lightweight*, *Waiting for permissions*, or *Off*.
- **A permissions card inside the window.** It shows which of the two permissions are granted and has
  Allow… buttons and a Relaunch button. In Interspace this was only in the menu bar menu.
- **Open at login** is in the window too.
- **A recapture button** in the window ("Recapture Spaces").
- **A better menu bar menu:** a status header, a **Transition** submenu for switching quickly with no
  window, and a "Needs Attention" section when something is missing.
- **A new app icon**, drawn in code by `scripts/make-icon.swift`.

**Input and speed**
- **Palm rejection.** A resting palm, or a resting thumb during a four-finger swipe, no longer cancels the
  swipe or drags the picture. The trackpad's own hand-part labels and the contact shape decide what is a finger.
  See `Sources/Hyperspace/PalmRejection.swift`.
- **Faster start and end.**
  - The picture is ready about 12 ms after touch-down, captured without the island in a single pass.
  - Space-list reads run off the main thread.
  - The fade starts as soon as the live desktop is confirmed.
- **Measurable.** Timing marks in every build, and `scripts/profile.sh` to record and report real swipes.

**Trust and signing**
- **Signed with your own identity**, `Hyperspace Local Signing`. It is kept in its own keychain
  (`~/Library/Keychains/hyperspace-signing.keychain-db`), so your login keychain is not touched.
- **Hardened runtime**, which upstream does not use. Other code cannot be injected into the process
  that holds your Accessibility and Screen Recording permissions.
- **No network access.** The GitHub auto-updater is removed. To update, pull the source and rebuild
  (see below).
- **Its own bundle ID**, `com.maximusregent.hyperspace`. Its permissions and settings are separate from
  Interspace's.
- The upstream release was audited with REA before forking. See [docs/REA-AUDIT.md](docs/REA-AUDIT.md).

## Download

Each [release](../../releases) has `Hyperspace-<version>.zip`: a universal app (Apple silicon and Intel),
signed with the `Hyperspace Local Signing` identity. Unzip it and drag `Hyperspace.app` to Applications.

The identity is self-signed, so the app is not notarized by Apple. The first time you open it, macOS stops
it: open System Settings › Privacy & Security and click **Open Anyway**. On the Mac that has the signing
identity, a downloaded release keeps the permissions of a local build, because the signature is the same.

## Install or update

```sh
./scripts/install.sh
```

The script makes the signing identity (only the first time), builds the app, signs it, installs
`/Applications/Hyperspace.app`, and opens it. Then allow it in **System Settings › Privacy & Security**
under **Accessibility** and **Screen & System Audio Recording**, and click **Relaunch** in the settings
window. If the original Interspace is running, the script quits it, so the two apps don't both take the
swipe.

To take in upstream changes:

```sh
git fetch upstream && git merge upstream/main && ./scripts/install.sh
```

Because the signature stays the same, your permissions survive rebuilds.

To uninstall: `./scripts/uninstall.sh`. It removes the app, its login item, its permissions, its
settings, and its signing keychain. The source folder is not touched.

## Transitions

| Name | What it does |
|---|---|
| macOS Default | Apple's own transition. Hyperspace stays out of the way. |
| Instant | No animation. The next space is there at once. |
| Lightweight | The screens slide and pull back slightly. |
| Magnetic | The screen shrinks and moves aside. The next one moves in and grows. |
| Prism | The spaces are the sides of a prism that turns. |
| Stack | A pile of screens. One slides on top, or off again. |

The tuning values for the gesture and the animation are in `Sources/Hyperspace/Config.swift`.

## Credits

The transition engine, gesture handling, and Dock integration are by
[cnrad](https://github.com/cnrad/interspace) (MIT). `Sources/CDockSwipe/dockswipe.c` adapts code from
[InstantSpaceSwitcher](https://github.com/jurplel/InstantSpaceSwitcher) by jurplel (MIT). See
[LICENSE](LICENSE).
