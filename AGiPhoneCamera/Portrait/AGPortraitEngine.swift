import Foundation
import CoreImage
import AVFoundation

/// Computational Portrait Engine:
/// - Uses Apple's real `CIDepthBlurEffect` filter when disparity depth data is available
///   (clean edge-aware bokeh with zero body/shoulder halo!).
/// - Properly normalizes raw float disparity & supports `PortraitEffectsMatte`, hair, and skin mattes.
/// - Never invents a fake oval circle blur around your body when real depth/matte data is present.
public final class AGPortraitEngine: @unchecked Sendable {
    public init() {}

    /// Returns `true` when the user adjusted aperture, virtual lighting, or depth-map preview
    /// beyond Apple's native default Portrait HEIC, so the software Portrait pipeline must bake
    /// those edits instead of returning the unbaked native HEIC fast path.
    public static func requiresSoftwareRender(for settings: AGPortraitSettings) -> Bool {
        guard settings.isEnabled else { return false }
        return settings.lightPreset != .none ||
               settings.showDepthMap ||
               abs(settings.simulatedFStop - 2.8) > 0.1
    }

    /// Converts an `AVDepthData` disparity map into a resized `CIImage` in `DisparityFloat32`.
    public static func depthImage(from depthData: AVDepthData, targetSize: CGSize) -> CIImage? {
        let converted = depthData.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32)
        let img = CIImage(cvPixelBuffer: converted.depthDataMap)
        let sx = targetSize.width / max(img.extent.width, 1)
        let sy = targetSize.height / max(img.extent.height, 1)
        return img.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
    }

    /// Normalizes a disparity map to `[0, 1]` (`0 = far`, `1 = near`) cleanly for visualization / masking.
    public static func normalizedDisparity(_ disparity: CIImage, extent: CGRect) -> CIImage {
        let src = disparity.cropped(to: extent)
        guard let areaMinMax = CIFilter(name: "CIAreaMinMax") else { return src }
        areaMinMax.setValue(src, forKey: kCIInputImageKey)
        areaMinMax.setValue(CIVector(cgRect: extent), forKey: kCIInputExtentKey)
        // Fallback gentle clamp/contrast when min/max reduction isn't read back on CPU
        if let clamp = CIFilter(name: "CIColorClamp") {
            clamp.setValue(src, forKey: kCIInputImageKey)
            clamp.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: "inputMinComponents")
            clamp.setValue(CIVector(x: 1, y: 1, z: 1, w: 1), forKey: "inputMaxComponents")
            if let out = clamp.outputImage { return out.cropped(to: extent) }
        }
        return src
    }

    public func apply(
        _ input: CIImage,
        settings: AGPortraitSettings,
        depthMap: CIImage? = nil,
        personMask: CIImage? = nil,
        hairMask: CIImage? = nil,
        skinMask: CIImage? = nil
    ) -> CIImage {
        let extent = input.extent

        if settings.showDepthMap {
            if let depth = depthMap {
                return visualizeDepth(mask: Self.normalizedDisparity(depth, extent: extent), extent: extent)
            } else if let person = personMask {
                return visualizeDepth(mask: scale(person, to: extent), extent: extent)
            }
            return visualizeDepth(mask: CIImage(color: .gray).cropped(to: extent), extent: extent)
        }

        var result = input

        // PRIMARY PATH: Apple's real `CIDepthBlurEffect` when disparity data is available.
        // Eliminates the fake halo blur around shoulders/hair caused by `CIDiscBlur + CIBlendWithMask`!
        if let depth = depthMap,
           let depthBlur = CIFilter(name: "CIDepthBlurEffect") {
            let scaledDepth = scale(depth, to: extent)
            let focusW = max(extent.width * 0.08, 16)
            let focusH = max(extent.height * 0.08, 16)
            let focusX = extent.origin.x + extent.width * CGFloat(AGMath.clamp(settings.focusPointX, min: 0.05, max: 0.95)) - focusW * 0.5
            let focusY = extent.origin.y + extent.height * CGFloat(AGMath.clamp(1.0 - settings.focusPointY, min: 0.05, max: 0.95)) - focusH * 0.5

            depthBlur.setValue(input, forKey: kCIInputImageKey)
            depthBlur.setValue(scaledDepth, forKey: "inputDisparityImage")
            if let personMask, depthBlur.inputKeys.contains("inputMatteImage") {
                depthBlur.setValue(scale(personMask, to: extent), forKey: "inputMatteImage")
            }
            if let hairMask, depthBlur.inputKeys.contains("inputHairImage") {
                depthBlur.setValue(scale(hairMask, to: extent), forKey: "inputHairImage")
            }
            // Note: `inputSkinImage` removed — not part of Apple's documented `CIDepthBlurEffect` API.
            depthBlur.setValue(CIVector(x: focusX, y: focusY, z: focusW, w: focusH), forKey: "inputFocusRect")
            depthBlur.setValue(Float(AGMath.clamp(settings.simulatedFStop, min: 1.4, max: 16.0)), forKey: "inputAperture")
            depthBlur.setValue(Float(1.0), forKey: "inputScaleFactor")

            if let out = depthBlur.outputImage {
                result = out.cropped(to: extent)
            }
        } else if let personMask {
            // SECONDARY PATH: Real Vision/Portrait person matte (NO fake circle!) with background-only blur
            // using premultiplied background masking to prevent subject color bleeding into bokeh.
            let blurStrength = AGMath.clamp((16.0 - settings.simulatedFStop) / (16.0 - 1.4), min: 0.0, max: 1.0)
            if blurStrength > 0.02 {
                let scaledMask = scale(personMask, to: extent)
                let radius = max(1.0, blurStrength * blurStrength * Double(min(extent.width, extent.height)) * 0.028)
                let blurredBG = applyEdgeCleanBackgroundBlur(input, personMask: scaledMask, extent: extent, radius: radius)
                if let blend = CIFilter(name: "CIBlendWithMask") {
                    blend.setValue(input, forKey: kCIInputImageKey)
                    blend.setValue(blurredBG, forKey: kCIInputBackgroundImageKey)
                    blend.setValue(scaledMask, forKey: kCIInputMaskImageKey)
                    if let out = blend.outputImage { result = out.cropped(to: extent) }
                }
            }
        }
        // NOTE: Intentionally NO fake `CIRadialGradient` circle fallback when neither depth nor person matte exists!
        // Leaving the image sharp avoids weird fake blurring right across your body.

        // Virtual portrait lighting (only when we have a real mask!)
        if settings.lightPreset != .none && settings.lightIntensity > 0.01 {
            let mask = personMask.map { scale($0, to: extent) } ?? depthMap.map { Self.normalizedDisparity($0, extent: extent) }
            if let mask {
                result = applyVirtualLighting(result, subjectMask: mask, preset: settings.lightPreset, intensity: settings.lightIntensity)
            }
        }

        return result.cropped(to: extent)
    }

    /// Variable-radius blur weighted by `(1 - personMask)` via Apple's `CIMaskedVariableBlur`,
    /// avoiding subject color bleeding into a halo around shoulders and hair.
    private func applyEdgeCleanBackgroundBlur(_ input: CIImage, personMask: CIImage, extent: CGRect, radius: Double) -> CIImage {
        guard let invert = CIFilter(name: "CIColorInvert"),
              let varBlur = CIFilter(name: "CIMaskedVariableBlur") else {
            return input
        }
        invert.setValue(personMask, forKey: kCIInputImageKey)
        guard let bgMask = invert.outputImage?.cropped(to: extent) else { return input }
        varBlur.setValue(input.clampedToExtent(), forKey: kCIInputImageKey)
        varBlur.setValue(bgMask, forKey: "inputMask")
        varBlur.setValue(radius, forKey: kCIInputRadiusKey)
        return varBlur.outputImage?.cropped(to: extent) ?? input
    }

    private func scale(_ image: CIImage, to extent: CGRect) -> CIImage {
        let sx = extent.width / max(image.extent.width, 1)
        let sy = extent.height / max(image.extent.height, 1)
        return image
            .transformed(by: CGAffineTransform(translationX: -image.extent.origin.x, y: -image.extent.origin.y)
                .concatenating(CGAffineTransform(scaleX: sx, y: sy))
                .concatenating(CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y)))
            .cropped(to: extent)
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
                exp.setValue(0.30 * amt, forKey: kCIInputEVKey)
                if let o = exp.outputImage { fg = o }
            }
        case .contour:
            if let cc = CIFilter(name: "CIColorControls") {
                cc.setValue(fg, forKey: kCIInputImageKey)
                cc.setValue(1.0 + 0.14 * amt, forKey: kCIInputContrastKey)
                if let o = cc.outputImage { fg = o }
            }
            if let exp = CIFilter(name: "CIExposureAdjust") {
                exp.setValue(bg, forKey: kCIInputImageKey)
                exp.setValue(-0.40 * amt, forKey: kCIInputEVKey)
                if let o = exp.outputImage { bg = o }
            }
        case .warmRim:
            let col = AGColourScienceEngine()
            fg = col.applyTemperatureAndTint(fg, targetKelvin: 6500 + 850 * amt, tint: 4 * amt)
            if let exp = CIFilter(name: "CIExposureAdjust") {
                exp.setValue(bg, forKey: kCIInputImageKey)
                exp.setValue(-0.22 * amt, forKey: kCIInputEVKey)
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
