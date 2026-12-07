<!-- markdownlint-disable-file -->
# AX Calibration: live discovery of each app's speaking indicator

Phase 1 of [spec.md](spec.md). Goal: for each meeting app, find out whether its Accessibility (AX)
tree exposes a node that changes when a participant starts or stops talking, and where the
participant's name sits relative to it. The verdict per app decides whether it gets an AX path or
falls back to voice-only diarization.

## Privacy rules (read first)

- The scratch output **may contain real participant names and on-screen text**. Never commit,
  paste, or share it.
- Record in this file **only**: attribute names, role paths and patterns, app version, macOS
  version, date, timings, and yes/no findings. **Never** names, never on-screen text, never
  excerpts of the scratch files.
- Delete the scratch folder after each run (see step 6).

## The diagnostic

```
swift run AlembicCheck ax-watch <bundle-prefix> [--window-title <substring>] [--seconds <n>]
    [--interval <seconds>] [--attr <AXAttributeName>]... [--out <dir>] [--max-visits <n>]
```

- Snapshots the app's AX tree repeatedly: default every 0.5 s for 60 s.
- First tries to turn on `AXManualAccessibility` for the app (Electron apps need it for web
  content to appear in the tree). When tested, Chrome rejected it (AXError -25205, attribute
  unsupported) yet its web content (`AXWebArea` nodes) was in the tree without it; why is not
  known.
- A walk in progress is not interrupted, so a run can overshoot `--seconds` on a large or slow
  tree. `--window-title` and `--max-visits` are the ways to keep walks short.
- Writes to a gitignored `app/Alembic/.ax-watch-scratch/<timestamp>/`:
  - `baseline.txt`: the first full snapshot.
  - `changes.txt`: timestamped attribute changes between snapshots, plus nodes added and removed.
  - `summary.txt`: nodes ranked by how often their attributes changed, then a second section
    ranking parent paths by nodes added/removed (an indicator may appear and disappear instead of
    flipping an attribute).
- Exits with an error, writing nothing, when no window of the matched app(s) is walked on the
  first snapshot (for example a `--window-title` that matches no window).
- Matches apps by raw bundle-ID prefix: `com.google.Chrome` includes its helper processes (which
  expose no AX windows), and `com.microsoft.teams` also matches `com.microsoft.teams2`.
- The **terminal** running it needs Accessibility permission
  (System Settings › Privacy & Security › Accessibility).

| App | Command (run from `app/Alembic`) |
|---|---|
| Google Meet in Chrome | `swift run AlembicCheck ax-watch com.google.Chrome --window-title Meet` |
| Zoom Workplace desktop | `swift run AlembicCheck ax-watch us.zoom.xos` |
| Microsoft Teams desktop (new) | `swift run AlembicCheck ax-watch com.microsoft.teams2` |
| Microsoft Teams in a browser | `swift run AlembicCheck ax-watch com.microsoft.edgemac --window-title Teams` (or `com.google.Chrome`) |

Alembic's `MeetingAppCatalog` does not currently detect Teams in a browser (its Teams entry
matches only the desktop app's bundle IDs, and its browser entry requires a "Meet –" window
title), so the browser-Teams row matters only if Teams calls are joined in a browser (open
question).

## Procedure (per app)

1. Join a call with **2+ remote people** if possible (1 remote person is the minimum). Use the
   app's default layout first.
2. Start `ax-watch` with `--seconds 60` to `--seconds 120`. Keep the meeting tab/window frontmost
   for the whole run: `--window-title` is re-checked on every snapshot and a browser window's title
   is its active tab's, so switching tabs shows up as the whole page removed and re-added. Do not
   start another Accessibility-based tool during a run; `ax-watch` turns `AXManualAccessibility`
   back off on exit for apps where it turned it on.
3. Ask people to take turns: each speaks for a few seconds, with clear pauses between turns. Note
   roughly when each turn starts (wall clock) so it can be matched to `changes.txt` timestamps.
