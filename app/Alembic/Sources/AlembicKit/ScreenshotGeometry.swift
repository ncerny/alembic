import Foundation

/// Pure geometry for one-shot share screenshots. Frames are in global screen
/// points with a top-left origin unless stated otherwise.
public enum ScreenshotGeometry {
    /// Surfaces smaller than this fall back to the whole window.
    public static let minimumSurfaceSize = CGSize(width: 200, height: 150)
    public static let maxOutputWidth = 1600
    /// Allowed per-edge mismatch when matching a window by frame.
    public static let windowMatchTolerance: CGFloat = 2

    /// One on-screen window as listed front to back by the window server.
    public struct WindowInfo: Sendable, Equatable {
        public let windowID: UInt32
        public let pid: Int32
        public let frame: CGRect
        public let layer: Int

        public init(windowID: UInt32, pid: Int32, frame: CGRect, layer: Int) {
            self.windowID = windowID
            self.pid = pid
            self.frame = frame
            self.layer = layer
        }
    }

    /// The rect to capture in window-local points: the surface clipped to the
    /// window, or the whole window when there is no usable surface.
    public static func cropRect(surface: CGRect?, window: CGRect) -> CGRect {
        let whole = CGRect(origin: .zero, size: window.size)
        guard let surface else { return whole }
        let clipped = surface.intersection(window)
        guard !clipped.isNull,
              clipped.width >= minimumSurfaceSize.width,
              clipped.height >= minimumSurfaceSize.height else { return whole }
        return clipped.offsetBy(dx: -window.minX, dy: -window.minY)
    }

    /// Pixel size for a crop: aspect preserved, at most `maxWidth` wide, never
    /// larger than crop x scale, each side at least 2.
    public static func outputSize(crop: CGSize, scale: CGFloat, maxWidth: Int = maxOutputWidth) -> (width: Int, height: Int) {
        let nativeWidth = max(0, crop.width * scale)
        let nativeHeight = max(0, crop.height * scale)
        let factor = nativeWidth > CGFloat(maxWidth) ? CGFloat(maxWidth) / nativeWidth : 1
        let width = Int((nativeWidth * factor).rounded(.down))
        let height = Int((nativeHeight * factor).rounded(.down))
        return (max(2, width), max(2, height))
    }

    /// The first layer-0 window of `pid` whose frame matches `axFrame` within
    /// the tolerance on every edge.
    public static func matchWindow(pid: Int32, axFrame: CGRect, windows: [WindowInfo]) -> UInt32? {
        let t = windowMatchTolerance
        return windows.first { w in
            w.pid == pid && w.layer == 0
                && abs(w.frame.minX - axFrame.minX) <= t && abs(w.frame.minY - axFrame.minY) <= t
                && abs(w.frame.maxX - axFrame.maxX) <= t && abs(w.frame.maxY - axFrame.maxY) <= t
        }?.windowID
    }
}
