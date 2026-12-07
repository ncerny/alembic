import Foundation
import AlembicKit
import CoreGraphics
import ImageIO
import Synchronization

/// A rectangle in fingerprint block coordinates (8x8-sample blocks) painted with one value.
private struct BlockPaint {
    let bx: Int, by: Int, bw: Int, bh: Int, value: UInt8
}

/// Builds a synthetic 320x176 fingerprint: a flat base plus painted block rectangles.
private func makeFingerprint(
    base: UInt8 = 255, width: Int = 1600, height: Int = 1000, _ paints: [BlockPaint] = []
) -> SlideFingerprint {
    let w = SlideFingerprint.width
    var samples = [UInt8](repeating: base, count: w * SlideFingerprint.height)
    for p in paints {
        for y in (p.by * 8)..<((p.by + p.bh) * 8) {
            for x in (p.bx * 8)..<((p.bx + p.bw) * 8) { samples[y * w + x] = p.value }
        }
    }
    return SlideFingerprint(sourceWidth: width, sourceHeight: height, samples: samples)
}

/// A distinct "slide": a title bar plus a 12x5-block content area at a slide-specific
/// position, so two different slides differ in 120 of 880 blocks (over 10%).
private func slidePaints(_ i: Int) -> [BlockPaint] {
    [BlockPaint(bx: 2, by: 1, bw: 30, bh: 3, value: 0),
     BlockPaint(bx: 2 + (i % 2) * 20, by: 6 + (i / 2) % 3 * 5, bw: 12, bh: 5, value: 40)]
}

private func slide(_ i: Int) -> SlideFingerprint {
    makeFingerprint(slidePaints(i))
}

private func words(_ prefix: String, _ range: Range<Int>) -> Set<String> {
    Set(range.map { "\(prefix)\($0)" })
}

extension AlembicCheck {
    static func checkSlides(_ s: CheckSuite) async {
        checkSlideFingerprint(s)
        checkSlideChangeGate(s)
        checkSlideText(s)
        checkSlideDeduper(s)
        checkShareStateAndMarkers(s)
        checkScreenshotGeometry(s)
        checkScreenshotManifest(s)
        await checkSlidePipeline(s)
        checkSlideImageFrame(s)
    }

    private static func checkSlideFingerprint(_ s: CheckSuite) {
        s.check("SlideFingerprint: one block above 16 is a change, at 16 it is not") { s in
            let ref = makeFingerprint(base: 100)
            let above = SlideFingerprint.compare(ref, makeFingerprint(base: 100, [BlockPaint(bx: 5, by: 5, bw: 1, bh: 1, value: 117)]))
            let at = SlideFingerprint.compare(ref, makeFingerprint(base: 100, [BlockPaint(bx: 5, by: 5, bw: 1, bh: 1, value: 116)]))
            s.expectEqual(above, SlideComparison(changed: true, changedBlocks: 1, movingBlocks: 0), "diff 17")
            s.expectEqual(at, SlideComparison(changed: false, changedBlocks: 0, movingBlocks: 0), "diff 16")
        }

        s.check("SlideFingerprint: moving region plus 2-block margin is masked, changes elsewhere count") { s in
            let ref = makeFingerprint()
            // Static changes present in both motion sample and current: one in the
            // margin (2 blocks from the video), one just outside it, one far away.
            let statics = [BlockPaint(bx: 14, by: 6, bw: 1, bh: 1, value: 0),
                           BlockPaint(bx: 15, by: 6, bw: 1, bh: 1, value: 0),
                           BlockPaint(bx: 30, by: 15, bw: 1, bh: 1, value: 0)]
            let motion = makeFingerprint(statics + [BlockPaint(bx: 10, by: 5, bw: 3, bh: 3, value: 0)])
            let current = makeFingerprint(statics + [BlockPaint(bx: 10, by: 5, bw: 3, bh: 3, value: 200)])
            let result = SlideFingerprint.compare(ref, current, motionSample: motion)
            s.expectEqual(result, SlideComparison(changed: true, changedBlocks: 2, movingBlocks: 9),
                          "video and margin masked; block 3 away and far block counted")
        }

        s.check("SlideFingerprint: motion at 25% or more of blocks masks nothing") { s in
            // 10 columns x 22 rows = 220 of 880 blocks = exactly 25%.
            let motion = makeFingerprint([BlockPaint(bx: 0, by: 0, bw: 10, bh: 22, value: 0)])
            let current = makeFingerprint([BlockPaint(bx: 0, by: 0, bw: 10, bh: 22, value: 200)])
            let result = SlideFingerprint.compare(makeFingerprint(), current, motionSample: motion)
            s.expectEqual(result, SlideComparison(changed: true, changedBlocks: 220, movingBlocks: 220), "25% motion")
        }

        s.check("SlideFingerprint: source size change above 5% is a change; blank detection") { s in
            let ref = slide(0)
            let resized = SlideFingerprint(sourceWidth: 1600, sourceHeight: 1060, samples: ref.samples)
            let nudged = SlideFingerprint(sourceWidth: 1600, sourceHeight: 1040, samples: ref.samples)
            s.expect(SlideFingerprint.compare(ref, resized).changed, "6% taller counts as changed")
            s.expect(!SlideFingerprint.compare(ref, nudged).changed, "4% taller with same samples is unchanged")

            var flat = [UInt8](repeating: 128, count: SlideFingerprint.width * SlideFingerprint.height)
            flat[500] = 134
            s.expect(SlideFingerprint(sourceWidth: 1, sourceHeight: 1, samples: flat).isBlank(), "range 6 is blank")
            flat[501] = 121
            s.expect(!SlideFingerprint(sourceWidth: 1, sourceHeight: 1, samples: flat).isBlank(), "range 13 is not blank")
        }
    }

