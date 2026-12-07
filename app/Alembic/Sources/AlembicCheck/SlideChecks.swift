import Foundation
import AlembicKit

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
    static func checkSlides(_ s: CheckSuite) {
        checkSlideFingerprint(s)
        checkSlideChangeGate(s)
        checkSlideText(s)
        checkSlideDeduper(s)
        checkShareStateAndMarkers(s)
        checkScreenshotGeometry(s)
        checkScreenshotManifest(s)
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
}
