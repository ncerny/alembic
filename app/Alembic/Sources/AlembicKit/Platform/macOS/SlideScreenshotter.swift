import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import Vision

/// One-shot window screenshots via `SCScreenshotManager`. Never starts a
/// capture stream, so macOS does not mark the screen as shared.
public actor SlideWindowScreenshotter: SlideFrameSource {
    private var windows: [UInt32: SCWindow] = [:]

    public init() {}

    /// On-screen windows, front to back, from the window server.
    public static func onScreenWindows() -> [ScreenshotGeometry.WindowInfo] {
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]]) ?? []
        return list.compactMap { dict in
            guard let id = dict[kCGWindowNumber as String] as? Int,
                  let pid = dict[kCGWindowOwnerPID as String] as? Int32,
                  let layer = dict[kCGWindowLayer as String] as? Int,
                  let bounds = dict[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return nil }
            return ScreenshotGeometry.WindowInfo(windowID: UInt32(id), pid: pid, frame: frame, layer: layer)
        }
    }

    /// Screenshots the target's surface (or whole window); nil on any failure.
    public func capture(_ target: ShareTarget) async -> (any SlideFrame)? {
        guard let id = ScreenshotGeometry.matchWindow(
                  pid: target.pid, axFrame: target.windowFrame, windows: Self.onScreenWindows()),
              let window = await window(id) else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let crop = ScreenshotGeometry.cropRect(surface: target.surfaceFrame, window: target.windowFrame)
        let size = ScreenshotGeometry.outputSize(crop: crop.size, scale: CGFloat(filter.pointPixelScale))
        let configuration = SCStreamConfiguration()
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.sourceRect = crop
        configuration.width = size.width
        configuration.height = size.height
        do {
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            return SlideImageFrame(image: image)
        } catch {
            windows = [:]
            return nil
        }
    }

    private func window(_ id: UInt32) async -> SCWindow? {
        if let cached = windows[id] { return cached }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        else { return nil }
        windows = Dictionary(content.windows.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
        return windows[id]
    }
}

/// A captured image as a slide frame: grayscale fingerprint up front, OCR and
/// JPEG encoding on demand.
public struct SlideImageFrame: SlideFrame {
    private let image: CGImage
    public let fingerprint: SlideFingerprint
    public var width: Int { image.width }
    public var height: Int { image.height }

    /// Nil when the image cannot be drawn into the fingerprint context.
    public init?(image: CGImage) {
        let w = SlideFingerprint.width, h = SlideFingerprint.height
        var samples = [UInt8](repeating: 0, count: w * h)
        // A bitmap context's first row is the top of what is drawn upright into it.
        let drawn = samples.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        self.image = image
        self.fingerprint = SlideFingerprint(sourceWidth: image.width, sourceHeight: image.height, samples: samples)
    }

    /// Vision text lines with boxes flipped to a top-left origin.
    public func recognizeText() async -> [SlideTextLine] {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        guard let observations = try? await request.perform(on: image) else { return [] }
        return observations.compactMap { observation in
            guard let text = observation.topCandidates(1).first?.string else { return nil }
            let box = observation.boundingBox
            return SlideTextLine(text: text, box: CGRect(
                x: box.origin.x, y: 1 - box.origin.y - box.height, width: box.width, height: box.height))
        }
    }

    /// JPEG at quality 0.75, or nil when encoding fails.
    public func jpegData() -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(
            destination, image, [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
