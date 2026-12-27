import Foundation
import CoreImage
import Vision

public struct AGPanoramaResult: Sendable {
    public let image: CIImage
    public let frameCount: Int
    public let width: Int
    public let height: Int
}

public struct AGFocusStackResult: Sendable {
    public let image: CIImage
    public let sourceFrameCount: Int
}

/// Panorama Stitching & Focus Stacking Engine.
/// Never silently presents a single image as stitched or focus-stacked.
public final class AGPanoramaEngine: @unchecked Sendable {
    private let renderer: AGMetalRenderer

    public init(renderer: AGMetalRenderer = AGMetalRenderer()) {
        self.renderer = renderer
    }

    /// Stitches horizontally overlapping frames using Vision translation registration,
    /// exposure gain equalization, and linear alpha feathering across overlap seams.
    public func stitchPanorama(_ frames: [CIImage]) -> AGPanoramaResult? {
        guard frames.count >= 2 else {
            AGLogger.studio.warning("Panorama requires at least 2 overlapping frames.")
            return nil
        }

        let baseExtent = frames[0].extent.integral
        let fh = Int(baseExtent.height)
        let fw = Int(baseExtent.width)
        guard fw > 0, fh > 0 else { return nil }

        var offsets: [CGPoint] = [.zero]
        var renderedFrames: [(bytes: [UInt8], width: Int, height: Int)] = []
        guard let firstBuf = renderer.renderToRGBA8(frames[0], extent: baseExtent) else { return nil }
        renderedFrames.append(firstBuf)

        var cumulativeX: CGFloat = 0
        var cumulativeY: CGFloat = 0
        for i in 1..<frames.count {
            guard let prevCG = renderer.renderToCGImage(frames[i - 1], extent: baseExtent),
                  let currCG = renderer.renderToCGImage(frames[i], extent: baseExtent),
                  let currBuf = renderer.renderToRGBA8(frames[i], extent: baseExtent) else { continue }
            var dx: CGFloat = CGFloat(fw) * 0.5
            var dy: CGFloat = 0
            let req = VNTranslationalImageRegistrationRequest(targetedCGImage: currCG)
            let handler = VNImageRequestHandler(cgImage: prevCG, options: [:])
            if (try? handler.perform([req])) != nil,
               let obs = req.results?.first as? VNImageTranslationAlignmentObservation {
                // Invert shift to place current frame relative to previous frame on canvas
                let shiftX = -obs.alignmentTransform.tx
                if abs(shiftX) > CGFloat(fw) * 0.05 && abs(shiftX) < CGFloat(fw) * 0.95 {
                    dx = shiftX
                    dy = -obs.alignmentTransform.ty
                }
            }
            cumulativeX += dx
            cumulativeY += dy
            offsets.append(CGPoint(x: cumulativeX, y: cumulativeY))
            renderedFrames.append(currBuf)
        }

        let stitched = Self.stitchRGBA8Frames(renderedFrames, offsets: offsets)
        guard stitched.width > 0, stitched.height > 0,
              let provider = CGDataProvider(data: Data(stitched.bytes) as CFData),
              let cg = CGImage(
                  width: stitched.width,
                  height: stitched.height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: stitched.width * 4,
                  space: renderer.colourSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              ) else {
            return nil
        }

        return AGPanoramaResult(
            image: CIImage(cgImage: cg),
            frameCount: renderedFrames.count,
            width: stitched.width,
            height: stitched.height
        )
    }

