import Foundation
import CoreImage

/// Unified image-processing orchestrator guaranteeing parity between the live MTKView viewfinder
/// and full-resolution saved photographs / non-destructive editor exports.
public final class AGImagePipeline: @unchecked Sendable {
    public let naturalEngine = AGNaturalProcessingEngine()
    public let stylesEngine = AGPhotographicStylesEngine()
    public let beautyEngine = AGBeautyEngine()
    public let lutEngine: AGLUTEngine
    public let portraitEngine = AGPortraitEngine()
    public let skinEngine = AGSkinSegmentationEngine()

    public init(lutEngine: AGLUTEngine = AGLUTEngine()) {
        self.lutEngine = lutEngine
    }

    public func process(
        _ input: CIImage,
        configuration: AGRenderConfiguration,
        skinMask: CIImage? = nil,
        depthMap: CIImage? = nil,
        personMask: CIImage? = nil,
        isFinalCapture: Bool = false
    ) -> CIImage {
        let originalExtent = input.extent
        var image = input

        // 1. Core Natural / Pure / Smart HDR baseline + DRE + Tone Fusion + GCam Dual Exposure
        //    GCam Dual Exposure allows direct independent Highlights (-1...1) & Shadows (-1...1)
        let dualRecoverHL = max(0.0, -configuration.dualExposureHighlights)
        let dualLiftSH = max(0.0, configuration.dualExposureShadows)
        image = naturalEngine.process(
            image,
            mode: configuration.processingMode,
            processingIntensity: configuration.processingIntensity,
            dynamicRangeLevel: configuration.dynamicRangeLevel,
            toneFusionHighlights: AGMath.clamp(configuration.toneFusionRecoverHighlights + dualRecoverHL, min: 0, max: 1),
            toneFusionShadows: AGMath.clamp(configuration.toneFusionLiftShadows + dualLiftSH, min: 0, max: 1)
        )
        // Negative shadows (deepen) or positive highlights (brighten)
        if configuration.dualExposureHighlights > 0.01 || configuration.dualExposureShadows < -0.01 {
            var dualStyle = configuration.style
            dualStyle.highlights = AGMath.clamp(dualStyle.highlights + max(0.0, configuration.dualExposureHighlights), min: -1, max: 1)
            dualStyle.shadows = AGMath.clamp(dualStyle.shadows + min(0.0, configuration.dualExposureShadows), min: -1, max: 1)
            if let hs = CIFilter(name: "CIToneCurve") {
                let shDrop = max(0.0, -configuration.dualExposureShadows) * 0.16
                let hiBoost = max(0.0, configuration.dualExposureHighlights) * 0.14
                hs.setValue(image, forKey: kCIInputImageKey)
                hs.setValue(CIVector(x: 0.0, y: 0.0), forKey: "inputPoint0")
                hs.setValue(CIVector(x: 0.25, y: max(0.04, 0.25 - shDrop)), forKey: "inputPoint1")
                hs.setValue(CIVector(x: 0.50, y: 0.50), forKey: "inputPoint2")
                hs.setValue(CIVector(x: 0.75, y: min(0.96, 0.75 + hiBoost)), forKey: "inputPoint3")
                hs.setValue(CIVector(x: 1.0, y: 1.0), forKey: "inputPoint4")
                if let out = hs.outputImage { image = out }
            }
        }

        // 2. Live/Still Beauty & Soft Skin (only when active — zero penalty when off!)
        var effectiveBeauty = configuration.beauty
        if configuration.style.texturePreset == .softSkin && configuration.style.textureIntensity > 0.01 && !effectiveBeauty.isEnabled {
            effectiveBeauty.isEnabled = true
            effectiveBeauty.skinSmoothing = max(effectiveBeauty.skinSmoothing, configuration.style.textureIntensity * 0.55)
            effectiveBeauty.skinTexture = max(effectiveBeauty.skinTexture, 0.65)
            effectiveBeauty.detailRestoration = max(effectiveBeauty.detailRestoration, 0.55)
        }
        if effectiveBeauty.hasActiveEffect {
            image = beautyEngine.apply(image, settings: effectiveBeauty, skinMask: skinMask)
        }

        // 3. Portrait computational bokeh & virtual lighting (when enabled)
        if configuration.portrait.isEnabled {
            image = portraitEngine.apply(
                image,
                settings: configuration.portrait,
                depthMap: depthMap,
                personMask: personMask
            )
        }

        // 4. Photographic Styles 3 equivalent (20 AG Looks, Colour/Tone, Curves, HSL, Wheels, Glow, Film Grain/Fade/Halation)
        image = stylesEngine.apply(image, style: configuration.style, grading: configuration.grading)

        // 5. Custom 3D .cube LUT stack (preview-only LUTs excluded on final baked capture)
        if !configuration.activeLUTs.isEmpty {
            image = lutEngine.applyLUTStack(image, applications: configuration.activeLUTs, isFinalCapture: isFinalCapture)
        }

        // 6. Optional aspect-ratio crop on final capture
        if isFinalCapture, let aspect = configuration.cropAspectRatio {
            let cropRect = AGMath.aspectCropRect(for: originalExtent.size, aspectRatio: aspect.ratio)
                .offsetBy(dx: originalExtent.origin.x, dy: originalExtent.origin.y)
            image = image.cropped(to: cropRect)
        } else {
            image = image.cropped(to: originalExtent)
        }

        return image
    }
}