4. For a browser app, first check that `baseline.txt` contains `AXWebArea` nodes; count them
   with `grep -c AXWebArea baseline.txt` (do not paste content). None means web content was not
   exposed and the run cannot find an indicator. Then read `summary.txt`. Look for a node whose attributes toggle in step with the turns (for example
   a description, value, subrole, or selected/flag attribute that flips on and off). Then find the
   nearby node that holds the participant's name (parent, sibling, or child) and how to get from
   the indicator to it.
5. If time allows, repeat once each with: the speaking participant off-screen (more people than
   tiles), a different layout (speaker vs gallery), and a screen share active. Use
   `--attr <AXAttributeName>` to watch a specific attribute found in step 4.
6. Record the findings below (names and text excluded), then delete the scratch folder. From
   `app/Alembic` (where the procedure runs): `rm -rf .ax-watch-scratch/`; then confirm with
   `git status --ignored --short` from the repo root.

**Exit criterion per app:** a stable speaking indicator was found (→ AX path in `SpeakerAXCatalog`),
or it was not (→ voice-only fallback for that app).

---

## Results

### Google Meet in Chrome

* **Date:**
* **macOS version / build:**
* **Chrome version:**
* **Remote participants in call:**
* **`AXManualAccessibility` result (from summary.txt):**
* **Web content present (`AXWebArea` nodes in baseline.txt):** yes / no
* **Indicator node:**
  * Role path:
  * Attribute:
  * Value when speaking / when silent:
* **Name node:** (how to reach it from the indicator: parent / sibling / child path, attribute)
* **Update latency observed:** (approx. seconds from speech start/stop to attribute change)
* **Participant off-screen:**
* **Different layout:**
* **Screen share active:**
* **Verdict:** stable indicator found: yes / no → AX path / voice-only fallback
* **Scratch folder deleted:** yes / no

### Zoom Workplace desktop (`us.zoom.xos`)

* **Date:**
* **macOS version / build:**
* **Zoom version:**
* **Remote participants in call:**
* **Indicator node:**
  * Role path:
  * Attribute:
  * Value when speaking / when silent:
* **Name node:**
* **Update latency observed:**
* **Participant off-screen:**
* **Different layout:**
* **Screen share active:**
* **Verdict:** stable indicator found: yes / no → AX path / voice-only fallback
* **Scratch folder deleted:** yes / no

### Microsoft Teams desktop (`com.microsoft.teams2`)

* **Date:**
* **macOS version / build:**
* **Teams version:**
* **Remote participants in call:**
* **`AXManualAccessibility` accepted:** yes / no
* **Indicator node:**
  * Role path:
  * Attribute:
  * Value when speaking / when silent:
* **Name node:**
* **Update latency observed:**
* **Participant off-screen:**
* **Different layout:**
* **Screen share active:**
* **Verdict:** stable indicator found: yes / no → AX path / voice-only fallback
* **Scratch folder deleted:** yes / no

### Microsoft Teams in a browser (`com.microsoft.edgemac` or `com.google.Chrome`)

Only if Teams calls are joined in a browser (open question; not detected by Alembic today).

* **Date:**
* **macOS version / build:**
* **Browser and version:**
* **Remote participants in call:**
* **`AXManualAccessibility` result (from summary.txt):**
* **Web content present (`AXWebArea` nodes in baseline.txt):** yes / no
* **Indicator node:**
  * Role path:
  * Attribute:
  * Value when speaking / when silent:
* **Name node:**
* **Update latency observed:**
* **Verdict:** stable indicator found: yes / no → AX path / voice-only fallback
* **Scratch folder deleted:** yes / no

---

## Summary

| App | Indicator found | Path | Notes |
|---|---|---|---|
| Google Meet (Chrome) | | AX / voice-only | |
| Zoom desktop | | AX / voice-only | |
| Teams desktop | | AX / voice-only | |
| Teams in a browser | | AX / voice-only | Only if used; not detected by Alembic today |