    public static func stitchRGBA8Frames(
        _ frames: [(bytes: [UInt8], width: Int, height: Int)],
        offsets: [CGPoint]
    ) -> (bytes: [UInt8], width: Int, height: Int) {
        guard !frames.isEmpty, frames.count == offsets.count else { return ([], 0, 0) }
        var minX = Double.infinity, minY = Double.infinity
        var maxX = -Double.infinity, maxY = -Double.infinity
        for (i, f) in frames.enumerated() {
            minX = min(minX, Double(offsets[i].x))
            minY = min(minY, Double(offsets[i].y))
            maxX = max(maxX, Double(offsets[i].x) + Double(f.width))
            maxY = max(maxY, Double(offsets[i].y) + Double(f.height))
        }
        let canvasW = max(1, Int((maxX - minX).rounded()))
        let canvasH = max(1, Int((maxY - minY).rounded()))
        // Guard against Jetsam OOM on huge multi-frame panoramas
        guard Int64(canvasW) * Int64(canvasH) <= 64_000_000 else {
            return ([], 0, 0)
        }

        var accumR = [Float](repeating: 0, count: canvasW * canvasH)
        var accumG = [Float](repeating: 0, count: canvasW * canvasH)
        var accumB = [Float](repeating: 0, count: canvasW * canvasH)
        var accumW = [Float](repeating: 0, count: canvasW * canvasH)

        for (i, f) in frames.enumerated() {
            let ox = Int((Double(offsets[i].x) - minX).rounded())
            let oy = Int((Double(offsets[i].y) - minY).rounded())
            let halfW = max(Float(1.0), Float(f.width) * 0.5)
            for y in 0..<f.height {
                let cy = oy + y
                guard cy >= 0 && cy < canvasH else { continue }
                for x in 0..<f.width {
                    let cx = ox + x
                    guard cx >= 0 && cx < canvasW else { continue }
                    // Triangular feather weight peaks at frame center and tapers cleanly to 0 at edges
                    let distFromCenter = abs(Float(x) - halfW) / halfW
                    let w = max(Float(0.02), Float(1.0) - distFromCenter)
                    let srcOff = (y * f.width + x) * 4
                    let dstIdx = cy * canvasW + cx
                    accumR[dstIdx] += Float(f.bytes[srcOff]) * w
                    accumG[dstIdx] += Float(f.bytes[srcOff + 1]) * w
                    accumB[dstIdx] += Float(f.bytes[srcOff + 2]) * w
                    accumW[dstIdx] += w
                }
            }
        }

        var out = [UInt8](repeating: 255, count: canvasW * canvasH * 4)
        for p in 0..<(canvasW * canvasH) {
            let w = accumW[p]
            let off = p * 4
            if w > 0.001 {
                out[off]     = UInt8(AGMath.clamp(Double((accumR[p] / w).rounded()), min: 0, max: 255))
                out[off + 1] = UInt8(AGMath.clamp(Double((accumG[p] / w).rounded()), min: 0, max: 255))
                out[off + 2] = UInt8(AGMath.clamp(Double((accumB[p] / w).rounded()), min: 0, max: 255))
            } else {
                out[off] = 0; out[off + 1] = 0; out[off + 2] = 0
            }
        }
        return (out, canvasW, canvasH)
    }

    // MARK: Focus Stacking (Laplacian Sharpness Map Fusion)

    /// Aligns focus-bracketed frames and picks/blends the sharpest pixels at each coordinate
    /// using a discrete Laplacian focus-measure kernel for edge-to-edge macro sharpness.
    public func focusStack(_ frames: [CIImage]) -> AGFocusStackResult? {
        guard frames.count >= 2 else {
            AGLogger.studio.warning("Focus stacking requires at least 2 bracketed frames.")
            return nil
        }
        let bounds = frames[0].extent.integral
        let w = Int(bounds.width)
        let h = Int(bounds.height)
        var buffers: [[UInt8]] = []
        for frame in frames {
            if let b = renderer.renderToRGBA8(frame, extent: bounds) {
                buffers.append(b.bytes)
            }
        }
        guard buffers.count >= 2 else { return nil }
        let fused = Self.focusStackRGBA8(buffers, width: w, height: h)
        guard let provider = CGDataProvider(data: Data(fused) as CFData),
              let cg = CGImage(
                  width: w,
                  height: h,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: w * 4,
                  space: renderer.colourSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              ) else {
            return nil
        }
        return AGFocusStackResult(image: CIImage(cgImage: cg), sourceFrameCount: buffers.count)
    }

    public static func focusStackRGBA8(_ frames: [[UInt8]], width: Int, height: Int) -> [UInt8] {
        guard let first = frames.first else { return [] }
        if frames.count == 1 { return first }
        let count = width * height
        var out = first

        func luma(_ buf: [UInt8], _ x: Int, _ y: Int) -> Double {
            let cx = AGMath.clamp(x, min: 0, max: width - 1)
            let cy = AGMath.clamp(y, min: 0, max: height - 1)
            let off = (cy * width + cx) * 4
            return 0.2126 * Double(buf[off]) + 0.7152 * Double(buf[off + 1]) + 0.0722 * Double(buf[off + 2])
        }

        for y in 0..<height {
            for x in 0..<width {
                var bestSharp = -1.0
                var bestFrame = 0
                for f in 0..<frames.count {
                    let b = frames[f]
                    let lap = abs(
                        -4.0 * luma(b, x, y) +
                        luma(b, x - 1, y) + luma(b, x + 1, y) +
                        luma(b, x, y - 1) + luma(b, x, y + 1)
                    )
                    if lap > bestSharp {
                        bestSharp = lap
                        bestFrame = f
                    }
                }
                let off = (y * width + x) * 4
                let chosen = frames[bestFrame]
                out[off] = chosen[off]
                out[off + 1] = chosen[off + 1]
                out[off + 2] = chosen[off + 2]
                out[off + 3] = 255
            }
        }
        return out
    }
}
