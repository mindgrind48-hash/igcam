import Foundation
import CoreVideo
import CoreImage
import Accelerate

public struct AGHistogramData: Sendable, Equatable {
    public let binCount: Int
    public let luminance: [Float]          // Normalized 0...1
    public let red: [Float]
    public let green: [Float]
    public let blue: [Float]
    public let highlightClipPercent: Double // 0...100
    public let shadowClipPercent: Double    // 0...100
    public let meanLuminance: Double        // 0...1

    public static func empty(binCount: Int = 64) -> AGHistogramData {
        AGHistogramData(
            binCount: binCount,
            luminance: Array(repeating: 0, count: binCount),
            red: Array(repeating: 0, count: binCount),
            green: Array(repeating: 0, count: binCount),
            blue: Array(repeating: 0, count: binCount),
            highlightClipPercent: 0,
            shadowClipPercent: 0,
            meanLuminance: 0
        )
    }
}

public final class AGMonitoringAnalyzer: @unchecked Sendable {
    public let binCount: Int

    public init(binCount: Int = 64) {
        self.binCount = max(16, binCount)
    }

    /// Computes a fast luminance + clipping histogram directly from a bi-planar YUV `CVPixelBuffer` (TN3121 path)
    /// without allocating a full BGRA conversion buffer.
    public func analyze(pixelBuffer: CVPixelBuffer, step: Int = 6) -> AGHistogramData {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let strideStep = max(1, step)

        var lumaBins = Array(repeating: Float(0), count: binCount)
        var rBins = Array(repeating: Float(0), count: binCount)
        var gBins = Array(repeating: Float(0), count: binCount)
        var bBins = Array(repeating: Float(0), count: binCount)
        var hiClip = 0
        var shClip = 0
        var total = 0
        var sumLuma = 0.0

        if format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
           format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
            guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
                  let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else {
                return .empty(binCount: binCount)
            }
            let yWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let yHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            let yRowBytes = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            let uvRowBytes = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
            let yPtr = yBase.assumingMemoryBound(to: UInt8.self)
            let uvPtr = uvBase.assumingMemoryBound(to: UInt8.self)
            let isFullRange = (format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)

            var y = 0
            while y < yHeight {
                let yRow = yPtr + y * yRowBytes
                let uvRow = uvPtr + (y >> 1) * uvRowBytes
                var x = 0
                while x < yWidth {
                    let rawY = Double(yRow[x])
                    let luma = isFullRange ? (rawY / 255.0) : AGMath.clamp((rawY - 16.0) / 219.0, min: 0.0, max: 1.0)
                    let uvIdx = (x >> 1) * 2
                    let cb = (Double(uvRow[uvIdx]) - 128.0) / 255.0
                    let cr = (Double(uvRow[uvIdx + 1]) - 128.0) / 255.0

                    let r = AGMath.clamp(luma + 1.402 * cr, min: 0.0, max: 1.0)
                    let g = AGMath.clamp(luma - 0.344136 * cb - 0.714136 * cr, min: 0.0, max: 1.0)
                    let b = AGMath.clamp(luma + 1.772 * cb, min: 0.0, max: 1.0)

                    lumaBins[min(binCount - 1, Int(luma * Double(binCount - 1)))] += 1
                    rBins[min(binCount - 1, Int(r * Double(binCount - 1)))] += 1
                    gBins[min(binCount - 1, Int(g * Double(binCount - 1)))] += 1
                    bBins[min(binCount - 1, Int(b * Double(binCount - 1)))] += 1
                    if luma >= 0.985 { hiClip += 1 }
                    if luma <= 0.015 { shClip += 1 }
                    sumLuma += luma
                    total += 1
                    x += strideStep
                }
                y += strideStep
            }
        } else if format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                  format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange {
            guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
                  let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else {
                return .empty(binCount: binCount)
            }
            let yWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let yHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            let yRowWords = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0) / MemoryLayout<UInt16>.stride
            let uvHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
            let uvRowWords = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1) / MemoryLayout<UInt16>.stride
            guard uvHeight > 0, uvRowWords > 0 else { return .empty(binCount: binCount) }
            let yPtr = yBase.assumingMemoryBound(to: UInt16.self)
            let uvPtr = uvBase.assumingMemoryBound(to: UInt16.self)
            let isFullRange = (format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)
            var y = 0
            while y < yHeight {
                let uvY = min(uvHeight - 1, y >> 1)
                let yRow = yPtr + y * yRowWords
                let uvRow = uvPtr + uvY * uvRowWords
                var x = 0
                while x < yWidth {
                    // 10-bit x420 (P010) stores 10 significant bits in upper MSBs (shift right by 6)
                    let rawY10 = Double(yRow[x] >> 6)
                    let luma = isFullRange
                        ? AGMath.clamp(rawY10 / 1023.0, min: 0.0, max: 1.0)
                        : AGMath.clamp((rawY10 - 64.0) / 876.0, min: 0.0, max: 1.0)
                    let uvIdx = (x >> 1) * 2
                    let cb: Double
                    let cr: Double
                    if uvIdx + 1 < uvRowWords {
                        let cb10 = Double(uvRow[uvIdx] >> 6)
                        let cr10 = Double(uvRow[uvIdx + 1] >> 6)
                        let chromaScale = isFullRange ? 1023.0 : 896.0
                        cb = (cb10 - 512.0) / chromaScale
                        cr = (cr10 - 512.0) / chromaScale
                    } else {
                        cb = 0.0
                        cr = 0.0
                    }

                    // BT.2020 non-constant-luminance YCbCr -> RGB reconstruction for 10-bit HDR/Log buffers
                    let r = AGMath.clamp(luma + 1.4746 * cr, min: 0.0, max: 1.0)
                    let g = AGMath.clamp(luma - 0.16455 * cb - 0.57135 * cr, min: 0.0, max: 1.0)
                    let b = AGMath.clamp(luma + 1.8814 * cb, min: 0.0, max: 1.0)

                    lumaBins[min(binCount - 1, Int(luma * Double(binCount - 1)))] += 1
                    rBins[min(binCount - 1, Int(r * Double(binCount - 1)))] += 1
                    gBins[min(binCount - 1, Int(g * Double(binCount - 1)))] += 1
                    bBins[min(binCount - 1, Int(b * Double(binCount - 1)))] += 1
                    if luma >= 0.985 { hiClip += 1 }
                    if luma <= 0.015 { shClip += 1 }
                    sumLuma += luma
                    total += 1
                    x += strideStep
                }
                y += strideStep
            }
        } else if !CVPixelBufferIsPlanar(pixelBuffer),
                  format == kCVPixelFormatType_32BGRA,
                  let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            var y = 0
            while y < height {
                let row = ptr + y * bpr
                var x = 0
                while x < width {
                    let px = row + x * 4
                    let b = Double(px[0]) / 255.0
                    let g = Double(px[1]) / 255.0
                    let r = Double(px[2]) / 255.0
                    let luma = AGMath.luminance(r: r, g: g, b: b)
                    lumaBins[min(binCount - 1, Int(luma * Double(binCount - 1)))] += 1
                    rBins[min(binCount - 1, Int(r * Double(binCount - 1)))] += 1
                    gBins[min(binCount - 1, Int(g * Double(binCount - 1)))] += 1
                    bBins[min(binCount - 1, Int(b * Double(binCount - 1)))] += 1
                    if luma >= 0.985 { hiClip += 1 }
                    if luma <= 0.015 { shClip += 1 }
                    sumLuma += luma
                    total += 1
                    x += strideStep
                }
                y += strideStep
            }
        }

        guard total > 0 else { return .empty(binCount: binCount) }
        return Self.normalize(
            binCount: binCount,
            luma: lumaBins, r: rBins, g: gBins, b: bBins,
            hiClip: hiClip, shClip: shClip, total: total, sumLuma: sumLuma
        )
    }

    /// Computes exact histogram & clipping statistics from raw RGBA8 pixel buffer (used by tests & editor).
    public func analyzeRGBA8(_ bytes: [UInt8], width: Int, height: Int) -> AGHistogramData {
        guard width > 0, height > 0, bytes.count >= width * height * 4 else {
            return .empty(binCount: binCount)
        }
        var lumaBins = Array(repeating: Float(0), count: binCount)
        var rBins = Array(repeating: Float(0), count: binCount)
        var gBins = Array(repeating: Float(0), count: binCount)
        var bBins = Array(repeating: Float(0), count: binCount)
        var hiClip = 0
        var shClip = 0
        var sumLuma = 0.0
        let total = width * height

        for i in 0..<total {
            let offset = i * 4
            let r = Double(bytes[offset]) / 255.0
            let g = Double(bytes[offset + 1]) / 255.0
            let b = Double(bytes[offset + 2]) / 255.0
            let luma = AGMath.luminance(r: r, g: g, b: b)
            lumaBins[min(binCount - 1, Int(luma * Double(binCount - 1)))] += 1
            rBins[min(binCount - 1, Int(r * Double(binCount - 1)))] += 1
            gBins[min(binCount - 1, Int(g * Double(binCount - 1)))] += 1
            bBins[min(binCount - 1, Int(b * Double(binCount - 1)))] += 1
            if luma >= 0.985 { hiClip += 1 }
            if luma <= 0.015 { shClip += 1 }
            sumLuma += luma
        }

        return Self.normalize(
            binCount: binCount,
            luma: lumaBins, r: rBins, g: gBins, b: bBins,
            hiClip: hiClip, shClip: shClip, total: total, sumLuma: sumLuma
        )
    }

    private static func normalize(
        binCount: Int,
        luma: [Float], r: [Float], g: [Float], b: [Float],
        hiClip: Int, shClip: Int, total: Int, sumLuma: Double
    ) -> AGHistogramData {
        let maxVal = max(luma.max() ?? 1, max(r.max() ?? 1, max(g.max() ?? 1, b.max() ?? 1)), 1.0)
        return AGHistogramData(
            binCount: binCount,
            luminance: luma.map { $0 / maxVal },
            red: r.map { $0 / maxVal },
            green: g.map { $0 / maxVal },
            blue: b.map { $0 / maxVal },
            highlightClipPercent: Double(hiClip) * 100.0 / Double(total),
            shadowClipPercent: Double(shClip) * 100.0 / Double(total),
            meanLuminance: sumLuma / Double(total)
        )
    }
}