    private static func checkSlideChangeGate(_ s: CheckSuite) {
        /// Feeds `frame(t)` at each of `times` and returns the times that were candidates.
        func candidates(_ gate: inout SlideChangeGate, _ times: StrideTo<Double>, _ frame: (Double) -> SlideFingerprint) -> [Double] {
            times.filter { gate.observe(frame($0), at: $0) == .candidate }
        }

        s.check("SlideChangeGate: static slides settle for 1.5 s and are paced 5 s apart") { s in
            var gate = SlideChangeGate()
            var decisions: [SlideChangeGate.Decision] = []
            for t in stride(from: 0.0, to: 2.5, by: 0.5) { decisions.append(gate.observe(slide(0), at: t)) }
            s.expectEqual(decisions, [.pending, .pending, .pending, .candidate, .noMaterialChange], "first slide at 1.5 s")
            // A new slide's first frame reads as motion against the previous capture, so
            // settling starts one capture later: B (from 10 s) settles at 12; C (from 12.5 s)
            // settles at 14.5 but waits for the 5 s interval until 17.
            let found = candidates(&gate, stride(from: 10.0, to: 25.0, by: 0.5)) { $0 < 12.5 ? slide(1) : slide(2) }
            s.expectEqual(found, [12.0, 17.0], "B after settling; C deferred by the minimum interval")
        }

        s.check("SlideChangeGate: full-screen motion emits at maxPendingSeconds, not before") { s in
            var gate = SlideChangeGate()
            _ = candidates(&gate, stride(from: 0.0, to: 2.0, by: 0.5)) { _ in slide(0) }
            let found = candidates(&gate, stride(from: 10.0, to: 20.0, by: 0.5)) { t in
                let k = Int(t * 2)
                var samples = [UInt8](repeating: 0, count: SlideFingerprint.width * SlideFingerprint.height)
                for i in samples.indices { samples[i] = UInt8((i % 320 + i / 320 + k * 50) % 256) }
                return SlideFingerprint(sourceWidth: 1600, sourceHeight: 1000, samples: samples)
            }
            s.expectEqual(found, [15.0], "pending from 10 s, emitted at 15 s")
        }

        s.check("SlideChangeGate: a small moving tile on an unchanged slide yields no candidate") { s in
            var gate = SlideChangeGate()
            _ = candidates(&gate, stride(from: 0.0, to: 2.0, by: 0.5)) { _ in slide(0) }
            let found = candidates(&gate, stride(from: 2.0, to: 30.0, by: 0.5)) { t in
                makeFingerprint(slidePaints(0) + [BlockPaint(bx: 30, by: 17, bw: 3, bh: 3, value: UInt8(Int(t * 2) * 60 % 256))])
            }
            s.expectEqual(found, [], "video tile never produces a candidate")
        }
    }

