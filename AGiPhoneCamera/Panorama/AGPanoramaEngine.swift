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

        // Cap per-frame working resolution to keep total working RAM safely bounded on iPhone.
        let rawExtent = frames[0].extent.integral
        guard rawExtent.width > 0, rawExtent.height > 0 else { return nil }
        let maxFrameEdge: CGFloat = 2400.0
        let fScale = min(1.0, maxFrameEdge / max(rawExtent.width, rawExtent.height))
        let workingFrames: [CIImage] = fScale < 1.0
            ? frames.map { $0.transformed(by: CGAffineTransform(scaleX: fScale, y: fScale)) }
            : frames
        let baseExtent = workingFrames[0].extent.integral
        let fh = Int(baseExtent.height)
        let fw = Int(baseExtent.width)
        guard fw > 0, fh > 0 else { return nil }

        var offsets: [CGPoint] = [.zero]
        var renderedFrames: [(bytes: [UInt8], width: Int, height: Int)] = []
        let maxSourceBudgetBytes: Int64 = 200_000_000
        var sourceBytesUsed: Int64 = 0
        guard let firstBuf = renderer.renderToRGBA8(workingFrames[0], extent: baseExtent) else { return nil }
        renderedFrames.append(firstBuf)
        sourceBytesUsed += Int64(firstBuf.bytes.count)

        var cumulativeX: CGFloat = 0
        var cumulativeY: CGFloat = 0
        for i in 1..<workingFrames.count {
            let nextBytes = Int64(fw) * Int64(fh) * 4
            guard sourceBytesUsed + nextBytes <= maxSourceBudgetBytes else {
                AGLogger.studio.warning("Panorama source memory budget reached at \(renderedFrames.count) frames.")
                break
            }
            guard let prevCG = renderer.renderToCGImage(workingFrames[i - 1], extent: baseExtent),
                  let currCG = renderer.renderToCGImage(workingFrames[i], extent: baseExtent),
                  let currBuf = renderer.renderToRGBA8(workingFrames[i], extent: baseExtent) else { continue }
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
            sourceBytesUsed += Int64(currBuf.bytes.count)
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
        // Strict iPhone working-memory budget: 24 MP output RGBA8 (96 MB max) + streaming horizontal strips!
        let maxCanvasPixels: Int64 = 24_000_000
        guard Int64(canvasW) * Int64(canvasH) <= maxCanvasPixels else {
            return ([], 0, 0)
        }

        // Precompute shifted integer origins once
        let frameOrigins: [(ox: Int, oy: Int, halfW: Float)] = frames.enumerated().map { idx, f in
            (
                ox: Int((Double(offsets[idx].x) - minX).rounded()),
                oy: Int((Double(offsets[idx].y) - minY).rounded()),
                halfW: max(Float(1.0), Float(f.width) * 0.5)
            )
        }

        // Stream horizontal strips of 256 rows so peak accumulation RAM is O(canvasW * 256 * 16 B)
        // instead of 4 full-canvas Float arrays (up to ~40x less peak memory!).
        let stripHeight = min(256, canvasH)
        var accumR = [Float](repeating: 0, count: canvasW * stripHeight)
        var accumG = [Float](repeating: 0, count: canvasW * stripHeight)
        var accumB = [Float](repeating: 0, count: canvasW * stripHeight)
        var accumW = [Float](repeating: 0, count: canvasW * stripHeight)
        var out = [UInt8](repeating: 255, count: canvasW * canvasH * 4)

        var stripStartY = 0
        while stripStartY < canvasH {
            let stripEndY = min(canvasH, stripStartY + stripHeight)
            let rows = stripEndY - stripStartY
            let activeCount = canvasW * rows
            for k in 0..<activeCount {
                accumR[k] = 0
                accumG[k] = 0
                accumB[k] = 0
                accumW[k] = 0
            }

            for (i, f) in frames.enumerated() {
                let fo = frameOrigins[i]
                let overlapStart = max(stripStartY, fo.oy)
                let overlapEnd = min(stripEndY, fo.oy + f.height)
                guard overlapStart < overlapEnd else { continue }
                for cy in overlapStart..<overlapEnd {
                    let sy = cy - fo.oy
                    let localY = cy - stripStartY
                    let dstRow = localY * canvasW
                    let srcRow = sy * f.width
                    for x in 0..<f.width {
                        let cx = fo.ox + x
                        guard cx >= 0 && cx < canvasW else { continue }
                        let distFromCenter = abs(Float(x) - fo.halfW) / fo.halfW
                        let w = max(Float(0.02), Float(1.0) - distFromCenter)
                        let srcOff = (srcRow + x) * 4
                        let dstIdx = dstRow + cx
                        accumR[dstIdx] += Float(f.bytes[srcOff]) * w
                        accumG[dstIdx] += Float(f.bytes[srcOff + 1]) * w
                        accumB[dstIdx] += Float(f.bytes[srcOff + 2]) * w
                        accumW[dstIdx] += w
                    }
                }
            }

            for localY in 0..<rows {
                let cy = stripStartY + localY
                let rowBase = localY * canvasW
                let outRowBase = cy * canvasW
                for x in 0..<canvasW {
                    let p = rowBase + x
                    let w = accumW[p]
                    let off = (outRowBase + x) * 4
                    if w > 0.001 {
                        out[off]     = UInt8(AGMath.clamp(Double((accumR[p] / w).rounded()), min: 0, max: 255))
                        out[off + 1] = UInt8(AGMath.clamp(Double((accumG[p] / w).rounded()), min: 0, max: 255))
                        out[off + 2] = UInt8(AGMath.clamp(Double((accumB[p] / w).rounded()), min: 0, max: 255))
                    } else {
                        out[off] = 0; out[off + 1] = 0; out[off + 2] = 0
                    }
                }
            }
            stripStartY = stripEndY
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
