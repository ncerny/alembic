<!-- markdownlint-disable-file -->
# Research: saving shared-screen slides

How an existing product captures shared screens, and what Alembic takes from it. The plan is in `plan.md`
in this folder.

## How Granola does it

Source: static inspection of Granola 7.907.0 on macOS, on 2026-12-07. The app was not run or instrumented,
so everything below is read from the shipped binaries and bundled code, not observed at runtime.

### Share detection: Accessibility

* A bundled Swift library, `libThirdPartyMeetingAutomationBridge.dylib`, contains types named
  `ScreenShareAXMonitor`, `ScreenShareAXDetector` and `ScreenShareAXTreeReader`.
* It emits a `screen-share-state` event per provider (`meet`, `zoom`, `teams`) with `shareActive`,
  `sharer` (`self` or `other`) and
  `captureTarget {ownerProcessId, windowId, windowFrame, surfaceFrame}`.
* Granola captures only when exactly one share is active and the sharer is not the user.

### Capture: one-shot window screenshot, never a stream

* `screen_capture.node` calls `SCScreenshotManager captureImageWithFilter:configuration:completionHandler:`
  with `SCContentFilter initWithDesktopIndependentWindow:`, cursor and shadows off.
* It crops to the surface frame and encodes with ImageIO.
* It imports no `SCStream` start or stop symbols.
* Interval: 10 s.

### Change detection

1. The capture is shrunk to 320x176 grayscale and split into 8x8 blocks. A block changed if its mean
   absolute difference is above 16.
2. If anything changed, it waits 1 s and takes a second sample. Blocks that moved between the two
   (difference above 8), plus a 2-block margin, are treated as video and ignored, unless motion covers 25%
   or more of the blocks.
3. A size change above 5% always counts as a change.
4. It forwards an image when something changed, and also every 30 s regardless. That explains 92
   screenshots for about 20 slides in one webinar.

### Other behaviour

* For Zoom it waits up to 20 s for a fresh Accessibility reading after each capture and discards the image
  if the target changed.
* Images are then described in Granola's cloud. Alembic must do everything on-device.
* It needs Screen Recording and Accessibility.

## What Alembic takes from this

* **One-shot capture.** `SCScreenshotManager` with a desktop-independent window filter, no `SCStream`. This
  is the main reason the approach should leave notifications alone: Alembic moved meeting audio off
  `SCStream` (commit c301719) because a running stream marks the screen as shared.
* **Accessibility detection with a surface crop.** The share state, sharer and surface frame come from the
  meeting app's Accessibility tree, and the image is cropped to the shared surface.
* **The fingerprint with motion masking.** Same sizes and thresholds as the starting configuration.

## What Alembic does differently

* **2 s interval while a share is active**, instead of 10 s, so a short slide is not missed. Nothing is
  captured on a tick whose own reading is not another participant's share.
* **No separate motion sample.** The previous capture, 2 s earlier, is the motion sample instead of a second
  capture 1 s later. A candidate must also settle for 1.5 s, at most one every 5 s.
* **The post-capture guard covers every app and the whole target** (pid, window frame, surface frame), but
  runs only for candidates, as a single immediate re-read rather than a wait of up to 20 s.
* **Text comparison against every kept slide**, so returning to an earlier slide, or a small change such as
  an overlay that keeps the word-set similarity at 0.7 or more, does not produce a new image. A fuller build
  of the last kept slide replaces its image.
* **No forced 30 s resave**, so the folder holds about one image per slide.
* **On-device OCR summaries** (Vision `RecognizeTextRequest`, already used in
  `Sources/AlembicKit/Platform/macOS/VisionSpeakerAttributor.swift`) instead of a cloud description.
* **Skips protected or blank frames** (one flat colour) rather than saving them.
* **Accessibility only, with an empty marker catalog** until each app is calibrated on a live call. A
  snapshot cut short by its node, time or depth limit counts as no share.

## Open questions

* **Does a one-shot capture ever set the notification centre's `isScreenShared` flag?** Answered: no. On
  2026-12-07 (macOS 26.6.2), `swift run AlembicCheck slides-capture-probe` made 14 one-shot captures over
  40 s and NotificationCenter logged no "Set auxiliary state" line, while the stream-based `frame-dump`
  logged `isScreenShared=1` then `0`. Recorded in `app/Alembic/MANUAL-VALIDATION.md` section 11a. Whether
  the purple capture indicator appears was not checked.
* **Per-app Accessibility markers.** Which elements mark an active share, who is sharing, and the shared
  surface's frame, for Zoom, Teams, and Meet in Chrome and Safari. Granola's library names confirm the
  approach but not the markers. These come from `share-dump` on live calls in issue 16.
