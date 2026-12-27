import XCTest
import CoreImage
import CoreMedia
@testable import igcam

final class IGCamTests: XCTestCase {
    func testDevicePointMappingForSquareFrontSensorAndRearSensor() {
        // iPhone 17 Pro Max square Center Stage front sensor in portrait has rotationAngle = 0°
        let p = CGPoint(x: 0.25, y: 0.40)

        let front0Mirrored = AGMath.devicePointForViewPoint(p, rotationAngle: 0, isMirrored: true)
        XCTAssertEqual(front0Mirrored.x, 0.75, accuracy: 0.001)
        XCTAssertEqual(front0Mirrored.y, 0.40, accuracy: 0.001)

        let front0Unmirrored = AGMath.devicePointForViewPoint(p, rotationAngle: 0, isMirrored: false)
        XCTAssertEqual(front0Unmirrored.x, 0.25, accuracy: 0.001)
        XCTAssertEqual(front0Unmirrored.y, 0.40, accuracy: 0.001)

        // Rear camera in portrait typically uses rotationAngle = 90°
        let rear90 = AGMath.devicePointForViewPoint(p, rotationAngle: 90, isMirrored: false)
        XCTAssertEqual(rear90.x, 0.40, accuracy: 0.001)
        XCTAssertEqual(rear90.y, 0.75, accuracy: 0.001)

        // Landscape angles
        let rot180 = AGMath.devicePointForViewPoint(p, rotationAngle: 180, isMirrored: false)
        XCTAssertEqual(rot180.x, 0.75, accuracy: 0.001)
        XCTAssertEqual(rot180.y, 0.60, accuracy: 0.001)

        let rot270 = AGMath.devicePointForViewPoint(p, rotationAngle: 270, isMirrored: false)
        XCTAssertEqual(rot270.x, 0.60, accuracy: 0.001)
        XCTAssertEqual(rot270.y, 0.25, accuracy: 0.001)
    }

    func testGCamFaceRetouchPresets() {
        var beauty = AGBeautySettings()
        beauty.apply(preset: .natural)
        XCTAssertTrue(beauty.isEnabled)
        XCTAssertGreaterThan(beauty.skinTexture, beauty.skinSmoothing, "Natural preset should prioritize pore retention over smoothing")

        beauty.apply(preset: .smooth)
        XCTAssertTrue(beauty.isEnabled)
        XCTAssertGreaterThan(beauty.skinSmoothing, 0.6)

        beauty.apply(preset: .off)
        XCTAssertFalse(beauty.isEnabled)
        XCTAssertFalse(beauty.hasActiveEffect)
    }

    func testConfigPresetJSONRoundTrip() throws {
        var cfg = AGRenderConfiguration.naturalDefault
        cfg.dualExposureHighlights = -0.35
        cfg.dualExposureShadows = 0.45
        cfg.beauty.apply(preset: .natural)
        cfg.style.look = .igTrueSkin

        let preset = IGConfigPreset(
            name: "Daylight Portrait",
            renderConfig: cfg,
            preferredCaptureFormat: .heif,
            preferredAspectRatio: .threeFour
        )
        let data = try JSONEncoder().encode(preset)
        let decoded = try JSONDecoder().decode(IGConfigPreset.self, from: data)
        XCTAssertEqual(decoded.name, "Daylight Portrait")
        XCTAssertEqual(decoded.renderConfig.dualExposureHighlights, -0.35, accuracy: 0.001)
        XCTAssertEqual(decoded.renderConfig.dualExposureShadows, 0.45, accuracy: 0.001)
        XCTAssertEqual(decoded.renderConfig.style.look, .igTrueSkin)
        XCTAssertEqual(decoded.preferredAspectRatio, .threeFour)
    }

