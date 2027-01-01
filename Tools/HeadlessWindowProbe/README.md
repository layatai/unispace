# macOS headless window parking probe

This standalone tool tests the source side of a UniSpace handoff. It creates a temporary software monitor, moves one existing window onto it via Accessibility, checks that the **same** ScreenCaptureKit stream delivers a complete frame after the move, and restores the window. No peers connect, no input is injected, and no captured pixels are saved or sent. This tool is not part of the app or its release build.

Run from a signed-in, unlocked macOS 14+ desktop with an active physical primary display. Start with a disposable titled window whose contents keep changing (for example, a spare Terminal window showing a running clock). Save your work first. Grant Screen Recording and Accessibility to the terminal launching the probe in System Settings → Privacy & Security, then relaunch it. Some macOS versions may show the probe binary itself in those lists.

```bash
probe=$(Tools/HeadlessWindowProbe/build.sh)
"$probe" --self-test       # geometry checks; does not change the desktop
"$probe" --check-display   # create/remove the monitor without touching a window
"$probe" --list            # list visible windows and their IDs
"$probe" --window 123      # replace 123 with the ID of the disposable window
```

To provision the monitor for a [UniSpace Debug handoff](../../Docs/SeamlessWindowImplementation.md#run-the-headless-development-preview), run `"$probe" --hold-display` and use the printed UUID. Keep the holder running until all parked windows have returned.

A successful run confirms the window moved, a fresh frame arrived, the original frame was restored, and the virtual monitor disappeared. A static window may stop producing complete frames and cause a timeout. The probe refuses ambiguous Accessibility matches, overlapping or mirrored displays, and windows too large to park without resizing.

Ctrl-C and SIGTERM request cleanup. Do not use `kill -9`, sleep, switch Spaces, change display settings, or move the selected window during the test. If the process crashes or the display disappears, the probe cannot guarantee restoring the original frame. The temporary monitor is part of the existing login session, so focus and the pointer are still shared.

References: [Yomado](https://github.com/chekusu/yomado) for window parking and [Chromium’s virtual display utility](https://chromium.googlesource.com/chromium/src/+/main/ui/display/mac/test/virtual_display_util_mac.mm) for the private Core Graphics interface. It can break on macOS updates.
