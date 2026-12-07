import AlembicKit
import Foundation

/// Live diagnostic: `swift run AlembicCheck slides-capture-probe --window-id <id>
/// [--interval <s>] [--seconds <n>] [--crop x,y,w,h] [--out <dir>]`. Runs the real
/// `SlidePipeline` against one window, treated as a share. Needs Screen Recording only.
enum SlidesCaptureProbe {
    /// Reports the window as another participant's share; `crop` is window-local points.
    private struct FixedWindowShare: ShareReadingSource {
        let windowID: UInt32
        let crop: CGRect?

        func read() async -> ShareReading {
            guard let window = SlideWindowScreenshotter.onScreenWindows().first(where: { $0.windowID == windowID })
            else { return .none }
            let surface = crop?.offsetBy(dx: window.frame.minX, dy: window.frame.minY)
            return .other(ShareTarget(pid: window.pid, windowFrame: window.frame, surfaceFrame: surface))
        }
    }

    /// Times each capture of the real screenshotter.
    private actor TimedFrames: SlideFrameSource {
        let inner = SlideWindowScreenshotter()
        private(set) var lastMilliseconds: Double?
        private(set) var captures = 0

        func capture(_ target: ShareTarget) async -> (any SlideFrame)? {
            let start = ContinuousClock.now
            let frame = await inner.capture(target)
            lastMilliseconds = (ContinuousClock.now - start) / .milliseconds(1)
            if frame != nil { captures += 1 }
            return frame
        }

        func takeLast() -> Double? {
            defer { lastMilliseconds = nil }
            return lastMilliseconds
        }
    }

    static func run(arguments: [String]) async {
        var windowID: UInt32?, interval = 2.0, seconds = 60.0, crop: CGRect?, out: String?
        var iterator = arguments.makeIterator()
        while let arg = iterator.next() {
            let value = iterator.next()
            switch arg {
            case "--window-id": windowID = value.flatMap(UInt32.init)
            case "--interval": interval = value.flatMap(Double.init) ?? interval
            case "--seconds": seconds = value.flatMap(Double.init) ?? seconds
            case "--crop":
                let parts = (value ?? "").split(separator: ",").compactMap { Double($0) }
                guard parts.count == 4 else { fail("--crop needs x,y,w,h in window-local points") }
                crop = CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
            case "--out": out = value
            default: fail("unrecognized argument \"\(arg)\"")
            }
        }
        guard let windowID else { fail("--window-id <CGWindowID> is required") }
        guard CapturePreflight.screenRecordingStatus() == .authorized else {
            fail("this process is not authorized for Screen Recording. Grant your terminal app access in System Settings → Privacy & Security → Screen Recording, then re-run.")
        }

        let folder = out.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("alembic-slides-probe-\(UUID().uuidString)")
        if out != nil {
            print("⚠️  This tool saves screenshots and OCR text of the window. Do not commit or share files under \(folder.path) without reviewing them.")
        }

        let start = ContinuousClock.now
        let elapsed: @Sendable () -> Double = { (ContinuousClock.now - start) / .seconds(1) }
        let frames = TimedFrames()
        let pipeline = SlidePipeline(
            shares: FixedWindowShare(windowID: windowID, crop: crop), frames: frames, folder: folder,
            sessionTime: elapsed, configuration: .init(pollInterval: interval),
            onDiagnostic: { print("  diagnostic: \($0)") })

        var ticks = 0, candidates = 0, kept = 0
        while elapsed() < seconds {
            let outcome = await pipeline.tick()
            ticks += 1
            switch outcome {
            case .dropped, .saveFailed: candidates += 1
            case .decided(let decision):
                candidates += 1
                if case .kept = decision { kept += 1 }
            default: break
            }
            let ms = await frames.takeLast().map { String(format: "%.1f ms", $0) } ?? "no capture"
            print(String(format: "t=%6.1fs  %@  (%@)", elapsed(), "\(outcome)", ms))
            try? await Task.sleep(for: .seconds(interval))
        }

        let captures = await frames.captures
        print("slides-capture-probe: ticks=\(ticks) captures=\(captures) candidates=\(candidates) kept=\(kept) "
              + String(format: "cpu=%.2fs wall=%.1fs", cpuSeconds(), elapsed()))
        if out != nil {
            print("slides-capture-probe: session folder \(folder.path)")
        } else {
            await pipeline.discard()
        }
    }

    private static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6
        let system = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
        return user + system
    }

    private static func fail(_ message: String) -> Never {
        print("slides-capture-probe: \(message)")
        exit(1)
    }
}