    func testTopShotSharpnessRanksSharpFrameHigher() {
        let w = 16, h = 16
        let flat = [UInt8](repeating: 120, count: w * h * 4)
        var sharp = flat
        for y in 4..<12 {
            for x in 4..<12 {
                let v: UInt8 = ((x + y) % 2 == 0) ? 245 : 15
                let off = (y * w + x) * 4
                sharp[off] = v; sharp[off + 1] = v; sharp[off + 2] = v; sharp[off + 3] = 255
            }
        }
        let sFlat = IGTopShotAnalyzer.computeSharpness(bytes: flat, width: w, height: h)
        let sSharp = IGTopShotAnalyzer.computeSharpness(bytes: sharp, width: w, height: h)
        XCTAssertGreaterThan(sSharp, sFlat + 50.0)
    }

    func testSuperRes24MPHonestLabeling() {
        // Simulated 18MP front photo (4242x4242 ≈ 17.99MP)
        let img18 = CIImage(color: .gray).cropped(to: CGRect(x: 0, y: 0, width: 4242, height: 4242))
        let res18 = IGSuperResEngine.upscaleTo24MPIfNeeded(img18)
        XCTAssertTrue(res18.wasUpscaled)
        XCTAssertTrue(res18.label.contains("Upscaled"))

        // Simulated native 24MP photo (5712x4284 ≈ 24.47MP)
        let img24 = CIImage(color: .gray).cropped(to: CGRect(x: 0, y: 0, width: 5712, height: 4284))
        let res24 = IGSuperResEngine.upscaleTo24MPIfNeeded(img24)
        XCTAssertFalse(res24.wasUpscaled)
        XCTAssertTrue(res24.label.contains("Native"))
    }

    func testAstroTripodDetection() {
        XCTAssertTrue(IGAstrophotographyEngine.isTripodSteady(stabilityScore: 0.98))
        XCTAssertFalse(IGAstrophotographyEngine.isTripodSteady(stabilityScore: 0.72))
    }

    func testStyles3BridgeHandlesInvalidDataGracefully() {
        let bridge = IGStyles3Bridge()
        XCTAssertEqual(bridge.eligibility(of: Data("not-a-heic".utf8)), .unsupported)
    }

    func testBundledStylePortDonorProfilesExist() {
        XCTAssertNotNil(Bundle.main.url(forResource: "manifest", withExtension: "json", subdirectory: "Profiles/48-12"))
        XCTAssertNotNil(Bundle.main.url(forResource: "manifest", withExtension: "json", subdirectory: "Profiles/45-15"))
    }

    func testStockDefaultIsZeroOverheadPassthrough() {
        let cfg = AGRenderConfiguration.stockDefault
        XCTAssertEqual(cfg.processingMode, .stockOff)
        XCTAssertFalse(cfg.hasAnyActiveProcessing)
        XCTAssertFalse(cfg.beauty.hasActiveEffect)
        XCTAssertFalse(cfg.style.hasActiveEffect)
        XCTAssertFalse(cfg.grading.hasActiveEffect)

        let pipeline = AGImagePipeline()
        let src = CIImage(color: CIColor(red: 0.5, green: 0.4, blue: 0.3)).cropped(to: CGRect(x: 0, y: 0, width: 32, height: 32))
        let out = pipeline.process(src, configuration: cfg, isFinalCapture: false)
        XCTAssertTrue(out === src, "Stock default live preview must bypass every Core Image filter!")
    }