    private static func checkSlideText(_ s: CheckSuite) {
        s.check("SlideText: title, reading-order summary, truncation, words and slug") { s in
            let text = SlideText(lines: [
                SlideTextLine(text: "BIG FOOTER", box: CGRect(x: 0.1, y: 0.7, width: 0.8, height: 0.2)),
                SlideTextLine(text: "Q3   Roadmap", box: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.08)),
                SlideTextLine(text: "Confidential", box: CGRect(x: 0.1, y: 0.02, width: 0.3, height: 0.03)),
            ])
            s.expectEqual(text.title, "Q3 Roadmap", "tallest line centred in the top third")
            s.expectEqual(text.summary, "Q3 Roadmap · Confidential BIG FOOTER", "title then the rest in reading order")

            let noTop = SlideText(lines: [
                SlideTextLine(text: "second", box: CGRect(x: 0.1, y: 0.8, width: 0.2, height: 0.3)),
                SlideTextLine(text: "first", box: CGRect(x: 0.5, y: 0.5, width: 0.2, height: 0.05)),
            ])
            s.expectEqual(noTop.title, "first", "no top-third line: first in reading order")
            s.expectEqual(SlideText(lines: []).title, nil, "no lines: no title")

            let body = (0..<100).map { String(format: "w%02d", $0) }.joined(separator: " ")
            let long = SlideText(lines: [
                SlideTextLine(text: "Tit", box: CGRect(x: 0, y: 0, width: 1, height: 0.1)),
                SlideTextLine(text: body, box: CGRect(x: 0, y: 0.5, width: 1, height: 0.05)),
            ])
            let kept = (0..<58).map { String(format: "w%02d", $0) }.joined(separator: " ")
            s.expectEqual(long.summary, "Tit · " + kept + "…", "cut on a word boundary near 240 characters")

            s.expectEqual(SlideText.words(in: "Q3  Roadmap: a/b-TESTING 2026!"), ["q3", "roadmap", "testing", "2026"], "words")
            s.expectEqual(SlideText.slug("  Q3 Roadmap — Ünïcode & more!! "), "q3-roadmap-n-code-more", "slug")
            s.expectEqual(SlideText.slug("!!!"), "slide", "empty slug")
            let longSlug = SlideText.slug(String(repeating: "abcd ", count: 20))
            s.expect(longSlug.count <= 60 && !longSlug.hasSuffix("-"), "slug capped at 60 without a trailing hyphen: \(longSlug)")
        }
    }

    private static func checkSlideDeduper(_ s: CheckSuite) {
        s.check("SlideDeduper: kept, return, build, repeat of build, shorter build step") { s in
            var d = SlideDeduper()
            let shortB = SlideCandidate(words: words("b", 0..<8), title: "Plan", fingerprint: slide(1))
            let fullB = SlideCandidate(words: words("b", 0..<10), title: "Plan", fingerprint: slide(1))
            let a = SlideCandidate(words: words("a", 0..<10), title: "Intro", fingerprint: slide(0))
            let c = SlideCandidate(words: words("c", 0..<10), title: "Close", fingerprint: slide(2))
            let results = [a, shortB, a, fullB, fullB, c, fullB, shortB].map { d.decide($0) }
            s.expectEqual(results, [.kept(1), .kept(2), .same(1), .build(2), .same(2), .kept(3), .same(2), .same(2)], "sequence")
        }

        s.check("SlideDeduper: a return to an earlier slide is not a build of the last") { s in
            var d = SlideDeduper()
            let full = SlideCandidate(words: words("p", 0..<20), title: "Plan", fingerprint: slide(0))
            let part = SlideCandidate(words: words("p", 0..<8), title: "Plan", fingerprint: slide(1))
            s.expectEqual([full, part, full].map { d.decide($0) }, [.kept(1), .kept(2), .same(1)], "sequence")
        }

        s.check("SlideDeduper: classify records nothing until commit") { s in
            var d = SlideDeduper()
            let a = SlideCandidate(words: words("a", 0..<10), title: "Intro", fingerprint: slide(0))
            s.expectEqual([d.classify(a), d.classify(a)], [.kept(1), .kept(1)], "uncommitted")
            d.commit(.kept(1), a)
            s.expectEqual(d.classify(a), .same(1), "after commit")
        }

        s.check("SlideDeduper: low-text slides compare by fingerprint; blank; cap at 60") { s in
            var d = SlideDeduper()
            let imageA = SlideCandidate(words: ["logo"], title: nil, fingerprint: slide(0))
            let imageB = SlideCandidate(words: ["logo"], title: nil, fingerprint: slide(5))
            s.expectEqual([imageA, imageB, imageA].map { d.decide($0) }, [.kept(1), .kept(2), .same(1)], "low text")
            s.expectEqual(d.decide(SlideCandidate(words: [], title: nil, fingerprint: makeFingerprint(base: 30))), .blank, "blank")

            var capped = SlideDeduper()
            for i in 0..<60 {
                _ = capped.decide(SlideCandidate(words: words("s\(i)w", 0..<8), title: "S\(i)", fingerprint: slide(0)))
            }
            let extra = SlideCandidate(words: words("x", 0..<8), title: "X", fingerprint: slide(0))
            s.expectEqual(capped.decide(extra), .notKeptCap, "61st distinct slide")
            let repeatFive = SlideCandidate(words: words("s4w", 0..<8), title: "S4", fingerprint: slide(0))
            s.expectEqual(capped.decide(repeatFive), .same(5), "repeats still match after the cap")
        }
    }

    private static func checkShareStateAndMarkers(_ s: CheckSuite) {
        s.check("ShareStateMachine: starts on 2nd reading, survives 2 dropouts, ends on 3rd") { s in
            func target(_ x: CGFloat) -> ShareTarget {
                ShareTarget(pid: 7, windowFrame: CGRect(x: x, y: 0, width: 800, height: 600), surfaceFrame: nil)
            }
            var m = ShareStateMachine()
            let readings: [ShareReading] = [.none, .other(target(1)), .other(target(2)), .none, .selfSharing,
                                            .other(target(3)), .none, .none, .none, .other(target(4))]
            let expected: [ShareTarget?] = [nil, nil, target(2), target(2), target(2),
                                            target(3), target(3), target(3), nil, nil]
            s.expectEqual(readings.map { m.ingest($0) }, expected, "hysteresis")
        }

        s.check("ShareMarkerCatalog.analyze: other share, self wins, ambiguous windows, empty matcher") { s in
            let marker = AXNodeSnapshot(role: "AXStaticText", value: "Alice is Presenting")
            let decoy = AXNodeSnapshot(role: "AXButton", value: "is presenting")
            let surface = AXNodeSnapshot(identifier: "shared-content", frame: CGRect(x: 120, y: 90, width: 900, height: 500))
            let win1 = AXNodeSnapshot(role: "AXWindow", frame: CGRect(x: 100, y: 50, width: 1200, height: 800),
                                      children: [AXNodeSnapshot(children: [marker]), surface])
            let win2 = AXNodeSnapshot(role: "AXWindow", frame: CGRect(x: 0, y: 0, width: 400, height: 300), children: [decoy])
            let entry = ShareMarkerCatalog.Entry(
                appBundlePrefixes: ["com.example.meet"], needsWebAccessibility: false,
                otherSharing: [AXNodeMatcher(role: "AXStaticText", valueContains: "is presenting")],
                selfSharing: [AXNodeMatcher(titleContains: "stop sharing")],
                surface: AXNodeMatcher(identifier: "shared-content"))

            let other = ShareMarkerCatalog.analyze(root: AXNodeSnapshot(children: [win2, win1]), pid: 42, entry: entry)
            s.expectEqual(other, .other(ShareTarget(pid: 42, windowFrame: win1.frame!, surfaceFrame: surface.frame)), "other")

            var selfWin = win2
            selfWin.children.append(AXNodeSnapshot(role: "AXButton", title: "STOP SHARING"))
            s.expectEqual(ShareMarkerCatalog.analyze(root: AXNodeSnapshot(children: [win1, selfWin]), pid: 42, entry: entry),
                          .selfSharing, "self marker wins")

            var twin = win2
            twin.children.append(marker)
            s.expectEqual(ShareMarkerCatalog.analyze(root: AXNodeSnapshot(children: [win1, twin]), pid: 42, entry: entry),
                          .none, "two sharing windows are ambiguous")

            var empty = entry
            empty.otherSharing = [AXNodeMatcher()]
            s.expectEqual(ShareMarkerCatalog.analyze(root: AXNodeSnapshot(children: [win1]), pid: 42, entry: empty),
                          .none, "an empty matcher matches nothing")
        }
    }

    private static func checkScreenshotGeometry(_ s: CheckSuite) {
        s.check("ScreenshotGeometry: crop, output size and window match") { s in
            let window = CGRect(x: 100, y: 50, width: 1200, height: 800)
            let whole = CGRect(x: 0, y: 0, width: 1200, height: 800)
            s.expectEqual(ScreenshotGeometry.cropRect(surface: CGRect(x: 1000, y: 100, width: 500, height: 400), window: window),
                          CGRect(x: 900, y: 50, width: 300, height: 400), "clipped to the window and translated")
            s.expectEqual(ScreenshotGeometry.cropRect(surface: CGRect(x: 300, y: 150, width: 199, height: 600), window: window),
                          whole, "surface narrower than 200 falls back to the window")
            s.expectEqual(ScreenshotGeometry.cropRect(surface: nil, window: window), whole, "no surface")

            let big = ScreenshotGeometry.outputSize(crop: CGSize(width: 1200, height: 800), scale: 2)
            let small = ScreenshotGeometry.outputSize(crop: CGSize(width: 400, height: 300), scale: 2)
            let tiny = ScreenshotGeometry.outputSize(crop: CGSize(width: 0.5, height: 0.5), scale: 1)
            s.expect(big == (1600, 1066), "capped at 1600 wide: \(big)")
            s.expect(small == (800, 600), "not upscaled: \(small)")
            s.expect(tiny == (2, 2), "at least 2: \(tiny)")

            let ax = CGRect(x: 100, y: 50, width: 1200, height: 800)
            let windows = [
                ScreenshotGeometry.WindowInfo(windowID: 1, pid: 2, frame: ax, layer: 0),
                ScreenshotGeometry.WindowInfo(windowID: 2, pid: 1, frame: ax, layer: 25),
                ScreenshotGeometry.WindowInfo(windowID: 3, pid: 1, frame: ax.offsetBy(dx: 3, dy: 0), layer: 0),
                ScreenshotGeometry.WindowInfo(windowID: 4, pid: 1, frame: CGRect(x: 102, y: 48, width: 1198, height: 804), layer: 0),
                ScreenshotGeometry.WindowInfo(windowID: 5, pid: 1, frame: ax, layer: 0),
            ]
            s.expectEqual(ScreenshotGeometry.matchWindow(pid: 1, axFrame: ax, windows: windows), 4, "first within 2 points")
            s.expectEqual(ScreenshotGeometry.matchWindow(pid: 3, axFrame: ax, windows: windows), nil, "no window for pid")
        }
    }

    private static func checkScreenshotManifest(_ s: CheckSuite) {
        s.check("ScreenshotManifest: lazy folder, JSONL lines, exact Markdown, image replaced by build") { s in
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("alembic-slides-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let folder = root.appendingPathComponent("2026-12-07_1400-Weekly sync")
            var manifest = ScreenshotManifest(folder: folder)

            s.expect(try manifest.record(.blank, at: 3, title: nil, summary: "") == nil, "blank before any kept is dropped")
            s.expect(!FileManager.default.fileExists(atPath: folder.path), "no folder before the first kept slide")

            try manifest.record(.kept(1), at: 7.9, title: "Q3 Roadmap", summary: "Q3 Roadmap · Goals",
                                jpeg: Data([1, 2, 3]), width: 1600, height: 1000)
            let image = folder.appendingPathComponent("01-q3-roadmap.jpg")
            s.expectEqual(try Data(contentsOf: image), Data([1, 2, 3]), "kept image bytes")
            try manifest.record(.same(1), at: 754.2, title: "Q3 Roadmap", summary: "Q3 Roadmap · Goals")
            try manifest.record(.build(1), at: 3723, title: "Q3 Roadmap", summary: "Q3 Roadmap · Goals and more",
                                jpeg: Data([4, 5]), width: 1600, height: 1000)
            try manifest.record(.notKeptCap, at: 3800, title: nil, summary: "")
            try manifest.record(.blank, at: 3900, title: nil, summary: "")
            s.expectEqual(try Data(contentsOf: image), Data([4, 5]), "build replaced the image")

            let lines = try String(contentsOf: manifest.jsonlURL, encoding: .utf8).split(separator: "\n")
            let decoded = try lines.map { try JSONDecoder().decode(ScreenshotManifestEvent.self, from: Data($0.utf8)) }
            s.expectEqual(decoded, manifest.events, "every line decodes to the recorded events")
            s.expectEqual(decoded.map(\.kind), [.kept, .same, .build, .notKeptCap, .blank], "kinds")
            s.expectEqual(String(lines[0]),
                          #"{"at":7.9,"file":"01-q3-roadmap.jpg","height":1000,"id":"s0001","kind":"kept","n":1,"schemaVersion":1,"summary":"Q3 Roadmap · Goals","title":"Q3 Roadmap","width":1600}"#,
                          "sorted keys, nil fields omitted")

            let expected = """
                Screenshots for `2026-12-07_1400-Weekly sync`. Times are h:mm:ss from the session start.

                ## Screenshots

                - 0:00:07 `s0001` **kept: 01-q3-roadmap.jpg**. Q3 Roadmap · Goals
                - 0:12:34 `s0002` same as 01. Q3 Roadmap · Goals
                - 1:02:03 `s0003` same as 01 (fuller build). Q3 Roadmap · Goals and more
                - 1:03:20 `s0004` not kept (cap).
                - 1:05:00 `s0005` blank.

                """
            s.expectEqual(try String(contentsOf: manifest.markdownURL, encoding: .utf8), expected, "screenshots.md")

            var second = ScreenshotManifest(folder: folder)
            try second.record(.kept(1), at: 1, title: "Q3 Roadmap", summary: "", jpeg: Data([6]))
            let secondLines = try String(contentsOf: second.jsonlURL, encoding: .utf8).split(separator: "\n")
            s.expectEqual(try secondLines.map { try JSONDecoder().decode(ScreenshotManifestEvent.self, from: Data($0.utf8)).id },
                          ["s0001"], "a new writer starts a fresh JSONL")
        }
    }

    private static func checkSlidePipeline(_ s: CheckSuite) async {
        await s.checkAsync("SlidePipeline: two slides and a repeat; OCR only for candidates, JPEG only for kept; discard") { s in
            let h = PipelineHarness()
            await h.meeting.set(reading: .other(shareTarget), slide: 0)
            var outcomes = await h.ticks(3)
            await h.meeting.set(slide: 1)
            outcomes += await h.ticks(3)
            await h.meeting.set(slide: 0)
            outcomes += await h.ticks(3)
            // The first frame of a new slide is masked as motion against the previous frame.
            s.expectEqual(outcomes, [.idle, .gate(.pending), .decided(.kept(1)),
                                     .gate(.noMaterialChange), .gate(.pending), .decided(.kept(2)),
                                     .gate(.noMaterialChange), .gate(.pending), .decided(.same(1))],
                          "first reading starts nothing; each slide settles; the repeat is the same slide")
            s.expectEqual(try Data(contentsOf: h.folder.appendingPathComponent("01-alpha-plan.jpg")), Data([1]), "slide A bytes")
            s.expectEqual(try Data(contentsOf: h.folder.appendingPathComponent("02-beta-review.jpg")), Data([2]), "slide B bytes")
            let events = try String(contentsOf: h.folder.appendingPathComponent("screenshots.jsonl"), encoding: .utf8)
                .split(separator: "\n").map { try JSONDecoder().decode(ScreenshotManifestEvent.self, from: Data($0.utf8)) }
            s.expectEqual(events.map(\.kind), [.kept, .kept, .same], "manifest kinds")
            s.expectEqual(events.map(\.at), [6, 12, 18], "manifest times from the injected clock")
            s.expectEqual(await h.meeting.captures, 8, "no capture on the first reading")
            s.expectEqual(h.meeting.calls.ocr.withLock { $0 }, 3, "OCR runs only for the 3 candidates")
            s.expectEqual(h.meeting.calls.jpeg.withLock { $0 }, 2, "JPEG encoded only for the 2 kept slides")
            await h.pipeline.discard()
            s.expect(!FileManager.default.fileExists(atPath: h.folder.path), "discard() removes the session folder")
        }

        await s.checkAsync("SlidePipeline: no capture on a non-share tick while active; a restarted share starts a fresh gate") { s in
            let h = PipelineHarness()
            var outcomes: [SlidePipeline.TickOutcome] = []
            for reading in [.other(shareTarget), .other(shareTarget), .none] as [ShareReading] {
                await h.meeting.set(reading: reading)
                outcomes += await h.ticks(1)
            }
            s.expectEqual(await h.meeting.captures, 1, "the .none tick captured nothing although the share is still active")
            s.expect(!FileManager.default.fileExists(atPath: h.folder.path), "no folder before a kept slide")
            for reading in [.other(shareTarget), .none, .none, .none, .other(shareTarget), .other(shareTarget), .other(shareTarget)] as [ShareReading] {
                await h.meeting.set(reading: reading)
                outcomes += await h.ticks(1)
            }
            s.expectEqual(outcomes, [.idle, .gate(.pending), .idle, .decided(.kept(1)), .idle, .idle, .idle,
                                     .idle, .gate(.pending), .decided(.same(1))],
                          "the same slide is a candidate again after the share ends and restarts")
            s.expectEqual(await h.meeting.captures, 4, "captures only on active ticks whose reading is a share")
            await h.pipeline.discard()
        }

        await s.checkAsync("SlidePipeline: a candidate is dropped when the shared surface moves during capture, then saved once stable") { s in
            let h = PipelineHarness()
            let moved = ShareTarget(pid: 7, windowFrame: shareTarget.windowFrame,
                                    surfaceFrame: CGRect(x: 100, y: 80, width: 1000, height: 600))
            await h.meeting.set(reading: .other(shareTarget), slide: 0)
            var outcomes = await h.ticks(2)
            await h.meeting.set(duringCapture: .other(moved))
            outcomes += await h.ticks(1)
            s.expect(!FileManager.default.fileExists(atPath: h.folder.path), "nothing written for the dropped candidate")
            outcomes += await h.ticks(2)
            s.expectEqual(outcomes, [.idle, .gate(.pending), .dropped, .gate(.pending), .decided(.kept(1))], "outcomes")
            s.expect(FileManager.default.fileExists(atPath: h.folder.appendingPathComponent("01-alpha-plan.jpg").path),
                     "the slide is saved once the share is stable")
            s.expectEqual(h.meeting.calls.ocr.withLock { $0 }, 1, "no OCR for the dropped candidate")
            await h.pipeline.discard()
        }

        await s.checkAsync("SlidePipeline: a slide whose JPEG fails is not remembered and is saved as 01 once it settles again") { s in
            let h = PipelineHarness()
            await h.meeting.set(reading: .other(shareTarget), slide: 0, jpegFails: true)
            var outcomes = await h.ticks(3)
            s.expect(!FileManager.default.fileExists(atPath: h.folder.path), "no folder for the unsaved slide")
            await h.meeting.set(jpegFails: false)
            outcomes += await h.ticks(2)
            s.expectEqual(outcomes, [.idle, .gate(.pending), .saveFailed, .gate(.pending), .decided(.kept(1))], "outcomes")
            s.expect(FileManager.default.fileExists(atPath: h.folder.appendingPathComponent("01-alpha-plan.jpg").path),
                     "the retried slide is saved as the first slide")
            await h.pipeline.discard()
        }

        await s.checkAsync("SlidePipeline: a tick in a cancelled task starts no capture") { s in
            let h = PipelineHarness()
            await h.meeting.set(reading: .other(shareTarget), slide: 0)
            var outcomes = await h.ticks(1)
            let pipeline = h.pipeline
            outcomes.append(await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return await pipeline.tick()
            }.value)
            s.expectEqual(outcomes, [.idle, .idle], "the share is active but the cancelled tick is idle")
            s.expectEqual(await h.meeting.captures, 0, "no screenshot after the stop")
            await h.pipeline.discard()
        }
    }

    private static func checkSlideImageFrame(_ s: CheckSuite) {
        s.check("SlideImageFrame: fingerprint row 0 is the image top; JPEG decodes to the same size") { s in
            let (w, h) = (640, 352)
            guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                return s.expect(false, "context")
            }
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: w, height: h))
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: h / 2, width: w, height: h / 2)) // y-up: the top half
            guard let image = context.makeImage(), let frame = SlideImageFrame(image: image) else {
                return s.expect(false, "image frame")
            }
            let half = SlideFingerprint.width * SlideFingerprint.height / 2 - SlideFingerprint.width * 4
            s.expect(frame.fingerprint.samples.prefix(half).allSatisfy { $0 < 16 }, "top rows are black")
            s.expect(frame.fingerprint.samples.suffix(half).allSatisfy { $0 > 239 }, "bottom rows are white")
            s.expectEqual([frame.fingerprint.sourceWidth, frame.fingerprint.sourceHeight], [w, h], "source size")
            guard let jpeg = frame.jpegData(), let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
                  let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                return s.expect(false, "JPEG decodes")
            }
            s.expectEqual([decoded.width, decoded.height], [w, h], "JPEG pixel size")
        }
    }
}

