<!-- markdownlint-disable-file -->
# Research: Speaker Attribution v2 (who is talking on the "them" stream)

Status: decision record, 2026-12-07. Design: [spec.md](spec.md). Live discovery procedure:
[ax-calibration.md](ax-calibration.md). Earlier work: [`docs/2-speaker-attribution/`](../2-speaker-attribution/).

All file:line references are to commit `50037b5` under `app/Alembic/Sources/`.

## 1. Why the Teams OCR attribution does not work in practice

**Basis.** This diagnosis comes from reading the code and the installed app's settings on the
machine examined on 2026-12-07. It is not from a real-call log: no Alembic transcripts existed on disk
(the `~/Documents/Alembic/` transcript folder existed and was empty).

| # | Finding | Evidence |
|---|---|---|
| 1 | **Off by default, and off on the machine examined.** v0.1.0 never attempted attribution there. | `@AppStorage("alembic.attribution.enabled") … = false` (`Alembic/SettingsView.swift:23`); read with `UserDefaults.bool` (`Alembic/AppModel.swift:350`), so unset = off. `defaults read com.alembic.app alembic.attribution.enabled` → "does not exist". |
| 2 | **Layout gates almost never match.** | See table below. |
| 3 | **When gated in, coverage is partial.** | See "Partial coverage" below. |
| 4 | **It needs a ScreenCaptureKit stream**, which makes macOS treat the screen as shared and silences notifications for the whole meeting (when System Settings › Notifications › "Allow notifications when mirroring or sharing the display" is off). | `videoConfig.minimumFrameInterval` on an `SCStream` (`AlembicKit/Platform/macOS/ScreenCaptureKitSource.swift:645`); README "Why a process tap, not ScreenCaptureKit, for audio". |
| 5 | **Calibrated to one Teams build** (26149.1804.4788.5681, macOS 26.5.1, 2026-08-18): exact outline colors (`#797EE5`, `#8288FC`, `#898FFE`, `#8086EA`) at `colorTolerance: 0.09` and pixel geometry. | `AlembicKit/SpeakerLabelCatalog.swift:333-335`, `:390-394`, `:447`, `:456`; `docs/2-speaker-attribution/calibration-record.md:67`. |
| 6 | **Teams only.** | `entries: [AppEntry] = [teamsDefaults]` (`AlembicKit/SpeakerLabelCatalog.swift:469`). |

### Layout gates (`teamsDefaults`, `AlembicKit/SpeakerLabelCatalog.swift:381-465`)

| Candidate | Gate | Code |
|---|---|---|
| 1-on-1 | Window title contains `":: 1 on 1"` **and** frame aspect 1.58–1.62 | `:386-387` |
| Three-person (2 tiles) | Frame exactly **2400×926** px and aspect 2.57–2.61 | `:351-352`, `:302` |
| Seven-person 4-over-3 Gallery (7 tiles) | Frame exactly **2400×926** px and aspect 2.57–2.61 | `:311-312`, `:302` |

`TileCandidate.appliesToFrame` rejects any frame whose size, aspect or title does not match
(`AlembicKit/SpeakerLabelCatalog.swift:180-198`), and a tile is named only where its marker color
matches. Those are the runtime gates; the participant count is evidence metadata, not a runtime
check (`supportedRemoteParticipantCounts` doc comment, `AlembicKit/SpeakerLabelCatalog.swift:213-214`).
So configurations that do not match a calibrated frame signature (scheduled two-person meetings
with no `":: 1 on 1"` in the title, a resized window, a side panel such as chat or roster, a screen
share that changes the frame) get no name, silently: the line is written as plain `them`. A
different layout (for example another participant count) that happens to render at a calibrated
frame size is not rejected; it is unvalidated.

### Partial coverage when it does run

- **~1 fps sampling.** `samplingIntervalSeconds: 0.75` (`AlembicKit/Platform/macOS/VisionSpeakerAttributor.swift:65`),
  but the stream delivers at most one frame per second (`minimumFrameInterval = CMTime(value: 1, timescale: 1)`,
  `ScreenCaptureKitSource.swift:645`).
- **One blank frame breaks the run.** A sampled frame with no outline match, an ambiguous match, or
  no OCR name is `.noSignal`, and `advance` closes the open interval
  (`VisionSpeakerAttributor.swift:590-595`, emitted at `:719` and `:739`).
- **60% overlap rule.** A segment is named only if one name covers ≥ 60% of it
  (`minOverlapFraction: 0.6`, `AlembicKit/ActiveSpeakerTimeline.swift:78`).
- **Best recorded result.** End-to-End Validation Pass #1 (three-person layout, 2 remote people):
  9 of 18 `them` segments attributed, 1 distinct remote speaker named, 0 wrong names
  (`docs/2-speaker-attribution/calibration-record.md:211-244`).

### Failure mode is "no name", not "wrong name"

No code path was found that would systematically attach a wrong name: two resolving outlined tiles
are treated as ambiguity and recorded as `.noSignal` (`VisionSpeakerAttributor.swift:734-740`), and
every runtime gate that does not match fails closed. Unvalidated layouts that render at a
calibrated frame size were not tested, so "no systematic wrong-name path was found" is a
code-reading result, not a measurement. What users see is `them` everywhere.

### 2-minute confirmation on a live Teams call

1. During a normal Teams call, run from `app/Alembic`:
   `swift run AlembicCheck frame-dump com.microsoft.teams2 --list-windows`
   (new Teams is `com.microsoft.teams2`; `frame-dump`'s prefix match is dot-delimited, so
   `com.microsoft.teams` does not find it: `AlembicKit/Platform/macOS/DiagnosticVideoCapture.swift:121`.
   `ax-dump` and `ax-watch` match by raw prefix instead, so there `com.microsoft.teams` also matches
   `com.microsoft.teams2`).
