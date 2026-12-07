<!-- markdownlint-disable-file -->
# Plan: save shared-screen slides next to the transcript

When someone else shares their screen in a recorded Zoom, Teams or Meet call, Alembic saves one JPEG per
distinct slide plus a manifest next to the transcript, on the Mac. Evidence for the design: `research.md`.

## Context and constraints

* The vault's `granola-sync` skill (section 3b) keeps one JPEG per distinct slide (at most 60, at most
  1600 px wide) and a `screenshots.md` manifest. If Alembic writes both, the sync only copies files.
* No network calls. The CI privacy grep (`.github/workflows/ci.yml`) must still pass.
* Notifications must keep working. A running `SCStream` makes macOS mark the screen as shared, which
  silences banners when "Allow notifications when mirroring or sharing the display" is off; commit c301719
  moved meeting audio to a Core Audio process tap for this reason. Slides never open an `SCStream`.
* Swift 6 strict concurrency, macOS 26, Command Line Tools only. `swift run AlembicCheck` is the test runner.
* Left untouched: audio capture, `Sources/AlembicKit/Platform/macOS/ScreenCaptureKitSource.swift`, and the
  Vision speaker-attribution video path. The speaker-names work (branch `feat/speaker-attribution-all-apps`)
  has frozen that path and is moving to Accessibility. The slide Accessibility reader lives in new files so
  that branch can merge without conflicts.

## Decisions

* Your own shares are skipped. Only a share by another participant is captured.
* Slides are on by default, with a Settings switch (`alembic.slides.enabled`; an unset key counts as on).
* Share detection uses Accessibility only. Without Accessibility trust no slides are saved, and Settings
  says why. There is no text-recognition fallback.
* No private APIs. The Accessibility window is matched to the CGWindowList window by pid and frame.

## Design

### 1. Capture: one-shot screenshots of the meeting window

* `SCScreenshotManager` with `SCContentFilter(desktopIndependentWindow:)` on the sharing window, cursor and
  shadows off, no `SCStream`. `SlideWindowScreenshotter` owns this and reuses nothing from
  `ScreenCaptureKitSource`. `ScreenshotGeometry.matchWindow` picks the first layer-0 window of the share's
  pid whose frame is within 2 points of the Accessibility window frame on every edge.
* Crop to the shared surface with `SCStreamConfiguration.sourceRect`, verified to work for one-shot
  captures (on a 1x display). With no surface, or one under 200x150 points after clipping to the window,
  the whole window is captured. Output is at most 1600 px wide and never upscaled. Other apps, banners and
  Alembic's own windows never appear in the image.
* One tick every 2 s while recording. A capture happens only on a tick whose own reading is another
  participant's share, even while hysteresis still holds the share active. Only candidates are guarded: the
  share is read again and the candidate dropped unless the whole target (pid, window frame, surface frame)
  is unchanged. This is Granola's Zoom guard, applied to every app; it matters most for Meet tab switches.

### 2. Share detection: Accessibility only

* `ShareAccessibilityReader` snapshots the meeting app's Accessibility tree each tick and returns a
  `ShareReading`: `.none`, `.selfSharing` or `.other(ShareTarget)` (pid, window frame, optional surface).
* It fails closed: a snapshot cut short by the node cap (4000), the time budget (1 s), the depth limit (60)
  or a failed read is reported as no share.
* Markers live in `ShareMarkerCatalog`. Each `Entry` has bundle ID prefixes, `needsWebAccessibility`,
  other-sharing and self-sharing matchers, and a surface matcher. A self-sharing marker wins; other sharing
  needs exactly one matching window. It ships EMPTY: an app is supported only once it has a confirmed entry.
  Until then no `SlideRecorder` is created and nothing is captured.
* Hysteresis in `ShareStateMachine`: 2 readings in a row start a share, 3 non-share readings in a row end
  it. Trust is checked with the existing `AccessibilityAuthorization` (in `TeamsChatPoster.swift`).

### 3. Slide-change detection and de-duplication

Pure logic in AlembicKit, tested by `AlembicCheck` with synthetic images.

1. **Fingerprint** every capture: shrink to 320x176 grayscale, compare 8x8 blocks; a block changed if its
   mean absolute difference is above 16. A size change above 5% always counts as a change.
2. **Mask video:** no separate second capture; the previous capture (2 s earlier) is the motion sample.
   Blocks that moved (difference above 8), plus a 2-block margin, are ignored as video, unless motion
   covers 25% or more of the blocks.