    func testLiveBeautyWithoutMaskDoesNotAllocateOrCrash() {
        let beauty = AGBeautyEngine()
        var settings = AGBeautySettings()
        settings.apply(preset: .smooth)
        let src = CIImage(color: CIColor(red: 0.8, green: 0.65, blue: 0.55)).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64))
        let out = beauty.apply(src, settings: settings, skinMask: nil, isLivePreview: true)
        XCTAssertTrue(out === src, "Live beauty must safely return input while async Vision mask computes")
    }

    @MainActor
    func testSettingsRememberToggleAndResetAll() {
        let suite = "igcam.test.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suite)!
        defer { ud.removePersistentDomain(forName: suite) }

        let s1 = AGSettingsStore(defaults: ud)
        XCTAssertFalse(s1.persistSettingsAcrossLaunches)
        XCTAssertEqual(s1.renderConfig.processingMode, .stockOff)
        XCTAssertFalse(s1.needsGPUViewfinder)

        // With Remember OFF, fresh launch reverts to pure stock camera
        s1.renderConfig.style.look = .igMoodyCinema
        s1.renderConfig.style.lookIntensity = 0.8
        s1.save()
        let s2 = AGSettingsStore(defaults: ud)
        XCTAssertEqual(s2.renderConfig.processingMode, .stockOff)
        XCTAssertFalse(s2.needsGPUViewfinder)

        // With Remember ON, settings persist across launches
        s2.persistSettingsAcrossLaunches = true
        s2.applyFaceRetouchPreset(.smooth)
        s2.autoUnlockStyles3OnSave = true
        s2.save()
        let s3 = AGSettingsStore(defaults: ud)
        XCTAssertTrue(s3.persistSettingsAcrossLaunches)
        XCTAssertTrue(s3.renderConfig.beauty.isEnabled)
        XCTAssertTrue(s3.autoUnlockStyles3OnSave)

        // Reset whole camera clears everything cleanly
        s3.resetAllToStockDefaults()
        XCTAssertFalse(s3.persistSettingsAcrossLaunches)
        XCTAssertFalse(s3.renderConfig.hasAnyActiveProcessing)
        XCTAssertFalse(s3.autoUnlockStyles3OnSave)
        XCTAssertFalse(s3.needsGPUViewfinder)
    }

    func testBestPhotoDimensionsSelectionMatches12_24_48MP() {
        let supported = [
            CMVideoDimensions(width: 4032, height: 3024), // ~12.2MP
            CMVideoDimensions(width: 5712, height: 4284), // ~24.5MP
            CMVideoDimensions(width: 8064, height: 6048)  // ~48.8MP
        ]
        XCTAssertEqual(AGCapabilityManager.bestPhotoDimensions(from: supported, preference: .standard12MP)?.width, 4032)
        XCTAssertEqual(AGCapabilityManager.bestPhotoDimensions(from: supported, preference: .balanced24MP)?.width, 5712)
        XCTAssertEqual(AGCapabilityManager.bestPhotoDimensions(from: supported, preference: .max48MP)?.width, 8064)
        // Output ceiling clamp must never pick a dimension larger than output ceiling
        let ceiling = CMVideoDimensions(width: 5712, height: 4284)
        XCTAssertEqual(AGCapabilityManager.bestPhotoDimensions(from: supported, preference: .max48MP, outputCeiling: ceiling)?.width, 5712)
    }

    func testFitAndFillFocusCoordinateRoundTrip() {
        // Square front sensor (1000x1000) fitted inside tall portrait screen (400x800)
        let sqImg = CGSize(width: 1000, height: 1000)
        let screen = CGSize(width: 400, height: 800)

        let fitRect = AGMath.imageDisplayRect(imageSize: sqImg, containerSize: screen, fitMode: .fit)
        XCTAssertEqual(fitRect.minY, 200, accuracy: 0.5)
        XCTAssertEqual(fitRect.height, 400, accuracy: 0.5)

        // Tap inside top letterbox bar in Fit mode must return nil
        XCTAssertNil(AGMath.normalizedImagePoint(fromViewTap: CGPoint(x: 200, y: 50), imageSize: sqImg, containerSize: screen, fitMode: .fit))

        // Tap inside displayed square image maps accurately and round-trips to same screen pixel
        let tap = CGPoint(x: 100, y: 300) // 25% across, 25% down inside the fitted square
        let norm = AGMath.normalizedImagePoint(fromViewTap: tap, imageSize: sqImg, containerSize: screen, fitMode: .fit)!
        XCTAssertEqual(norm.x, 0.25, accuracy: 0.001)
        XCTAssertEqual(norm.y, 0.25, accuracy: 0.001)
        let back = AGMath.viewPoint(fromNormalizedImagePoint: norm, imageSize: sqImg, containerSize: screen, fitMode: .fit)
        XCTAssertEqual(back.x, tap.x, accuracy: 0.5)
        XCTAssertEqual(back.y, tap.y, accuracy: 0.5)
    }

    func testPortraitWithoutDepthOrPersonMaskDoesNotInventFakeCircleBlur() {
        let engine = AGPortraitEngine()
        let src = CIImage(color: CIColor(red: 0.3, green: 0.6, blue: 0.9)).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64))
        var settings = AGPortraitSettings()
        settings.isEnabled = true
        settings.simulatedFStop = 1.4
        let out = engine.apply(src, settings: settings, depthMap: nil, personMask: nil)
        XCTAssertEqual(out.extent, src.extent)
    }

    @MainActor
    func testAllPreferencesPersistWhenRememberIsEnabled() {
        let suite = "igcam.prefs.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suite)!
        defer { ud.removePersistentDomain(forName: suite) }

        let s1 = AGSettingsStore(defaults: ud)
        s1.persistSettingsAcrossLaunches = true
        s1.captureFormat = .proRAW
        s1.resolution = .max48MP
        s1.aspectRatio = .oneOne
        s1.previewFitMode = .fill
        s1.videoResolution = .k4
        s1.videoFPS = 60
        s1.mirrorFrontCamera = false
        s1.livePhotoEnabled = true
        s1.save()

        let s2 = AGSettingsStore(defaults: ud)
        XCTAssertEqual(s2.captureFormat, .proRAW)
        XCTAssertEqual(s2.resolution, .max48MP)
        XCTAssertEqual(s2.aspectRatio, .oneOne)
        XCTAssertEqual(s2.previewFitMode, .fill)
        XCTAssertEqual(s2.videoResolution, .k4)
        XCTAssertEqual(s2.videoFPS, 60)
        XCTAssertFalse(s2.mirrorFrontCamera)
        XCTAssertTrue(s2.livePhotoEnabled)
    }

    func testConsolidatedModesRemoveDuplicateNightAndPro() {
        let names = AGCameraMode.allCases.map { $0.rawValue }
        XCTAssertTrue(names.contains("Night Sight"))
        XCTAssertFalse(names.contains("Night"))
        XCTAssertFalse(names.contains("Pro"))
    }

    func testVideoWriterPreserves10BitForHDRAndLog() {
        XCTAssertEqual(AGVideoEngine.preferredWriterPixelFormat(for: .sdr), kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        XCTAssertEqual(AGVideoEngine.preferredWriterPixelFormat(for: .hdrHLG), kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        XCTAssertEqual(AGVideoEngine.preferredWriterPixelFormat(for: .appleLog), kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        XCTAssertEqual(AGVideoEngine.preferredWriterPixelFormat(for: .appleLog2), kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
    }

    func testVideoWriterRespectsPortraitAndLandscapeDimensions() {
        let land = AGVideoEngine.resolvedDimensions(for: .k4, portrait: false)
        XCTAssertEqual(land.width, 3840)
        XCTAssertEqual(land.height, 2160)

        let port = AGVideoEngine.resolvedDimensions(for: .k4, portrait: true)
        XCTAssertEqual(port.width, 2160)
        XCTAssertEqual(port.height, 3840)
    }

    func testSquareSensorVideoOrientationUsesDeviceOrientation() {
        let square = CGSize(width: 1920, height: 1920)
        XCTAssertTrue(AGVideoEngine.isPortraitOrientation(imageSize: square, deviceOrientation: .portrait))
        XCTAssertTrue(AGVideoEngine.isPortraitOrientation(imageSize: square, deviceOrientation: .faceUp))
        XCTAssertFalse(AGVideoEngine.isPortraitOrientation(imageSize: square, deviceOrientation: .landscapeLeft))
        XCTAssertFalse(AGVideoEngine.isPortraitOrientation(imageSize: square, deviceOrientation: .landscapeRight))

        // Non-square rear sensor still trusts actual rotated frame aspect
        XCTAssertTrue(AGVideoEngine.isPortraitOrientation(imageSize: CGSize(width: 1080, height: 1920), deviceOrientation: .landscapeLeft))
        XCTAssertFalse(AGVideoEngine.isPortraitOrientation(imageSize: CGSize(width: 1920, height: 1080), deviceOrientation: .portrait))
    }

    func testAppleLogColorHandlingBypassesRec709Conversion() {
        XCTAssertFalse(AGVideoEngine.shouldBypassColorConversion(for: .sdr))
        XCTAssertFalse(AGVideoEngine.shouldBypassColorConversion(for: .hdrHLG))
        XCTAssertTrue(AGVideoEngine.shouldBypassColorConversion(for: .appleLog))
        XCTAssertTrue(AGVideoEngine.shouldBypassColorConversion(for: .appleLog2))
        XCTAssertNotNil(AGVideoEngine.preferredColorProperties(for: .hdrHLG))
        XCTAssertNil(AGVideoEngine.preferredColorProperties(for: .appleLog), "Apple Log leaves nclc unset so hardware LogTransferFunction stays authoritative")
        XCTAssertNil(AGVideoEngine.preferredColorProperties(for: .appleLog2), "Apple Log 2 uses Apple Gamut from hardware attachments, not hardcoded BT.2020")
    }

    func testVideoCodecPromotionFor10BitProfiles() {
        let promoted = AGVideoEngine.resolvedCodec(requested: .h264, colorProfile: .appleLog)
        XCTAssertEqual(promoted.codec, .hevc)
        XCTAssertTrue(promoted.didPromote)

        let hlgHEVC = AGVideoEngine.resolvedCodec(requested: .hevc, colorProfile: .hdrHLG)
        XCTAssertEqual(hlgHEVC.codec, .hevc)
        XCTAssertFalse(hlgHEVC.didPromote)

        let sdrH264 = AGVideoEngine.resolvedCodec(requested: .h264, colorProfile: .sdr)
        XCTAssertEqual(sdrH264.codec, .h264)
        XCTAssertFalse(sdrH264.didPromote)
    }

    func testBalancedBracketTrimKeepsZeroEVCentered() {
        let offsets: [Float] = [-2.0, -1.0, 0.0, 1.0, 2.0]
        let trimmed = AGMath.trimBracketOffsetsBalanced(offsets, maxCount: 3)
        XCTAssertEqual(trimmed, [-1.0, 0.0, 1.0])
        XCTAssertEqual(AGMath.trimBracketOffsetsBalanced(offsets, maxCount: 1), [0.0])
        XCTAssertEqual(AGMath.trimBracketOffsetsBalanced(offsets, maxCount: 5), offsets)
    }

    func testCropAwareFocusPointMapsInsideSensorBounds() {
        // 4:3 portrait sensor cropped to 1:1 square inside 400x800 screen
        let sensor = CGSize(width: 3000, height: 4000)
        let screen = CGSize(width: 400, height: 800)
        let centerTap = CGPoint(x: 200, y: 400)
        let norm = AGMath.cropAwareNormalizedImagePoint(fromViewTap: centerTap, imageSize: sensor, aspectRatio: 1.0, containerSize: screen, fitMode: .fit)!
        XCTAssertEqual(norm.x, 0.5, accuracy: 0.001)
        XCTAssertEqual(norm.y, 0.5, accuracy: 0.001)

        // Top edge of 1:1 crop corresponds to y = 500/4000 = 0.125 in full 3000x4000 sensor
        let topEdge = AGMath.cropAwareNormalizedImagePoint(fromViewTap: CGPoint(x: 200, y: 200), imageSize: sensor, aspectRatio: 1.0, containerSize: screen, fitMode: .fit)!
        XCTAssertEqual(topEdge.y, 0.125, accuracy: 0.005)
        let roundTrip = AGMath.cropAwareViewPoint(fromNormalizedImagePoint: topEdge, imageSize: sensor, aspectRatio: 1.0, containerSize: screen, fitMode: .fit)
        XCTAssertEqual(roundTrip.y, 200, accuracy: 1.0)
    }

    @MainActor
    func testResetAllAlsoResetsVideoAndStoragePreferences() {
        let suite = "igcam.resetvideo.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suite)!
        defer { ud.removePersistentDomain(forName: suite) }

        let s = AGSettingsStore(defaults: ud)
        s.videoResolution = .p1080
        s.videoFPS = 60
        s.videoCodec = .proRes422
        s.videoColorProfile = .appleLog
        s.videoStabilizationEnabled = false
        s.applyEffectsToVideo = true
        s.controlPanelPlacement = .top
        s.recordToExternalStorage = true
        s.externalStoragePath = "/tmp/fake"
        s.resetAllToStockDefaults()

        XCTAssertEqual(s.videoResolution, .k4)
        XCTAssertEqual(s.videoFPS, 30)
        XCTAssertEqual(s.videoCodec, .hevc)
        XCTAssertEqual(s.videoColorProfile, .sdr)
        XCTAssertTrue(s.videoStabilizationEnabled)
        XCTAssertFalse(s.applyEffectsToVideo)
        XCTAssertEqual(s.controlPanelPlacement, .bottom)
        XCTAssertFalse(s.recordToExternalStorage)
        XCTAssertNil(s.externalStoragePath)
        XCTAssertNil(s.externalStorageBookmark)
        XCTAssertEqual(s.astroMaxSeconds, 24.0)
        XCTAssertEqual(s.longExposureDurationSeconds, 4.0)
        XCTAssertEqual(s.longExposureMode, .waterSmoothing)
        XCTAssertEqual(s.exposureBracketCount, 3)
        XCTAssertEqual(s.focusBracketCount, 5)
        XCTAssertEqual(s.intervalometerSeconds, 3.0)
        XCTAssertEqual(s.intervalometerCount, 5)
        XCTAssertTrue(s.preserveOriginals)
        XCTAssertTrue(s.hapticsEnabled)
    }

    func testLegacyCameraModeNamesDecodeCleanly() throws {
        let night = try JSONDecoder().decode(AGCameraMode.self, from: Data("\"Night\"".utf8))
        XCTAssertEqual(night, .nightSight)
        let pro = try JSONDecoder().decode(AGCameraMode.self, from: Data("\"Pro\"".utf8))
        XCTAssertEqual(pro, .photo)
    }

    func testImageDimensionsRespectsEXIFRotation() {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8, bytesPerRow: 160, space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let cg = ctx.makeImage() else {
            return XCTFail("Failed creating synthetic CGImage")
        }
        // Orientation 6 rotates 40x20 landscape pixels into 20x40 portrait
        let rotatedData = AGCaptureEngine.encodeImage(cg, as: .jpeg, metadata: [kCGImagePropertyOrientation as String: 6])!
        let dims = AGCaptureEngine.imageDimensions(from: rotatedData)
        XCTAssertEqual(dims?.width, 20)
        XCTAssertEqual(dims?.height, 40)

        // Orientation 1 preserves 40x20
        let normalData = AGCaptureEngine.encodeImage(cg, as: .jpeg, metadata: [kCGImagePropertyOrientation as String: 1])!
        let normalDims = AGCaptureEngine.imageDimensions(from: normalData)
        XCTAssertEqual(normalDims?.width, 40)
        XCTAssertEqual(normalDims?.height, 20)
    }

    func testPortraitRequiresSoftwareRenderWhenCustomizingApertureOrLighting() {
        var p = AGPortraitSettings()
        p.isEnabled = true
        XCTAssertFalse(AGPortraitEngine.requiresSoftwareRender(for: p), "Default portrait keeps native unbaked HEIC for Apple Photos depth slider")

        p.simulatedFStop = 1.4
        XCTAssertTrue(AGPortraitEngine.requiresSoftwareRender(for: p))

        p.simulatedFStop = 2.8
        p.lightPreset = .contour
        XCTAssertTrue(AGPortraitEngine.requiresSoftwareRender(for: p))

        p.lightPreset = .none
        p.showDepthMap = true
        XCTAssertTrue(AGPortraitEngine.requiresSoftwareRender(for: p))
    }
}
