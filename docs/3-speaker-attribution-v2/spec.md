<!-- markdownlint-disable-file -->
# Spec: Speaker Attribution v2 (AX first, diarization second)

> **Status: voice diarization built (opt-in, off by default); the AX watcher is not built yet.**
> Approved direction 2026-12-07; see [research.md](research.md) for the diagnosis and decision.
> Diarization was built before the AX watcher (Phase 3 ahead of Phase 2); its spike and measurements
> are in [diarization-record.md](diarization-record.md). Everything else below is design; file:line
> citations refer to commit `50037b5`, paths under `app/Alembic/Sources/`. Per-app AX details come
> from the live discovery in [ax-calibration.md](ax-calibration.md).

## Goal

Name each `them` transcript line with the remote participant's display name where the meeting app
shows who is speaking, and otherwise give it a consistent `Speaker N` label. On-device only, no
ScreenCaptureKit, notifications keep working.

## Data flow

```
process-tap "them" audio ──► SpeechAnalyzer ──► finalized segments ─┐
          │                                                         ├─► SpeakerResolver ──► JSONL/MD
          └─► SpeakerDiarizer (voice clusters S1, S2, …) ───────────┤      (per segment)
AX watcher per app ──► ActiveSpeakerTimeline (name intervals) ──────┘
```

## Components

| Component | Where (planned) | What it does |
|---|---|---|
| **AX speaker watcher** | `AlembicKit/Platform/macOS/AXActiveSpeakerWatcher.swift` (new) | Reads the meeting app's AX tree a few times a second, or uses `AXObserver` notifications where the app emits them. Records "name X marked as speaking" intervals into the existing `ActiveSpeakerTimeline` (`AlembicKit/ActiveSpeakerTimeline.swift:122` `record`, `:199` `resolve`). Its default `retentionWindow` is 600 s (`AlembicKit/ActiveSpeakerTimeline.swift:80`), which conflicts with re-resolving the whole call at stop: AX intervals and per-segment voice embeddings must be retained for the whole call for the stop-time pass (a longer retention configuration or a separate store; decided in Phase 2/3). Electron apps need `AXManualAccessibility` set on the app element for web content to appear in the tree; Chrome rejected it in testing and exposed web content without it; Phase 1 discovery confirms per app. |
| **`SpeakerAXCatalog`** | `AlembicKit/` (new, Foundation-only data) | Per-app indicator/name paths kept as **data**, mirroring `MeetingChatMarkers.teamsDefaults` (`AlembicKit/Platform/macOS/TeamsChatPoster.swift:57-93`). An app update means a data change, not a code change. Entries come only from [ax-calibration.md](ax-calibration.md) results. |
| **`SpeakerDiarizer`** | **Built.** `AlembicKit/SpeakerDiarizer.swift`, `SpeakerClustering.swift`, `RollingAudioBuffer.swift` (Foundation-only); Core ML embedder in `AlembicKit/Platform/macOS/CoreMLSpeakerEmbedder.swift` | Speaker embeddings over a **rolling in-memory buffer** of `them` audio (120 s). Assigns a voice cluster to each segment live; re-clusters globally at stop. No audio written to disk. Models are fetched at **build time** by `fetch-models.sh` (pinned revision, SHA-256 checked) and bundled in the app; **no runtime download**. Setting `alembic.diarization.enabled`, default off; while on, the Vision OCR path is not engaged for that recording. |
| **`SpeakerResolver`** | `AlembicKit/` (new, pure, Foundation-only) | Names each voice cluster by majority vote of the AX names overlapping its segments, then gives each segment its cluster's name. One voice keeps one name, which removes in-sentence flicker. Tested in `AlembicCheck` with fabricated intervals. |
| **Provider** | new `AttributionProvider` implementation | Replaces the Vision provider in the `AppModel.start()` gate block (`Alembic/AppModel.swift:350-400`). `MeetingSession`'s per-segment query (`AlembicKit/MeetingSession.swift:486-541`) keeps its shape. |

Permission: Accessibility, already requested for `TeamsChatPoster` (`AccessibilityAuthorization`,
`AlembicKit/Platform/macOS/TeamsChatPoster.swift:11-22`). No new permission. Screen Recording is
not needed for attribution.

## Fallback order (per `them` segment)

1. AX name that agrees with the segment's voice-cluster vote → `source: "ax+voice"`.
2. Disagreement: when the segment's raw AX name differs from its voice cluster's voted name, the
   cluster's name wins → `"ax+voice"`.
3. The cluster's voted name (AX was silent for this segment) → `"ax+voice"`.
4. Raw AX name for the segment, no usable cluster (e.g. before diarization lands) → `"ax"`.
5. No name: cluster label `Speaker N` only → `"voice"`, no `displayName`.

`you` lines are never attributed (unchanged; Phase 6 is the optional exception).

## Schema (additive; `schemaVersion` stays `1`)

Extends `TranscriptAttribution` (`AlembicKit/TranscriptEvent.swift:34-55`), which today has
`source`, `confidence?`, `displayName?`.

| Field | Rule |
|---|---|
| `attribution.source` | `"ax"` \| `"ax+voice"` \| `"voice"` (existing `"vision"` stays decodable) |
| `attribution.speaker` | **New.** `"Speaker N"`, stable for the whole call. As built (voice only): present on a `them` line whenever the diarizer labelled it; a line it did not label (audio no longer buffered, embedding failed, or labelling stopped after a timeout) has no `attribution` object. A segment too short to start the first speaker gets no live label but can get one at stop. Planned for the AX-only phase: one `Speaker N` per distinct display name, numbered by first appearance. |
| `attribution.displayName` | Only when a real name is resolved; omitted otherwise. |
| `attribution.confidence` | Optional, `[0, 1]`, as today. |

