# Seamless windows: macOS preview

This branch implements a one-window Mac-to-Mac streaming preview. It is **not yet the complete seamless-window product** described in the roadmap in PR #42. Do not release it as fully working until the validation and remaining implementation below are complete.

## Using the preview

1. Build this branch on two paired Macs running macOS 14 or later.
2. Open **Seamless Windows** in the sidebar on both Macs and enable sharing. Link an edge between the Macs in **Displays**.
3. Grant Accessibility and Screen Recording on the source Mac. Grant Input Monitoring on both Macs for edge dragging. Reopen UniSpace if macOS requires it.
4. Drag the source window by its title bar to a linked edge using that Mac's local mouse or trackpad. Release while the destination name is shown. Move away from the edge or press Escape to cancel the handoff. The menu-bar **Move Window to Mac** command also works.
5. The destination automatically opens a resizable window near the linked edge as soon as it has a usable video frame. Drag its title area normally to reposition it, or click inside it to interact with the source app.
6. To end sharing, drag the destination window by its title area back to the source edge. Closing it, choosing **Bring All Windows Home**, and pressing Control Option Command Escape inside the window also end sharing.

The source app keeps running on its original Mac. Closing the proxy never closes the source application. Standard builds leave the source window visible; the development preview below can park it. Destination resizing scales the presentation; it does not resize the source application — an earlier attempt to do this by simulating a corner-drag on the source's real desktop was pulled after it closed the shared window on the receiver, since a synthetic drag at computed screen coordinates has no way to confirm it grabbed the right control. Resizing the source ends the session so input cannot use stale geometry. Clipboard and file transfer continue through their existing features.

## Architecture and bounds