3. **Gate** (`SlideChangeGate`): a capture that differs from the last candidate becomes a candidate once it
   has held for 1.5 s; at least 5 s between candidates; a change that never settles is emitted after 5 s.
   A new slide's first capture usually reads as motion, so a slide is saved two to three ticks (about 4 to
   6 s) after it appears.
4. **Compare by text:** accurate OCR on the candidate only. `SlideDeduper.classify`, in order:
   * Blank (one flat value, e.g. Teams capture protection or DRM video): `blank`.
   * A repeat of an EARLIER kept slide: `same as NN`, no image.
   * A fuller build of the last kept slide (same title, at least 90% of its words retained, more words):
     the kept JPEG is replaced, recorded with kind `build`, rendered `same as NN (fuller build)`.
   * A repeat of the last slide: `same as NN`. Otherwise a new slide, or `not kept (cap)` after 60.
   * "Same" is word-set Jaccard similarity of at least 0.7 when both have at least 8 words, otherwise at
     most 10% of fingerprint blocks changed. No forced resave every 30 s.
5. **Save, then remember:** a slide is remembered only after it is saved. A failed save resets the gate,
   so the slide is retried once it settles again.

Thresholds live in each type's own `Configuration` (`SlideFingerprint`, `SlideChangeGate`, `SlideDeduper`,
`SlidePipeline`). The fingerprint change and motion values are Granola's; tuning on real captures is issue 16.

### 4. File layout and manifest

A folder named after the transcript's file stem (`TranscriptWriter.fileBaseName`), created only when the
first image is saved:

```
~/Documents/Alembic/2026-12-07_1400-Weekly sync.jsonl
~/Documents/Alembic/2026-12-07_1400-Weekly sync.md
~/Documents/Alembic/2026-12-07_1400-Weekly sync/
    screenshots.jsonl      canonical, one event per line, synchronized after each line
    screenshots.md         vault-format render, rewritten after each event
    01-q3-roadmap.jpg
```

`screenshots.jsonl` holds one object per candidate, keys sorted, each line decodable on its own:

```json
{"at":7.9,"file":"01-q3-roadmap.jpg","height":1000,"id":"s0001","kind":"kept","n":1,"schemaVersion":1,"summary":"Q3 Roadmap · Goals","title":"Q3 Roadmap","width":1600}
{"at":754.2,"id":"s0002","kind":"same","sameAs":1,"schemaVersion":1,"summary":"Q3 Roadmap · Goals","title":"Q3 Roadmap"}
```

* Fields: `schemaVersion`, `id`, `at`, `kind`, and when present `n`, `file`, `sameAs`, `title`, `summary`,
  `width`, `height`. `kind` is `kept | same | build | notKeptCap | blank`. `at` is session-relative seconds
  from the same `HostClock` origin as the transcript.
* Events before the first kept slide are not written. Each writer starts a fresh `screenshots.jsonl`.
* `title` is the tallest OCR line centred in the top third (else the first line); `summary` is the title,
  ` · `, then the other lines, cut at 240 characters. Images are `NN-<slug>.jpg`; a build overwrites its
  slide's file.
* `screenshots.md` (`ScreenshotManifest.markdown()`) matches the vault's section 3b lines:

```
- 0:00:07 `s0001` **kept: 01-q3-roadmap.jpg**. Q3 Roadmap · Goals
- 0:12:34 `s0002` same as 01. Q3 Roadmap · Goals
- 1:02:03 `s0003` same as 01 (fuller build). Q3 Roadmap · Goals and more
- 1:03:20 `s0004` not kept (cap).
- 1:05:00 `s0005` blank.
```

* JPEGs are encoded with ImageIO at quality 0.75 and written atomically.
* A failed screenshot never blocks or fails the transcript. Errors go to `onDiagnostic`, printed to the log.

### 5. Code structure

* **Pure, AlembicKit top level:** `SlideFingerprint`, `SlideChangeGate`, `SlideText`, `SlideDeduper`,
  `ShareState.swift` (`ShareTarget`, `ShareReading`, `ShareStateMachine`), `ShareMarkerCatalog`,
  `ScreenshotGeometry`, `ScreenshotManifest`, and `SlidePipeline`: the Foundation-only actor that runs each
  tick (read, capture, gate, guard, OCR, de-duplicate, write), testable with fake share and frame sources.
* **macOS adapters (`Platform/macOS/`, new files):** `ShareAccessibilityReader.swift`,
  `SlideScreenshotter.swift` (`SlideWindowScreenshotter`, and `SlideImageFrame` for Vision OCR and JPEG),
  and `SlideRecorder`, which builds the pipeline and polls it at `.utility` priority.
