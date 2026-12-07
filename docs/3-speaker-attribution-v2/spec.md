<!-- markdownlint-disable-file -->
# Spec: Speaker Attribution v2 (AX first, diarization second)

> **Status: design, not built.** Approved direction 2026-12-07; see [research.md](research.md) for
> the diagnosis and decision. Nothing below exists in code yet except where a file:line is cited
> (commit `50037b5`, paths under `app/Alembic/Sources/`). Per-app AX details come from the live
> discovery in [ax-calibration.md](ax-calibration.md).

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
| **`SpeakerDiarizer`** | `AlembicKit/Platform/macOS/` (new, CoreML) | Speaker embeddings over a **rolling in-memory buffer** of `them` audio (about 60 s). Assigns a voice cluster to each segment live; re-clusters globally at stop. No audio written to disk. Models bundled in the app; **no runtime download**. |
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
| `attribution.speaker` | **New.** `"Speaker N"`, stable for the whole call. Phase 2 (AX only, no voice clusters): one `Speaker N` per distinct display name, numbered by first appearance; a `them` line with no AX signal gets no `attribution` object. From Phase 3 on: present on every `them` line once the feature is on. |
| `attribution.displayName` | Only when a real name is resolved; omitted otherwise. |
| `attribution.confidence` | Optional, `[0, 1]`, as today. |

Example line (placeholder name):

```json
{"attribution":{"confidence":0.91,"displayName":"Jane Doe","source":"ax+voice","speaker":"Speaker 2"},"end":12.8,"schemaVersion":1,"source":"them","start":10.2,"text":"<segment text>"}
```

`.md` render: `[t] Jane Doe (them): …` with a name, `[t] Speaker 2 (them): …` without.

Code that must change for this (Phase 2/3), noted so the design matches the code:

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
| 2 | `feat(attribution)` | `SpeakerAXCatalog` for confirmed apps, `AXActiveSpeakerWatcher`, `SpeakerResolver` (AX-only), schema fields, setting `alembic.speakers.enabled` (default on only after Phase 4) | Resolver checks green |
| 3 | `feat(diarization)` | Library spike, `SpeakerDiarizer`, cluster voting, stop-time rewrite, `swift run AlembicCheck diarize <audio-file>` | CI clip of 2–3 macOS `say` voices, built at test time, yields the right speaker count |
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
- **Diarization library:** FluidAudio (Swift/CoreML, Apache-2.0) vs an own thin CoreML wrapper.
  A spike (about a day) decides: model licenses, models load only from the app bundle, no
  `URLSession` code in the target, latency and memory on a 60-minute call.
- **Per-app AX availability** is unknown until Phase 1; an app without a stable indicator ships
  voice-only.