- Domain: opaque window identity, validated input/geometry, presentation epoch, control messages, bounded H.264 access units. Native handles never cross the network.
- Application: source-authoritative presentation state, monotonic 25-second lease deadline (generous enough for a cold Tailscale/WAN handshake, not just LAN), acceptance, renewal, expiry, stale-frame and replay rejection. Every new presentation has a new epoch.
- Infrastructure: ScreenCaptureKit single-window capture, VideoToolbox H.264 encoder, AVSampleBufferDisplayLayer hardware decoding, native NSWindow, CGWindowList-based selection and PID-targeted `CGEvent` input (no AX — this app's sandbox denies mach-lookup to `com.apple.axserver`), and encrypted connections.
- App: opt-in in the sidebar, menu-bar quick-move, automatic receiver acceptance, status, and return-home actions. The edge gesture observes the native drag and checks that the same window moved without resizing. An armed drag bypasses KVM edge switching, but its mouse events still reach macOS. A fresh ScreenCaptureKit lookup matches the locally grabbed window by native ID and process. The authenticated offer carries an optional display ID and drop position for the receiver.

Control uses TCP 61343 (`_unispace-win._tcp`); video uses TCP 61344 (`_unispace-vid._tcp`). These do not share the existing input, clipboard, or file-transfer queues. Discovery uses Bonjour; a stored direct address is used when no Bonjour route exists. Both endpoints must use this preview protocol; Windows and Linux are not offered as destinations.

Each connection authenticates the workspace, peer ID, lane and a random nonce with the existing workspace key. Directional HKDF-SHA256 keys bind both nonces, IDs, workspace and lane. ChaCha20-Poly1305 protects framed messages and monotonic replay counters. This inherits the existing workspace trust model: all devices holding the workspace key share that trust boundary.

Queues are bounded: up to 64 small control messages, one video send, one encode callback, three capture buffers, and four connections per service. Frame bytes are limited to 2 MiB, control messages to 16 KiB, parameter sets to 4 KiB each, dimensions to 4096 and total pixels to 4096 × 2160. Capture is initially capped at 1920 × 1080 and 30 FPS. A dropped encoded unit forces a keyframe; the receiver rejects dependent frames after a sequence gap. A stalled send closes after two seconds. TCP head-of-line blocking remains a limitation; these bounds do not establish the 80 ms latency goal.

Only a locally selected CG window matched by native ID, owner process and geometry accepts input. The service checks the presentation epoch, intended peer and local lease deadline before applying input. Keyboard/mouse state is released on focus loss, return home and disconnect. Local source keyboard/mouse interaction, source minimization/closure, system sleep, capture failure, or lease expiry ends sharing. Reconnect requires a fresh explicit offer and acceptance. No frames, window titles or clipboard contents are written to logs.

## Headless display investigation

Osota's `internal/remotedesktop/x11_linux.go` launches allowlisted apps on a private Xvfb display and uses XComposite/XTEST for capture and input. Its Wayland preview also starts apps inside a private compositor. In both, dragging moves the viewer's window, not the source app or its process. A separate X server or compositor does not adopt windows already running on another display server.

The Debug preview parks the exact approved window on a **source-side extended display** after the peer accepts. It excludes the reserved display from workspace topology, captures only the moved window, and restores its position on return, disconnect, timeout, or startup failure. The destination does not show an empty proxy while waiting for video. Closing the proxy never closes the native app.

### Run the headless development preview

1. On the source Mac, run `probe=$(Tools/HeadlessWindowProbe/build.sh)` and `"$probe" --hold-display`. Keep it running. Use macOS Displays to place the new monitor on an edge not used for handoff. Note the printed display UUID. The [probe](../Tools/HeadlessWindowProbe/README.md) uses the same private API as [Yomado](https://github.com/chekusu/yomado); UniSpace itself does not create the display.
2. Quit the installed UniSpace on the source and build a separate, local Debug copy. This **test copy is unsandboxed** because the shipping sandbox prevents the Accessibility calls that move other apps' windows. Do not install it over the release app or distribute it. It may need fresh permissions and pairing, and does not test clipboard/file-provider entitlements.

   ```bash
   build=$(mktemp -d)
   xcodebuild -scheme UniSpace -configuration Debug -destination 'platform=macOS' \
     -derivedDataPath "$build" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- \
     DEVELOPMENT_TEAM= CODE_SIGN_ENTITLEMENTS= build
   UNISPACE_PARKING_DISPLAY_UUID='paste-the-printed-uuid' \
     "$build/Build/Products/Debug/UniSpace.app/Contents/MacOS/UniSpace"
   ```

3. Give the source test copy Screen Recording, Input Monitoring, and Accessibility permissions. Enable sharing on both Macs and link their physical displays. Drag a disposable window to the linked edge. Confirm the window disappears locally only after acceptance, renders on the peer, and returns to its pre-drag position when dragged home or closed. Repeat with the peer disconnected and with the display holder stopped unexpectedly. Return parked windows before stopping the holder normally.

The preview still uses the source login session's focus and pointer. It can move the source cursor for remote clicks; it is not a separate desktop session. A force-quit or system crash can bypass restoration. This path is Debug-only and requires explicit configuration. Standard builds are unchanged.

## Remaining implementation

- Validate headless drag, input, and recovery on two physical Macs, then choose a shipping strategy for display provisioning and window management without unsandboxing the main app.
- Dragging with injected KVM input, multi-window ownership, and moving an existing proxy to a third Mac.
- Source resize acknowledgements, dynamic capture geometry, mixed-DPI changes, and reliable child-window/menu/dialog groups.
- Datagram/QUIC media with explicit pacing, congestion response, frame-age metrics, and bounded decoder acknowledgement; measure whether the preview TCP route meets any LAN target.
- Windows capture/proxy/input implementation and portable media/control interoperability. The current property-list payload is macOS-only.
- Full IME/text composition, accessibility representation of remote content, custom title bars, protected/elevated content, and global shortcut policy.

## Validation gates

The new macOS workflow regenerates the project, compiles the app, runs the lease/protocol tests and builds a universal release. Existing full-suite workflows remain required. CI cannot establish that ScreenCaptureKit, macOS permissions, remote input, or the two-device UX work correctly.

Before accepting the feature, record results on two physical Macs for: first frame and p95 glass-to-glass latency; sustained 1080p/30; CPU, memory and bandwidth; typing/click/drag/scroll; local interruption and emergency stop; held-input disconnect; sleep; source close/minimize; simultaneous offers; rejected offers; malformed/authentication failures; app relaunch; LAN and direct/Tailscale routing; resize and display-scale changes; large file transfers while controlling the window; and permission revocation.

For edge dragging, verify both directions with the Macs side by side and with vertically linked displays. Check destination placement on a secondary monitor, cancellation before release, an unlinked edge, a physical neighbor display, and a peer with sharing turned off. Drag the proxy home and verify that a second drag can start a new session.

**Build 52 deployment (2026-12-03):** The signed, notarized universal app launched from `/Applications` on both test Macs, with matching main binary and infrastructure framework hashes. Window-sharing ports were listening on both machines. Computer Use confirmed all required source permissions and the link from the Samsung LS27D70xE’s left edge to Fox’s built-in display’s right edge. Its app-targeted Calculator drag did not start a session; it could not verify that the pointer reached the physical edge. This is not a pass or evidence that a physical drag fails. To close the gate, drag Calculator to that edge with a mouse or trackpad, release when Fox’s name appears, confirm live Calculator content on Fox, then drag it back and confirm the session clears. Build 52 does not include headless parking.

Target p95 LAN latency is below 80 ms with no regression in existing pointer/control handling. These are targets, not measured results. Full seamless-window milestone acceptance remains open.