* **App wiring:** when a session reaches `.recording`, `AppModel` creates a `SlideRecorder` if the switch is
  on, Accessibility is trusted and the app has a catalog entry; the folder is `MeetingSession.outputURL`
  without its extension. `AppModel.stop()` cancels slide polling when recording stops, and the slide folder
  is deleted when a session is discarded. Settings gets the switch and a status line, with a button that
  reuses `requestAccessibilityTrust()`.
* **Diagnostics (AlembicCheck subcommands):** `slides-capture-probe`, the real pipeline on one window
  treated as a share, for the notification check; `share-dump`, an Accessibility snapshot for calibration.

### 6. Permissions and CPU budget

Screen Recording is already granted. Accessibility, used today only for the chat disclosure auto-post, is
now also used for share detection. No new usage strings.

* No share: one Accessibility read every 2 s. During a share: a one-shot capture and fingerprint every
  2 s; OCR only on candidates and a JPEG encode only for kept or build slides. Polling runs at `.utility`.
* Targets, measured in issue 16: at most 0.3% of one core on average with no share and 1.5% during one,
  and Energy Impact at most 1.5x the audio-only baseline.

## Testing

**Automated** (`swift run AlembicCheck`, required in CI; `Sources/AlembicCheck/SlideChecks.swift`):
* Fingerprint: the 16 threshold, motion mask and margin, 25% motion, size change above 5%, blank.
* Gate: settle 1.5 s and 5 s pacing; full-screen motion emitted at 5 s; a small moving tile never emits.
* Slide text: title, summary, truncation, words, slug. Deduper: new, return, build, repeat of a build,
  shorter build step; a return is not a build; `classify` records nothing until `commit`; low-text slides
  by fingerprint; blank; the 60 cap.
* Share state machine hysteresis, and `ShareMarkerCatalog.analyze` on hand-written Accessibility fixtures
  (other share, self wins, two sharing windows, an empty matcher). Geometry: crop, output size, window match.
* Manifest output matches the vault format exactly; no folder before the first kept slide; a new writer
  starts a fresh JSONL.
* Pipeline with fakes: OCR only for candidates, JPEG only for kept slides; no capture on a non-share tick;
  a dropped candidate when the surface moves; a failed JPEG retried; no capture after cancellation.
* `SlideImageFrame` orientation and JPEG size; the existing check that audio is `.coreAudioProcessTap`.

**Manual matrix: acceptance for issue 16, not for this work.** Per app: one `share-dump` on a live call
while someone else shares, then a catalog entry, then this matrix.
* Apps: Teams desktop, Zoom desktop, Meet in Chrome and in Safari.
* Setup: a second account shares a 12-slide test deck with known titles, including a repeated slide, a
  4-step bullet build, an image-only slide, an embedded video, a scrolling document and a code demo.
* Scenarios per app: another person shares (default layout, Zoom side-by-side, Teams full screen); a chat
  message arrives; the share stops and restarts; you share (nothing captured); the window is resized,
  moved to a second display or minimized; Meet tab switch mid-share (no image of the other tab); a meeting
  with no share (no folder); Accessibility turned off (no slides, Settings explains why).
* Pass: saved images equal distinct slides plus or minus 1; builds end as the fullest version; images are
  cropped to the shared content and never show another app or tab; a test banner appears during the share
  and the log has no `isScreenShared=1`; CPU within section 6 over 10 minutes; every manifest line decodes.
* Record: `app/Alembic/MANUAL-VALIDATION.md` section 11, and a sanitized calibration record like
  `docs/2-speaker-attribution/calibration-record.md`.

**Notification result:** one-shot captures were measured on 2026-12-07 (macOS 26.6.2): 14 captures over
40 s logged no NotificationCenter "Set auxiliary state" line, while the stream-based `frame-dump` logged
`isScreenShared=1` then `0`. Recorded in `app/Alembic/MANUAL-VALIDATION.md` section 11a.

## Delivery

1. This docs PR (`docs:`).
2. A `gh stack` of two PRs: `feat/slides-core` (the pure types in section 5 except `SlidePipeline`, and
   their checks), then `feat/slides-capture` (`SlidePipeline`, macOS adapters, app wiring and Settings, the
   two diagnostics, README and MANUAL-VALIDATION updates, including the notification result).
3. Follow-ups: per-app calibration and catalog entries, then the manual matrix (issue 16); manifest write
   failure paths (issue 20); the transcript-stem collision that slide folders inherit (issue 19). The
   vault's `granola-sync` change to read `<stem>/screenshots.md` is a separate run in the vault.
