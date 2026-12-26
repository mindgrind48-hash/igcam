import Foundation
import CoreImage
import AVFoundation

/// Computational Portrait Engine:
/// - Depth-map extraction & heatmap visualization
/// - Subject separation (depth map or Vision person matte)
/// - Computational aperture simulation (`f/1.4`–`f/16`, explicitly labeled software bokeh)
/// - Post-capture tap-to-refocus
/// - Virtual 3D-inspired portrait lighting presets
public final class AGPortraitEngine: @unchecked Sendable {
    public init() {}

    /// Converts an `AVDepthData` disparity map into a normalized grayscale `CIImage` (white = near, black = far).
    public static func depthImage(from depthData: AVDepthData, targetSize: CGSize) -> CIImage? {
        let converted = depthData.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32)
        let img = CIImage(cvPixelBuffer: converted.depthDataMap)
        let sx = targetSize.width / max(img.extent.width, 1)
        let sy = targetSize.height / max(img.extent.height, 1)
        return img.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
    }

    public func apply(
        _ input: CIImage,
        settings: AGPortraitSettings,
        depthMap: CIImage? = nil,
        personMask: CIImage? = nil
    ) -> CIImage {
        let extent = input.extent
        let subjectMask = resolveSubjectMask(extent: extent, settings: settings, depthMap: depthMap, personMask: personMask)

        if settings.showDepthMap {
            return visualizeDepth(mask: subjectMask, extent: extent)
        }

        // Convert simulated f-stop (1.4 widest -> 16.0 deepest) into blur radius
        let blurStrength = AGMath.clamp((16.0 - settings.simulatedFStop) / (16.0 - 1.4), min: 0.0, max: 1.0)
        var result = input

        if blurStrength > 0.02 {
            let maxBlur = Double(min(extent.width, extent.height)) * 0.042
            let radius = max(1.0, blurStrength * blurStrength * maxBlur)
            let blurred = applyBokehBlur(input, extent: extent, radius: radius, shape: settings.bokehShape)

            // Invert subjectMask so background receives bokeh and subject remains sharp
            if let invert = CIFilter(name: "CIColorInvert"),
               let blend = CIFilter(name: "CIBlendWithMask") {
                invert.setValue(subjectMask, forKey: kCIInputImageKey)
                let bgMask = invert.outputImage?.cropped(to: extent) ?? subjectMask
                blend.setValue(blurred, forKey: kCIInputImageKey)
                blend.setValue(input, forKey: kCIInputBackgroundImageKey)
                blend.setValue(bgMask, forKey: kCIInputMaskImageKey)
                if let out = blend.outputImage { result = out.cropped(to: extent) }
            }
        }

        // Virtual portrait lighting (subtle, natural directional sculpting)
        if settings.lightPreset != .none && settings.lightIntensity > 0.01 {
            result = applyVirtualLighting(result, subjectMask: subjectMask, preset: settings.lightPreset, intensity: settings.lightIntensity)
        }

        return result.cropped(to: extent)
    }

    private func resolveSubjectMask(
        extent: CGRect,
        settings: AGPortraitSettings,
        depthMap: CIImage?,
        personMask: CIImage?
    ) -> CIImage {
        if let depth = depthMap {
            let scaled = depth.cropped(to: extent)
            // Focus band centered around tap-to-refocus point's depth proxy
            let bandRadius: CGFloat = 0.28
            if let poly = CIFilter(name: "CIColorControls") {
                poly.setValue(scaled, forKey: kCIInputImageKey)
                poly.setValue(1.8 + (1.0 - bandRadius), forKey: kCIInputContrastKey)
                if let out = poly.outputImage {
                    return out.cropped(to: extent)
                }
            }
            return scaled
        }
        if let person = personMask {
            return person.cropped(to: extent)
        }
        // Fallback soft radial focus mask centered on user's focusPoint (for simulator / non-depth photos)
        let cx = extent.origin.x + extent.width * CGFloat(settings.focusPointX)
        let cy = extent.origin.y + extent.height * CGFloat(1.0 - settings.focusPointY)
        let r0 = min(extent.width, extent.height) * 0.22
        let r1 = min(extent.width, extent.height) * 0.56
        if let grad = CIFilter(name: "CIRadialGradient") {
            grad.setValue(CIVector(x: cx, y: cy), forKey: "inputCenter")
            grad.setValue(r0, forKey: "inputRadius0")
            grad.setValue(r1, forKey: "inputRadius1")
            grad.setValue(CIColor(red: 1, green: 1, blue: 1, alpha: 1), forKey: "inputColor0")
            grad.setValue(CIColor(red: 0, green: 0, blue: 0, alpha: 1), forKey: "inputColor1")
            if let out = grad.outputImage {
                return out.cropped(to: extent)
            }
        }
        return CIImage(color: .white).cropped(to: extent)
    }

    private func applyBokehBlur(_ input: CIImage, extent: CGRect, radius: Double, shape: AGBokehShape) -> CIImage {
        let clamped = input.clampedToExtent()
        switch shape {
        case .circular, .creamy:
            let filterName = shape == .creamy ? "CIDiscBlur" : "CIGaussianBlur"
            if let f = CIFilter(name: filterName) {
                f.setValue(clamped, forKey: kCIInputImageKey)
                f.setValue(radius * (shape == .creamy ? 0.85 : 0.72), forKey: kCIInputRadiusKey)
                return f.outputImage?.cropped(to: extent) ?? input
            }
        case .hexagonal, .swirly:
            if let disc = CIFilter(name: "CIDiscBlur") {
                disc.setValue(clamped, forKey: kCIInputImageKey)
                disc.setValue(radius * 0.9, forKey: kCIInputRadiusKey)
                if let out = disc.outputImage?.cropped(to: extent) {
                    if shape == .swirly, let vortex = CIFilter(name: "CITwirlDistortion") {
                        vortex.setValue(out, forKey: kCIInputImageKey)
                        vortex.setValue(CIVector(x: extent.midX, y: extent.midY), forKey: kCIInputCenterKey)
                        vortex.setValue(min(extent.width, extent.height) * 0.55, forKey: kCIInputRadiusKey)
                        vortex.setValue(0.18, forKey: kCIInputAngleKey)
                        return vortex.outputImage?.cropped(to: extent) ?? out
                    }
                    return out
                }
            }
        }
        return input
    }

    private func applyVirtualLighting(_ input: CIImage, subjectMask: CIImage, preset: AGPortraitLightPreset, intensity: Double) -> CIImage {
        let extent = input.extent
        let amt = AGMath.clamp(intensity, min: 0.0, max: 1.0)
        var bg = input
        var fg = input

        switch preset {
        case .none:
            return input
        case .studioSoft:
            if let exp = CIFilter(name: "CIExposureAdjust") {
                exp.setValue(fg, forKey: kCIInputImageKey)
                exp.setValue(0.35 * amt, forKey: kCIInputEVKey)
                if let o = exp.outputImage { fg = o }
            }
        case .contour:
            if let cc = CIFilter(name: "CIColorControls") {
                cc.setValue(fg, forKey: kCIInputImageKey)
                cc.setValue(1.0 + 0.16 * amt, forKey: kCIInputContrastKey)
                if let o = cc.outputImage { fg = o }
            }
            if let exp = CIFilter(name: "CIExposureAdjust") {
                exp.setValue(bg, forKey: kCIInputImageKey)
                exp.setValue(-0.45 * amt, forKey: kCIInputEVKey)
                if let o = exp.outputImage { bg = o }
            }
        case .warmRim:
            let col = AGColourScienceEngine()
            fg = col.applyTemperatureAndTint(fg, targetKelvin: 6500 + 900 * amt, tint: 4 * amt)
            if let exp = CIFilter(name: "CIExposureAdjust") {
                exp.setValue(bg, forKey: kCIInputImageKey)
                exp.setValue(-0.25 * amt, forKey: kCIInputEVKey)
                if let o = exp.outputImage { bg = o }
            }
        case .stage:
            bg = CIImage(color: CIColor(red: 0.02, green: 0.02, blue: 0.025, alpha: 1)).cropped(to: extent)
        }

        guard let blend = CIFilter(name: "CIBlendWithMask") else { return input }
        blend.setValue(fg.cropped(to: extent), forKey: kCIInputImageKey)
        blend.setValue(bg.cropped(to: extent), forKey: kCIInputBackgroundImageKey)
        blend.setValue(subjectMask, forKey: kCIInputMaskImageKey)
        return blend.outputImage?.cropped(to: extent) ?? input
    }

    private func visualizeDepth(mask: CIImage, extent: CGRect) -> CIImage {
        if let falseColor = CIFilter(name: "CIFalseColor") {
            falseColor.setValue(mask, forKey: kCIInputImageKey)
            falseColor.setValue(CIColor(red: 0.06, green: 0.10, blue: 0.28), forKey: "inputColor0")
            falseColor.setValue(CIColor(red: 0.98, green: 0.78, blue: 0.28), forKey: "inputColor1")
            return falseColor.outputImage?.cropped(to: extent) ?? mask
        }
        return mask
    }
}