Example line (placeholder name):

```json
{"attribution":{"confidence":0.91,"displayName":"Jane Doe","source":"ax+voice","speaker":"Speaker 2"},"end":12.8,"schemaVersion":1,"source":"them","start":10.2,"text":"<segment text>"}
```

`.md` render: `[t] Jane Doe (them): …` with a name, `[t] Speaker 2 (them): …` without.

Code that must change for this (Phase 2/3), noted so the design matches the code (all four done with Phase 3):

- `MeetingSession` hard-codes `source: "vision"` when wrapping a provider result
  (`AlembicKit/MeetingSession.swift:537-541`); the provider must supply the source.
- `SpeakerAttributionResult` requires a `displayName` (`AlembicKit/AttributionProvider.swift:28`);
  a voice-only result needs `speaker` without a name.
- The `.md` render only switches format on `displayName` (`AlembicKit/TranscriptWriter.swift:248-258`).
- README "Canonical JSONL schema" table.

## Stop-time re-cluster and rewrite

- Live labels are best-effort. When the call stops: re-cluster globally, re-run the resolver,
  and **atomically rewrite** the `.jsonl` and `.md` (write a temp file, then rename).
- A downstream consumer that reads finished transcripts some minutes after the files stop
  changing sees only final labels.
- If Alembic crashes mid-call, the live (already flushed) labels stay; the file is still valid.

## Constraints

- **On-device.** No networking code added; the privacy grep stays clean. Diarization models ship in
  the bundle.
- **No ScreenCaptureKit** for attribution, so the screen is never treated as shared and
  notifications keep working.
- **Accessibility only**, the permission `TeamsChatPoster` already uses.
- **Compatible with the shared-screen screenshots work**: this design uses no ScreenCaptureKit, so
  the only shared code is the gate block in `AppModel.start()`; coordinate edits there.
- Foundation-only top-level `AlembicKit`; AX and CoreML code under `Platform/macOS/`.
- The Vision OCR path stays off and frozen until removed.

## Phases (one PR each, Conventional Commits)

| Phase | Type | Content | Exit |
|---|---|---|---|
| 0 | `docs` | These three docs + README pointer (landed in one PR with the Phase 1 `ax-watch` tool) | Merged |
| 1 | `chore(check)` | `swift run AlembicCheck ax-watch …` diagnostic (landed with the Phase 0 docs; a diagnostic that does not change the shipped app, so no release); live discovery on Meet (Chrome), Zoom, Teams (still open) | Per app: stable indicator found, or app is voice-only |
| 2 | `feat(attribution)` | `SpeakerAXCatalog` for confirmed apps, `AXActiveSpeakerWatcher`, `SpeakerResolver` (AX + voice cluster voting), setting `alembic.speakers.enabled` (default on only after Phase 4). Not built yet; now follows Phase 3 | Resolver checks green |
| 3 | `feat(diarization)` | **Built first.** Library spike, `SpeakerDiarizer`, stop-time rewrite, `speaker` schema field, setting `alembic.diarization.enabled` (default off), build-time model fetch, `swift run AlembicCheck diarize <audio-file>`. Cluster voting with AX names moves to Phase 2 | CI clip of 3 macOS `say` voices, built at test time, yields 3 speakers |
| 4 | validation | Real calls (below) | Pass bar met; gates default-on and release |
| 5 | downstream consumers | Document the new fields for anything that reads the transcripts: names now come from the app's indicator; `Speaker N` = consistent unnamed voice | Fields documented |
| 6 | optional | Diarize the mic too: the local user's voice is the dominant cluster; others become `Room speaker N` on `you` lines | Owner decides timing |
| Later | `refactor` | Remove the frozen OCR path (`VisionSpeakerAttributor`, `SpeakerLabelCatalog`, `.audioPlusAttribution` video) once the screenshots work has settled ScreenCaptureKit use | — |

## Validation plan

1. **CI:** `swift run AlembicCheck` green, including resolver and clustering checks and the `say`
   clip; privacy grep clean.
2. **Discovery (Phase 1):** one `ax-watch` call per app finds the speaking indicator, or records
   that there is none ([ax-calibration.md](ax-calibration.md)).
3. **Real calls (Phase 4):** at least 6 calls with the feature on: Meet, Zoom and Teams, each as a
   1-on-1 and with 3+ people; one with a second person in the room.
   - **Reference:** Granola speaker tags on during the same call give per-line names to compare
     against; disagreements are settled by the owner from content.
   - `swift run AlembicCheck speakers-report <jsonl>` (new) prints **counts only**: share of `them`
     lines named, share `Speaker N` only, distinct speakers vs actual remote speakers, and name
     changes inside one voice's run.
   - A notification banner still appears during each call.
   - After each call, check the result in whatever consumes the transcript.
4. **Proposed pass bar** (to be confirmed after Phase 1):
   - Apps with a confirmed indicator: ≥ 90% of `them` lines named, ≤ 2% named wrongly vs reference.
   - Every app: no two people merged into one speaker; 1-on-1s yield exactly 1 remote speaker.
5. **Record** numbers only (no names, no transcript text) in
   `docs/3-speaker-attribution-v2/validation-record.md`, then delete the local evidence.

## Open questions

- **Labels final only after the call ends.** Live labels can change at the stop-time rewrite.
  Acceptable for the live window? (Proposed: yes; the saved file is what matters.)
- **Phase 6 timing:** room speaker on the mic now or later.
- ~~**Diarization library**~~ Decided: own thin Core ML wrapper; FluidAudio links download code
  into the binary. See [diarization-record.md](diarization-record.md).
- **Per-app AX availability** is unknown until Phase 1; an app without a stable indicator ships
  voice-only.
