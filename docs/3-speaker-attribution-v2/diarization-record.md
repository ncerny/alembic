<!-- markdownlint-disable-file -->
# Diarization record: spike and production measurements

Record of the voice-diarization spike (2026-12-07) and of the shipped code measured with
`swift run AlembicCheck diarize`. Every number names what it was measured on. Spec:
[spec.md](spec.md). Settings and limits for users: the app README's "Speaker labels (voice
diarization)" section.

## Decision

- **Own thin Core ML wrapper** (`CoreMLSpeakerEmbedder`, Core ML + AVFoundation only), one embedding
  per finalized `them` recognizer segment, clustered by `SpeakerClustering`.
- **FluidAudio rejected as a dependency.** Even with only its diarizer trait enabled, its download
  code is not behind a trait and is linked into the binary: a spike binary using only its offline
  diarizer with local models linked CFNetwork, imported `NSURLSession`/`URLRequest` symbols and
  contained a Hugging Face URL. Release arm64 binary size: 8.3 MB with FluidAudio vs 0.28 MB for the
  own-wrapper prototype, which had no URL-loading symbols. Its full offline pipeline was also less
  accurate on short turns in the spike (table below) and needs the whole call's audio at stop.
  FluidAudio's `embedSpans` with the same models and clustering gave identical results to the own
  wrapper, which cross-checks the wrapper.
- **No Apple-native diarization or speaker-embedding API** was found: the spike searched every
  `.swiftinterface` and header in the macOS 26.5 Command Line Tools SDK and a macOS 27.2 SDK for
  diarization/speaker-embedding/speaker-identification terms. `SpeechDetector` is voice activity only;
  `SoundAnalysis` has only sound classes; CreateMLComponents `AudioFeaturePrint` is a general sound
  embedding and could not separate speakers (two-speaker clips merged into one at every threshold up
  to 0.65).

## Models

| File | What | Size | License |
|---|---|---|---|
| `FBank.mlmodelc` | Feature extraction: 16 kHz mono, 10 s window (160,000 samples) → `fbank_features` | 1.7 MB | CC-BY-4.0 |
| `Embedding.mlmodelc` | WeSpeaker ResNet34 (pyannote Community-1), fp16 weights → 256-value embedding; `weights` mask all ones | 13 MB | CC-BY-4.0 |

- Source: Hugging Face `FluidInference/speaker-diarization-coreml`, revision
  `7eab74f3463c736418d0eb10296261ae581146c9` (Core ML conversions by Fluid Inference of pyannote
  Community-1 / WeSpeaker). Attribution and full provenance:
  [`app/Alembic/THIRD-PARTY-NOTICES.md`](../../app/Alembic/THIRD-PARTY-NOTICES.md).
- Fetched at **build time** by `app/Alembic/fetch-models.sh`, every file checked against
  `app/Alembic/models.sha256`, stored in the gitignored `app/Alembic/Models/`, and copied by
  `build.sh` into `Alembic.app/Contents/Resources`. The app loads them from there and never downloads.
- Embedding procedure: resample the segment to 16 kHz, cut it into equal pieces of at most 10 s,
  repeat each piece to fill the 10 s window, embed each window, sum, L2-normalize.

## Parameters in use

From `SpeakerClustering.Configuration` (`app/Alembic/Sources/AlembicKit/SpeakerClustering.swift`)
and the app wiring:

| Parameter | Value | What it does |
|---|---|---|
| `threshold` | 0.5 (cosine similarity) | Live: a segment joins the nearest speaker if its similarity to that speaker's centroid is at least this, else it starts a new speaker. Stop: average-linkage clustering merges clusters while their similarity is at least this. |
| `minimumSeedDuration` | 1.5 s | Shorter segments never start a speaker or shape a centroid; they are assigned to the nearest speaker. When no segment reaches it, the stop pass labels every segment as one speaker (as the spike did). |
| `minimumClusterShare` | 0.03 | At stop, smallest first, a speaker whose segments of 1.5 s or longer total less than max(4 s, 3% of all labelled speech) is removed, and each of its segments is reassigned to the nearest remaining speaker (per segment, as in the spike; not merged as a unit). |
| `minimumClusterSeconds` | 4 s | Absolute floor for that rule: the cut-off is max(4 s, 3% of all labelled speech). |
| `SpeakerDiarizer` `bufferSeconds` | 120 s | In-memory rolling buffer of `them` audio from which segment windows are cut. |
| Per-segment query timeout | 5 s (`AppModel.diarizationQueryTimeout`) | Budget for one segment's embedding + label. On the first timeout the session stops labelling for the rest of the recording (existing circuit breaker) and shows a warning. |

Final speakers are numbered by their earliest segment in session time.

## Results

Test audio, all public or synthetic: macOS `say` voices, and LibriSpeech test-clean (CC BY 4.0)
cut into 2–15 s turns with 0.15–0.6 s gaps between turns, about 20% of turns 1–2 s. All numbers
below are on the **codec-degraded** versions of the clips (pink noise at about −45 dBFS and an Opus
12 kbit/s VoIP round trip), meant to be closer to what a process tap hears. **The parameters were
tuned on these same clips.**