private let shareTarget = ShareTarget(pid: 7, windowFrame: CGRect(x: 0, y: 0, width: 1200, height: 800), surfaceFrame: nil)

/// Counts the lazy work done on fake frames.
private final class FrameCalls: Sendable {
    let ocr = Mutex(0)
    let jpeg = Mutex(0)
}

private struct FakeFrame: SlideFrame {
    let fingerprint: SlideFingerprint
    let title: String
    let jpeg: Data?
    let calls: FrameCalls
    var width: Int { 1600 }
    var height: Int { 1000 }

    func recognizeText() async -> [SlideTextLine] {
        calls.ocr.withLock { $0 += 1 }
        return [SlideTextLine(text: title, box: CGRect(x: 0.1, y: 0.05, width: 0.8, height: 0.1))]
    }

    func jpegData() -> Data? {
        calls.jpeg.withLock { $0 += 1 }
        return jpeg
    }
}

/// A scripted meeting: the current share reading, the slide on screen, and a
/// reading that takes over while the next capture is in flight.
private actor FakeMeeting: ShareReadingSource, SlideFrameSource {
    private static let titles = ["Alpha Plan", "Beta Review"]
    private var reading: ShareReading = .none
    private var slideIndex = 0
    private var duringCapture: ShareReading?
    private var jpegFails = false
    private(set) var captures = 0
    nonisolated let calls = FrameCalls()

    func set(reading: ShareReading? = nil, slide: Int? = nil, duringCapture: ShareReading? = nil, jpegFails: Bool? = nil) {
        if let reading { self.reading = reading }
        if let jpegFails { self.jpegFails = jpegFails }
        if let slide { slideIndex = slide }
        if let duringCapture { self.duringCapture = duringCapture }
    }

    func read() -> ShareReading { reading }

    func capture(_ target: ShareTarget) -> (any SlideFrame)? {
        captures += 1
        if let next = duringCapture { reading = next; duringCapture = nil }
        return FakeFrame(fingerprint: slide(slideIndex), title: Self.titles[slideIndex],
                         jpeg: jpegFails ? nil : Data([UInt8(slideIndex + 1)]), calls: calls)
    }
}

private final class FakeClock: Sendable {
    let seconds = Mutex(0.0)
}

/// A pipeline over a `FakeMeeting` whose clock advances 2 s before each tick.
private final class PipelineHarness: Sendable {
    let meeting = FakeMeeting()
    let clock = FakeClock()
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("alembic-slides-\(UUID().uuidString)")
    let pipeline: SlidePipeline

    init() {
        pipeline = SlidePipeline(shares: meeting, frames: meeting, folder: folder,
                                 sessionTime: { [clock] in clock.seconds.withLock { $0 } })
    }

    func ticks(_ n: Int) async -> [SlidePipeline.TickOutcome] {
        var outcomes: [SlidePipeline.TickOutcome] = []
        for _ in 0..<n {
            clock.seconds.withLock { $0 += 2 }
            outcomes.append(await pipeline.tick())
        }
        return outcomes
    }
}