2. Compare the title to the 1-on-1 gate (`":: 1 on 1"`).
3. `--list-windows` prints only window ID and title, not size. For the size, run
   `swift run AlembicCheck frame-dump com.microsoft.teams2 --window-id <id> --frames 1` and read the
   `frame: width=… height=…` line (`AlembicCheck/FrameDumpProbe.swift:607`). Compare to 2400×926.
   This briefly starts an `SCStream` and writes OCR text to the gitignored
   `app/Alembic/.frame-dump-scratch/`; delete it afterwards.

## 2. How Granola does it

Source: Granola help center, [Speaker attribution](https://docs.granola.ai/help-center/taking-notes/speaker-attribution)
and [Transcription](https://docs.granola.ai/help-center/taking-notes/transcription), read 2026-12-07.

| Topic | What the docs say |
|---|---|
| Signal | Speaker tags "use the participant names and active-speaker information shown by your meeting app". |
| Mechanism | Accessibility "lets Granola read this information from the app's interface". For Google Meet, the Granola Chrome extension is an alternative to Accessibility in Chrome. |
| Not used | Accessibility is not used to record the screen, capture audio, or use camera/mic. |
| Supported | Zoom Workplace desktop app, Microsoft Teams desktop app, Google Meet in Chrome (macOS and Windows). Browser versions of Zoom and Teams are not listed. |
| Names | The display name the meeting platform shows for each participant. |
| Shared room device | Cannot distinguish several people speaking through one device. |
| Overlap / other audio | Overlapping speech may not be assigned correctly; audio from elsewhere on the computer may appear without a speaker name. |
| Timing | Tags apply only during live transcription; older transcripts are not re-tagged. |
| Without tags | Transcript shows "Me" (microphone) and "Them" (system audio). |

### Evidence from saved Granola transcripts (numbers only)

From saved Granola transcripts:

- A recent multi-party call carries **five distinct named remote speakers**, including **one display
  name that is not on the calendar invite**: names come from the meeting app, not the calendar.
- That call's **1,180 transcript lines contain 713 speaker changes**, and single sentences are split
  across two speakers: Granola's assignment of speech to speakers is rough at turn boundaries.
  The transcript alone cannot tell whether that comes from the app's indicator or from Granola's
  alignment.
- 1-on-1 and webinar captures name every remote line.

Takeaway: reading the app's own speaker indicator through Accessibility works on all three major
apps in a shipping product, without ScreenCaptureKit. Its observed weakness is speaker assignment
at turn boundaries; voice diarization is expected to steady boundaries.

## 3. Approaches compared

All reliability figures are **estimates**, to be replaced by the Phase 1 discovery and Phase 4
validation measurements in [spec.md](spec.md).

| Approach | What it gives | Expected reliability (estimate) | Cost and risk |
|---|---|---|---|
| **AX active-speaker read** | Real display name per interval, on every app where the indicator is readable | High where an indicator exists (Granola ships it on Zoom, Teams, Meet); boundary timing rough | Accessibility permission (already requested for `TeamsChatPoster`); per-app tree paths break on app updates; Electron apps need `AXManualAccessibility` (Chrome rejected it in testing and exposed web content without it; Phase 1 discovery confirms per app) |
| **On-device voice diarization** | Consistent `Speaker N` per voice; splits voices; no names by itself | 1-on-1 about 95% of lines; 3–5 speakers about 80–90% of speech time; weak on very short replies and overlapping speech | CoreML models bundled in the app (size); CPU during the call; no audio to disk |
| **App's live captions** | Names + text already paired by the app | Unknown; depends on captions being on and readable | Requires captions enabled by every user per call; duplicates ASR; AX or OCR path to read them |
| **AX roster only** | Who is in the call, not who is talking | Good for name list; zero for timing | Useful only as a name dictionary for the other approaches |
| **Active-speaker OCR (today)** | Name of the outlined Teams tile | Measured about 50% of `them` segments at best (9 of 18); near 0 in normal use (off, gates) | ScreenCaptureKit stream silences notifications; Teams only; one build's pixels and colors |

**Re-testing an earlier rating.** [`docs/2-speaker-attribution/research.md`](../2-speaker-attribution/research.md)
(§"1. Accessibility (AX) active-speaker / roster readout") rated the AX dynamic speaking signal
"unreliable-to-absent" for new Teams, based on external reports, not a live in-call test. Granola
shipping AX-based tags on Teams, Zoom and Meet is the reason that rating is re-tested rather than
trusted. The live `ax-watch` discovery ([ax-calibration.md](ax-calibration.md)) decides per app.

## 4. Decision (2026-12-07)

**AX active-speaker first, voice diarization second, Vision OCR frozen (off, not extended).**

- Granola ships names read from the app's interface on all three target apps (with its Chrome
  extension as an alternative for Meet), with no ScreenCaptureKit stream, so notifications keep
  working. Whether Alembic can read the same indicator through AX on each app is the hypothesis
  Phase 1 tests.
- It reuses the Accessibility permission and the "markers as data" pattern of `TeamsChatPoster`.
- Diarization fixes what AX lacks: sentence-level flicker, people sharing one room mic, and a
  consistent `Speaker N` when no indicator is readable.
- OCR covers one app, one build, a few window sizes, and silences notifications; tuning it further
  is not worth the cost. It stays in the code, off, until it is removed in a later phase.
- Everything stays on-device; no networking code is added.