### Shipped code (`AlembicCheck diarize`, recognizer segments)

Segments from the on-device recognizer, as in the app. Scored by speech time against ground truth
after the best one-to-one speaker mapping. "Ceiling" is the best score possible with those segment
boundaries (one label per segment).

| Clip (true speakers) | Recognizer segments: found, time correct (ceiling) | Spike (ground-truth turns cut to at most 6 s) |
|---|---|---|
| three synthetic voices (3) | 3, 96.0% (96.1) | 3, 100% |
| LibriSpeech 1 speaker (1) | 1, 99.7% (99.7) | 1, 100% |
| LibriSpeech 2 speakers (2) | 2, 85.8% (85.8) | 2, 100% |
| LibriSpeech 2 same-gender (2) | 2, 90.6% (90.8) | 2, 100% |
| LibriSpeech 4 speakers (4) | 4, 87.0% (87.0) | 4, 100% |
| LibriSpeech 4 speakers, 62 min (4) | 4, 87.6% (87.8) | 4, 100% |

Reading: the speaker count is right on every clip and the clustering reaches the ceiling. The whole
gap to 100% is recognizer phrases that run across a speaker change and get one label; the test
clips have only 0.15–0.6 s between turns. The spike column used ground-truth turns (cut to at most
6 s), so it has no such phrases; the spike scored share of segments and used a 1 s seed minimum
(the shipped 1.5 s comes from the spike's verification table below).

Fixed-window mode (`--segment-seconds`, used only in CI because the runner has no speech models)
over-splits speakers and is not representative of the app. CI only checks the speaker count on
three `say` voices.

### Spike comparison (same codec-degraded clips, segment share correct)

| Clip | Own wrapper, τ 0.5, min 3% (≤ 6 s segments) | FluidAudio full offline pipeline (defaults) |
|---|---|---|
| three `say` voices | 3 found, 100% | 2 found, 55.4% |
| LibriSpeech 1 speaker | 1, 100% | 1, 97.8% |
| LibriSpeech 2 speakers | 2, 100% | 2, 82.5% |
| LibriSpeech 2 same-gender | 2, 100% | 2, 97.6% |
| LibriSpeech 4 speakers | 4, 100% | 4, 76.7% |
| LibriSpeech 4 speakers, 62 min | 4, 100% | 7 found, 69.8% |

Minimum segment length (spike, speaker-verification equal error rate on 160 crops from 40
LibriSpeech readers, codec-degraded): 0.5 s 24.7%, 1.0 s 10.4%, 1.5 s 4.6%, 3 s 1.4%, 5 s 0.1%.
Hence 1.5 s as the shortest segment that may start a speaker.

## Cost

Measured on an Apple silicon Mac (spike and `AlembicCheck diarize`), not inside the running app:

- Embedding: about 0.12 s per minute of audio (Core ML on any compute unit).
- Model load: 0.8 s cold, 0.06 s cached (load plus one warm-up window). The app loads once per
  launch, before the first labelled recording starts, and reuses the loaded models.
- Stop-time re-cluster: under 1 s for about 900 segments (the 62-minute clip). It grows roughly with
  the cube of the segment count, so stopping a very long recording can take seconds while labels are
  finalized: 0.74 s at 1,000 segments of 1.5 s or longer, 7.9 s at 2,000 (optimized build, synthetic
  256-value embeddings, Apple silicon). Tracked as GitHub issue #27.
- Memory: about 37 MB with the models loaded (spike, load only). App memory during a call was not
  measured; the per-call state is the 120 s audio buffer plus 256 floats per segment.

## Known limits

- A recognizer segment that spans two speakers gets one label (no segmentation model).
- Segments under 1.5 s never start a speaker; they are assigned to the nearest one. A recording made
  only of such segments is labelled as one speaker at stop.
- A speaker whose segments of 1.5 s or longer total less than max(4 s, 3% of all labelled speech)
  is removed at stop, and each of its segments is reassigned to the nearest remaining speaker.
- Similar voices can merge (in the spike, two synthetic same-gender `say` voices merged below τ 0.5).
- Live labels can differ from the final ones written at stop.
- After one per-segment timeout, labelling stops for the rest of that recording; the timed-out
  segment stays unlabelled even if its embedding arrives later.
- When audio is dropped under load, the recognizer's clock shifts relative to the captured audio,
  and segment windows then cut the wrong audio (a pre-existing timing issue, not specific to
  diarization).

## Not verified

- **Real meeting audio** above all: echo cancellation, gain control, packet loss, overlapping speech,
  several people in one room. All numbers above are on read or synthetic speech with a simulated
  codec. See the manual check in `app/Alembic/MANUAL-VALIDATION.md` (§11).
- Calls with more than 4 remote speakers.
- App memory and CPU during a long call; first model load inside the signed app on a fresh machine.
- Long-term availability of the pinned Hugging Face revision (a build without the models fails at
  the fetch step).
