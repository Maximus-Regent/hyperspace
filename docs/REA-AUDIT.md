# REA audit of the upstream Interspace release

Before forking, the official Interspace v1.0.0 download was checked with
[REA](https://github.com/morluto/rea) 6.10.1 (`rea-agents` on npm) to confirm it matches the public
source. That way the fork starts from code that is the same as what people actually run.

**Input:** `Interspace.dmg` from `github.com/cnrad/interspace/releases/latest`, SHA-256
`95ae279699865bfafcb189c108927e5588dcc57da1116dfe7b0e0321f2af0b3d`, opened read-only. The app was never run.

**Reference:** the same source at `main` (`87c1c34`; after the `v1.0.0` tag, only the README and DMG
artwork changed), built locally with `swift build -c release`.

| Check | Tool | Result |
|---|---|---|
| Signature | `rea inspect-signature`, `codesign -dvv` | Self-signed `interspace local signing`. No Team ID, not notarized. No entitlements. |
| Linked libraries | `rea inspect-macho` on both binaries | **Identical** list: public Apple frameworks (AppKit, SwiftUI, ScreenCaptureKit, ServiceManagement, …) and the Swift runtime. |
| Swift / Objective-C types | `rea inspect-native-dispatch-metadata` on both | **Identical**: 272 type and class names in each. Nothing in the release that the source doesn't have. |
| Private APIs | strings in both binaries | Only `MultitouchSupport.framework`, loaded at runtime for trackpad touches, plus private CGS calls looked up at runtime (`CGSCopyManagedDisplaySpaces` and others, in
`Spaces.swift`) and synthetic Dock gesture events (`CDockSwipe`). Both match the source. |
| Network | strings in both binaries | Only `api.github.com/repos/cnrad/interspace/releases/latest`, used by the updater. **Hyperspace removes the updater**, so it never uses the network. |
| Release exposure | `rea audit-release-exposure` | No source maps, debug companions, or embedded runtimes. |

**Conclusion:** the release binary matches its published source. Hyperspace is built from that source,
plus the changes listed in the README.
