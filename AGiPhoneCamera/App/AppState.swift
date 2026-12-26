import Foundation
import SwiftUI
import CoreImage
import Combine
import UIKit

@MainActor
public final class AppState: ObservableObject {
    public let settings = AGSettingsStore()
    public let camera = AGCameraEngine()
    public let motion = AGMotionManager()
    public let renderer = AGMetalRenderer()
    public let lutEngine = AGLUTEngine()
    public let rawEngine = AGRAWEngine()
    public let hdrEngine: AGHDRFusionEngine
    public let longExposureEngine: AGLongExposureEngine
    public let panoramaEngine: AGPanoramaEngine
    public let videoEngine = AGVideoEngine()
    public let library = AGPhotoLibraryEngine()
    public let pipeline: AGImagePipeline
    public let editor: AGPhotoEditorEngine
    public let skinEngine = AGSkinSegmentationEngine()
    public let styles3Bridge = IGStyles3Bridge()
    public let topShotAnalyzer = IGTopShotAnalyzer()
    public let actionPanEngine: IGActionPanEngine
    public let astroEngine: IGAstrophotographyEngine

    public private(set) var captureEngine: AGCaptureEngine

    // UI Navigation & Live State
    @Published public var selectedMode: AGCameraMode = .photo
    @Published public var activeDrawer: AGDrawerType? = nil
    @Published public var showingLibrary = false
    @Published public var showingSettings = false
    @Published public var showingLUTStudio = false
    @Published public var isBeforeAfterComparing = false
    @Published public var isCapturing = false
    @Published public var isLongExposureActive = false
    @Published public var longExposureProgress: Double = 0.0
    @Published public var countdownRemaining: Int = 0
    @Published public var statusToast: String? = nil
    @Published public var lastCaptureNotice: String? = nil
    @Published public var previewCIImage: CIImage? = nil
    @Published public var currentLoupeCenter: CGPoint = CGPoint(x: 0.5, y: 0.5)
    @Published public var availableLUTs: [AGLUTMetadata] = []
    @Published public var panoramaFramesCount: Int = 0
    @Published public var isPanoramaCapturing = false
    @Published public var isAstroCapturing = false
    @Published public var astroProgress: Double = 0.0
    @Published public var astroFramesCount: Int = 0
    @Published public var lastTopShotNote: String? = nil
    @Published public var lastFrontResolutionNote: String? = nil
    @Published public var lastStyles3Status: String? = nil

    private let previewQueue = DispatchQueue(label: "com.mindgrind.igcam.preview", qos: .userInteractive)
    private let visionQueue = DispatchQueue(label: "com.mindgrind.igcam.vision", qos: .utility)
    nonisolated(unsafe) private var isPreviewBusy = false
    nonisolated(unsafe) private var isVisionBusy = false
    nonisolated(unsafe) private var lastVisionTimestamp: CFAbsoluteTime = 0
    nonisolated(unsafe) private var latestConfigSnapshot: AGRenderConfiguration = .stockDefault
    nonisolated(unsafe) private var latestThermalSnapshot: ProcessInfo.ThermalState = .nominal
    nonisolated(unsafe) private var isBeforeAfterSnapshot = false
    nonisolated(unsafe) private var cachedSkinMaskSafe: CIImage?
    nonisolated(unsafe) private var cachedDepthMapSafe: CIImage?
    nonisolated(unsafe) private var activeLiveCaptureStacking = false
    nonisolated(unsafe) private var activeVideoRecording = false
    nonisolated(unsafe) private var activeBakeVideoEffects = false
    nonisolated(unsafe) private var isLongExpSnapshot = false
    nonisolated(unsafe) private var isAstroSnapshot = false
    nonisolated(unsafe) private var longExpIntervalSnapshot: Double = 0.25
    nonisolated(unsafe) private var astroIntervalSnapshot: Double = 0.65
    nonisolated(unsafe) private var pendingPanoCapture = false
    nonisolated(unsafe) private var lastStackCaptureTime: CFAbsoluteTime = 0
    private var configCancellables: Set<AnyCancellable> = []

    private var longExposureFrames: [CIImage] = []
    private var longExposureStart: Date?
    private var astroFrames: [CIImage] = []
    private var astroStart: Date?
    private var panoramaFrames: [CIImage] = []
    private var toastTask: Task<Void, Never>?
    private var latestRawPixelBuffer: CVPixelBuffer?

    public init() {
        let lut = self.lutEngine
        let rend = self.renderer
        self.pipeline = AGImagePipeline(lutEngine: lut)
        self.hdrEngine = AGHDRFusionEngine(renderer: rend)
        self.longExposureEngine = AGLongExposureEngine(renderer: rend)
        self.panoramaEngine = AGPanoramaEngine(renderer: rend)
        self.actionPanEngine = IGActionPanEngine(renderer: rend)
        self.astroEngine = IGAstrophotographyEngine(renderer: rend)
        self.editor = AGPhotoEditorEngine(pipeline: self.pipeline, renderer: rend)
        self.captureEngine = AGCaptureEngine(photoOutput: self.camera.photoOutput)
        self.availableLUTs = lut.loadLibrary()
        wireCallbacks()
        syncSubsystemPowerStates()
    }

    public func onAppear() {
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        syncSubsystemPowerStates()
        Task {
            await camera.requestPermissionsAndStart()
        }
    }

    public func onDisappear() {
        motion.stop()
        camera.isLiveFrameProcessingEnabled = false
        camera.isHistogramEnabled = false
        camera.stopSession()
    }

    /// STRICT POWER & GPU GATE: Every module that is OFF consumes ZERO GPU/CPU/ISP/CoreMotion resources.
    public func syncSubsystemPowerStates() {
        let overlayOpen = showingLibrary || showingSettings || showingLUTStudio
        camera.setSuspendedForOverlay(overlayOpen)

        // CoreMotion only runs when Horizon Level is toggled ON or in Astro mode (never on stock idle!)
        if !overlayOpen && (settings.overlays.showLevel || selectedMode == .astro) {
            motion.start()
        } else {
            motion.stop()
        }

        // Depth stream only runs in Portrait mode or when computational Portrait blur is enabled
        let needsDepth = !overlayOpen && (selectedMode == .portrait || settings.renderConfig.portrait.isEnabled)
        camera.setDepthStreamEnabled(needsDepth)

        // CPU Histogram YUV scan only runs when Histogram toggle is ON
        camera.isHistogramEnabled = !overlayOpen && settings.overlays.showHistogram

        // Live GPU preview frame pipeline ONLY runs when preview effects, overlays, stacking, or baked video effects need pixels!
        // Pure Stock Off video recording delivers RAW buffers directly to AVAssetWriter with 0% Core Image / SwiftUI preview overhead!
        let needsStack = isLongExposureActive || isAstroCapturing || isPanoramaCapturing
        let bakeEffectsToVideo = videoEngine.isRecording && settings.applyEffectsToVideo && (settings.renderConfig.hasAnyActiveProcessing || settings.videoLiveBeautyEnabled)
        activeLiveCaptureStacking = isLongExposureActive || isAstroCapturing
        isLongExpSnapshot = isLongExposureActive
        isAstroSnapshot = isAstroCapturing
        longExpIntervalSnapshot = max(0.22, settings.longExposureDurationSeconds / 24.0)
        astroIntervalSnapshot = max(0.25, settings.astroMaxSeconds / 36.0)
        activeVideoRecording = videoEngine.isRecording
        activeBakeVideoEffects = bakeEffectsToVideo
        camera.isVideoFrameDeliveryEnabled = !overlayOpen && videoEngine.isRecording && !bakeEffectsToVideo

        let needsGPU = !overlayOpen && (settings.needsGPUViewfinder || needsStack || bakeEffectsToVideo)
        camera.isLiveFrameProcessingEnabled = needsGPU

        // Push lightweight immutable snapshots for the background preview queue
        latestConfigSnapshot = settings.renderConfig
        latestThermalSnapshot = camera.thermalState
        isBeforeAfterSnapshot = isBeforeAfterComparing

        if !needsGPU {
            cachedSkinMaskSafe = nil
            previewCIImage = nil
        }
    }

    private func wireCallbacks() {
        // Keep power states automatically in sync whenever settings change
        settings.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async { [weak self] in
                    self?.syncSubsystemPowerStates()
                }
            }
            .store(in: &configCancellables)

        camera.onDepthFrame = { [weak self] depthData, _ in
            guard let self else { return }
            let depthImg = AGPortraitEngine.depthImage(from: depthData, targetSize: CGSize(width: 480, height: 640))
            self.cachedDepthMapSafe = depthImg
        }

        camera.onAudioSample = { [weak self] sample in
            Task { @MainActor [weak self] in
                guard let self, self.videoEngine.isRecording else { return }
                self.videoEngine.appendAudioSample(sample)
            }
        }

        camera.onRawVideoSample = { [weak self] pixelBuffer, pts in
            guard let self, self.activeVideoRecording, !self.activeBakeVideoEffects else { return }
            self.videoEngine.appendVideoFrame(pixelBuffer, presentationTime: pts)
        }

        camera.onVideoFrame = { [weak self] pixelBuffer, pts in
            guard let self else { return }
            // Drop immediately if previous frame is still rendering (zero frame pileup / zero Jetsam spike!)
            guard !self.isPreviewBusy else { return }
            self.isPreviewBusy = true

            let config = self.latestConfigSnapshot
            let thermal = self.latestThermalSnapshot
            let comparing = self.isBeforeAfterSnapshot
            let shouldAccumulate = self.activeLiveCaptureStacking
            let shouldBakeVideo = self.activeVideoRecording && self.activeBakeVideoEffects

            self.previewQueue.async { [weak self] in
                guard let self else { return }
                defer { self.isPreviewBusy = false }

                autoreleasepool {
                    let fullCI = CIImage(cvPixelBuffer: pixelBuffer)
                    let fullMaxEdge = max(fullCI.extent.width, fullCI.extent.height)

                    // Round-4 fix: Panorama renders ONE high-res frame ONLY when user taps `+ FRAME`
                    // (zero continuous 3840px heat while panning!).
                    if self.pendingPanoCapture && fullMaxEdge > 0 {
                        self.pendingPanoCapture = false
                        let pScale = min(1.0, 3840.0 / fullMaxEdge)
                        let panoCI = pScale < 1.0 ? fullCI.transformed(by: CGAffineTransform(scaleX: pScale, y: pScale)) : fullCI
                        if let cg = self.renderer.renderToCGImage(panoCI) {
                            let ownedPano = CIImage(cgImage: cg)
                            Task { @MainActor [weak self] in
                                guard let self, self.isPanoramaCapturing else { return }
                                self.panoramaFrames.append(ownedPano)
                                self.panoramaFramesCount = self.panoramaFrames.count
                                AGHaptics.tick()
                            }
                        }
                    }

                    // Round-4 fix: Long Exposure & Astro dynamically space sampling across the ENTIRE selected duration
                    // (e.g., 30s Long Exp -> ~1.25s/frame, 45s Astro -> ~1.25s/frame)!
                    if shouldAccumulate && fullMaxEdge > 0 {
                        let now = CFAbsoluteTimeGetCurrent()
                        let minInterval = self.isAstroSnapshot ? self.astroIntervalSnapshot : self.longExpIntervalSnapshot
                        if (now - self.lastStackCaptureTime) >= minInterval {
                            self.lastStackCaptureTime = now
                            let sScale = min(1.0, 2560.0 / fullMaxEdge)
                            let stackCI = sScale < 1.0 ? fullCI.transformed(by: CGAffineTransform(scaleX: sScale, y: sScale)) : fullCI
                            if let cg = self.renderer.renderToCGImage(stackCI) {
                                let ownedCI = CIImage(cgImage: cg)
                                Task { @MainActor [weak self] in
                                    guard let self else { return }
                                    if self.isLongExposureActive { self.handleLongExposureFrame(ownedCI) }
                                    if self.isAstroCapturing { self.handleAstroFrame(ownedCI) }
                                }
                            }
                        }
                    }

                    // Optional user opt-in: bake live styles/LUTs/beauty directly into recorded video
                    if shouldBakeVideo {
                        let videoOut = (!comparing && config.hasAnyActiveProcessing)
                            ? self.pipeline.process(
                                fullCI,
                                configuration: config,
                                skinMask: self.cachedSkinMaskSafe,
                                depthMap: self.cachedDepthMapSafe,
                                isFinalCapture: false
                            )
                            : fullCI
                        self.videoEngine.appendVideoCIImage(videoOut, sourceBuffer: pixelBuffer, presentationTime: pts)
                    }

                    // Cap live GPU preview to max 960px (and downscale further under heat) so A19 Pro stays cool!
                    var ci = fullCI
                    let maxEdge = fullMaxEdge
                    let targetEdge = 960.0 * Double(AGMetalRenderer.thermalPreviewScale(for: thermal))
                    if maxEdge > targetEdge && maxEdge > 0 {
                        let s = CGFloat(targetEdge / maxEdge)
                        ci = ci.transformed(by: CGAffineTransform(scaleX: s, y: s))
                    }

                    // Throttled background Vision face/skin mask (max ~2.5 Hz at 384px — NEVER on MainActor!)
                    let beautyActive = config.beauty.hasActiveEffect ||
                        (config.style.texturePreset == .softSkin && config.style.textureIntensity > 0.05)
                    if beautyActive && thermal != .critical {
                        let now = CFAbsoluteTimeGetCurrent()
                        if !self.isVisionBusy && (now - self.lastVisionTimestamp) >= 0.40 {
                            self.isVisionBusy = true
                            self.lastVisionTimestamp = now
                            let vScale = min(1.0, 384.0 / max(ci.extent.width, ci.extent.height, 1.0))
                            let smallCI = ci.transformed(by: CGAffineTransform(scaleX: vScale, y: vScale))
                            let extent = ci.extent
                            self.visionQueue.async { [weak self] in
                                guard let self else { return }
                                defer { self.isVisionBusy = false }
                                autoreleasepool {
                                    if let cg = self.renderer.renderToCGImage(smallCI) {
                                        let rawMask = self.skinEngine.buildSkinRegions(
                                            for: cg,
                                            includePersonSegmentation: false,
                                            renderer: self.renderer
                                        ).skinMask
                                        if let rawMask {
                                            let sx = extent.width / max(rawMask.extent.width, 1)
                                            let sy = extent.height / max(rawMask.extent.height, 1)
                                            self.cachedSkinMaskSafe = rawMask.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                                        }
                                    }
                                }
                            }
                        }
                    } else if !beautyActive {
                        self.cachedSkinMaskSafe = nil
                    }

                    let outCI: CIImage
                    if comparing || !config.hasAnyActiveProcessing {
                        outCI = ci
                    } else {
                        outCI = self.pipeline.process(
                            ci,
                            configuration: config,
                            skinMask: self.cachedSkinMaskSafe,
                            depthMap: self.cachedDepthMapSafe,
                            isFinalCapture: false
                        )
                    }

                    Task { @MainActor [weak self] in
                        self?.previewCIImage = outCI
                    }
                }
            }
        }
    }

    public func switchMode(_ mode: AGCameraMode) {
        selectedMode = mode
        AGHaptics.detent()
        switch mode {
        case .portrait:
            settings.renderConfig.portrait.isEnabled = true
        case .nightSight:
            settings.renderConfig.processingMode = .smartHDR
            settings.renderConfig.hdrLevel = .strong
            settings.renderConfig.dynamicRangeLevel = .strong
            settings.renderConfig.portrait.isEnabled = false
        case .astro:
            settings.renderConfig.processingMode = .smartHDR
            settings.renderConfig.dynamicRangeLevel = .medium
            settings.renderConfig.portrait.isEnabled = false
            showToast(IGAstrophotographyEngine.isTripodSteady(stabilityScore: motion.stabilityScore) ? "Tripod steady · Ready for Astro" : "Hold steady or mount on tripod")
        case .actionPan:
            settings.renderConfig.portrait.isEnabled = false
            showToast("Action Pan · Subject stays sharp")
        case .macro:
            if let uw = camera.capabilityReport.availableLenses.first(where: { $0.focalLengthMM < 18 }) {
                camera.selectLens(uw)
            }
            settings.renderConfig.portrait.isEnabled = false
        case .video:
            camera.applyVideoColorProfile(settings.videoColorProfile, resolution: settings.videoResolution, fps: settings.videoFPS, stabilizationEnabled: settings.videoStabilizationEnabled)
            settings.renderConfig.portrait.isEnabled = false
        case .photo, .longExposure, .panorama:
            settings.renderConfig.portrait.isEnabled = false
        }
    }

    // MARK: Primary Shutter Action

    public func triggerShutter() {
        switch selectedMode {
        case .video:
            toggleVideoRecording()
        case .longExposure:
            toggleLongExposureCapture()
        case .astro:
            toggleAstroCapture()
        case .panorama:
            togglePanoramaCapture()
        default:
            Task { await performStillCapture() }
        }
    }

    public func performStillCapture() async {
        guard !isCapturing else { return }
        if settings.timerSeconds > 0 {
            for sec in stride(from: settings.timerSeconds, through: 1, by: -1) {
                countdownRemaining = sec
                AGHaptics.softTap()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            countdownRemaining = 0
        }

        isCapturing = true
        AGHaptics.shutter()
        defer { isCapturing = false }

        do {
            // Single centralized capture configuration shared across capture, processing, and saving
            let cap = settings.currentCaptureConfiguration(mode: selectedMode, flashMode: camera.flashMode)
            let config = cap.renderConfig
            let supportedDims = camera.currentSupportedMaxPhotoDimensions()
            let wantsPortrait = (cap.mode == .portrait || config.portrait.isEnabled)
            let wantsStyles3 = cap.autoUnlockStyles3

            // Stage 1: Capture source (single frame OR HDR exposure bracket — NO early return bypass!)
            var primaryCaptured: AGCapturedFrameData?
            var hdrFusedCI: CIImage?
            var hdrCountLabel = ""

            if config.processingMode == .smartHDR && config.hdrLevel != .off && !cap.format.isRAW {
                let bracketFrames = try await captureEngine.captureExposureBracket(
                    frameCount: cap.exposureBracketCount,
                    spreadEV: config.hdrLevel.bracketSpreadEV,
                    preferRAW: false,
                    resolution: cap.resolution,
                    supportedDimensions: supportedDims
                )
                let midIdx = bracketFrames.count / 2
                if !bracketFrames.isEmpty {
                    primaryCaptured = bracketFrames[midIdx]
                }
                let ciFrames = bracketFrames.compactMap { $0.processedData.flatMap { CIImage(data: $0) } }
                if ciFrames.count >= 2,
                   let fused = hdrEngine.fuseFrames(ciFrames, options: AGHDRFusionOptions(level: config.hdrLevel)) {
                    hdrFusedCI = fused.image
                    hdrCountLabel = " · HDR \(fused.fusedFrameCount)f"
                }
            }

            if primaryCaptured == nil {
                primaryCaptured = try await captureEngine.capturePhoto(
                    format: cap.format,
                    resolution: cap.resolution,
                    flashMode: cap.flashMode,
                    livePhoto: cap.livePhotoEnabled,
                    zeroShutterLag: cap.zeroShutterLag,
                    enableDepth: wantsPortrait,
                    embedSemanticMattes: wantsStyles3 || config.beauty.hasActiveEffect || config.style.texturePreset == .softSkin,
                    supportedDimensions: supportedDims
                )
            }

            guard let captured = primaryCaptured else {
                showToast("No image data returned by camera.")
                return
            }

            if captured.wasFallbackFromRAW, let note = captured.fallbackExplanation {
                lastCaptureNotice = note
                showToast(note)
            }

            let originalData = captured.rawDNGData ?? captured.processedData ?? Data()

            // Stage 2: Native unbaked HEIC fast path (preserves REAL HDR gain map, depth/PortraitEffectsMatte
            // for Apple Photos editable Depth `ƒ` slider, AND native Styles 2/3 metadata!)
            let nonPortraitSoftwareEdits =
                (config.processingMode != .stockOff) ||
                config.dynamicRangeLevel != .off ||
                abs(config.toneFusionRecoverHighlights) > 0.005 ||
                abs(config.toneFusionLiftShadows) > 0.005 ||
                abs(config.dualExposureHighlights) > 0.005 ||
                abs(config.dualExposureShadows) > 0.005 ||
                config.style.hasActiveEffect ||
                config.grading.hasActiveEffect ||
                config.beauty.hasActiveEffect ||
                !config.activeLUTs.isEmpty

            // Round-3 Bug #2 fix: if the user changed Portrait aperture, virtual lighting, or depth-map
            // preview, run the software Portrait pipeline instead of skipping it via the native HEIC fast path!
            let portraitCustomEffects = wantsPortrait && AGPortraitEngine.requiresSoftwareRender(for: config.portrait)

            let needsSoftwarePixelPipeline =
                hdrFusedCI != nil ||
                nonPortraitSoftwareEdits ||
                portraitCustomEffects ||
                captured.rawDNGData != nil ||
                cap.mode == .nightSight ||
                cap.mode == .actionPan ||
                (camera.activePosition == .front && cap.upscaleFrontTo24MP) ||
                cap.format == .tiff ||
                cap.format == .jpeg

            if !needsSoftwarePixelPipeline, let nativeHEIC = captured.processedData {
                var saveData = nativeHEIC
                var s3Note = ""
                var grpLabel: String? = wantsPortrait ? "Native Portrait (Depth)" : nil
                if wantsStyles3 {
                    do {
                        let patched = try styles3Bridge.unlockStyles3(
                            heicData: nativeHEIC,
                            analyzePhoto: true,
                            detectPeople: true,
                            allowSDR: true
                        )
                        saveData = patched.data
                        grpLabel = wantsPortrait ? "Portrait + Styles 3" : "Styles 3 (\(patched.modeLabel))"
                        s3Note = " · Styles 3"
                        lastStyles3Status = "OK (\(patched.modeLabel)): \(patched.textureSummary)"
                    } catch {
                        s3Note = " · S3 failed"
                        lastStyles3Status = "Styles 3 error: \(error.localizedDescription)"
                    }
                }
                let metaSummary = AGRAWEngine.inspectMetadata(data: nativeHEIC)
                _ = await library.saveCapture(
                    renderedData: saveData,
                    originalData: nativeHEIC,
                    rawData: nil,
                    format: .heif,
                    livePhotoMovieURL: captured.livePhotoMovieURL,
                    lensLabel: camera.activePhysicalCameraName,
                    metadata: metaSummary,
                    recipe: config,
                    groupLabel: grpLabel
                )
                let label = wantsPortrait ? "Saved Portrait HEIF (Depth intact)" : "Saved Native HEIF"
                showToast("\(label)\(s3Note)")
                AGHaptics.success()
                return
            }

            // Stage 3: Unified software pipeline (handles HDR+, Night Sight, Action Pan, Portrait CIDepthBlurEffect,
            // Beauty, Styles, LUTs, RAW/ProRAW, Aspect Crop, 24MP front upscale, AND preserves Depth + Styles 3!)
            let sourceCI: CIImage?
            if let fused = hdrFusedCI {
                sourceCI = fused
            } else if let raw = captured.rawDNGData {
                let rawSettings = config.processingMode == .pure
                    ? AGRAWDevelopmentSettings.forPure(intensity: config.processingIntensity, lensCorrection: config.lensCorrectionEnabled)
                    : AGRAWDevelopmentSettings.forNatural(intensity: config.processingIntensity, lensCorrection: config.lensCorrectionEnabled)
                sourceCI = rawEngine.developRAW(data: raw, settings: rawSettings)
                    ?? captured.processedData.flatMap { CIImage(data: $0) }
            } else {
                sourceCI = captured.processedData.flatMap { CIImage(data: $0) }
            }

            guard let inputCI = sourceCI else {
                showToast("Unable to decode captured image.")
                return
            }

            var skinMask = captured.skinMatteCIImage
            var personMask = captured.portraitMatteCIImage
            let hairMask = captured.hairMatteCIImage
            if (config.beauty.hasActiveEffect || config.style.texturePreset == .softSkin || wantsPortrait),
               let srcCG = renderer.renderToCGImage(inputCI) {
                let regions = skinEngine.buildSkinRegions(
                    for: srcCG,
                    semanticSkinMatte: captured.skinMatteCIImage,
                    includePersonSegmentation: wantsPortrait && personMask == nil,
                    renderer: renderer
                )
                skinMask = regions.skinMask ?? skinMask
                personMask = personMask ?? regions.personMask
            }

            let depthCI = captured.depthData.flatMap { AGPortraitEngine.depthImage(from: $0, targetSize: inputCI.extent.size) }
            var finalCI = pipeline.process(
                inputCI,
                configuration: config,
                skinMask: skinMask,
                depthMap: depthCI,
                personMask: personMask,
                hairMask: hairMask,
                isFinalCapture: true
            )

            // Night Sight chroma-first denoise NOW actually runs even when Smart HDR bracket fused first!
            if cap.mode == .nightSight {
                finalCI = renderer.applyChromaDenoiseGPU(finalCI, strength: cap.nightDenoiseStrength) ?? finalCI
            }

            // Action Pan directional background blur
            if cap.mode == .actionPan {
                finalCI = actionPanEngine.apply(finalCI, strength: 0.72, angleDegrees: 0.0)
            }

            // Optional honest 24MP front-sensor upscale when hardware caps native output below 24MP
            if camera.activePosition == .front && cap.upscaleFrontTo24MP {
                let sr = IGSuperResEngine.upscaleTo24MPIfNeeded(finalCI)
                finalCI = sr.image
                lastFrontResolutionNote = sr.label
            } else if camera.activePosition == .front {
                let mp = Double(finalCI.extent.width * finalCI.extent.height) / 1_000_000.0
                lastFrontResolutionNote = String(format: "Native %.0fMP", mp.rounded())
            }

            let outputFormat: AGCaptureFormat = (cap.format == .tiff || cap.format == .jpeg) ? cap.format : .heif
            // Avoid double-blur in Apple Photos when software Portrait bokeh/lighting is already baked into pixels;
            // the unbaked native HEIC (with full Depth + PortraitEffectsMatte) stays preserved in `originalData`!
            let embedDepthOnOutput = !portraitCustomEffects
            guard let finalCG = renderer.renderToCGImage(finalCI),
                  var finalData = AGCaptureEngine.encodeImage(
                      finalCG,
                      as: outputFormat,
                      metadata: captured.metadata,
                      depthData: embedDepthOnOutput ? captured.depthData : nil,
                      portraitEffectsMatte: embedDepthOnOutput ? captured.portraitEffectsMatte : nil
                  ) else {
                showToast("Failed to encode image.")
                return
            }

            var s3Toast = ""
            var groupLbl: String? = hdrCountLabel.isEmpty ? nil : "Smart HDR\(hdrCountLabel)"
            if wantsStyles3 && outputFormat == .heif {
                do {
                    let patched = try styles3Bridge.unlockStyles3FromImage(finalCI, renderer: renderer, metadata: captured.metadata)
                    finalData = patched.data
                    groupLbl = "Styles 3 (\(patched.modeLabel))"
                    s3Toast = " · S3"
                    lastStyles3Status = "OK (\(patched.modeLabel)): \(patched.textureSummary)"
                } catch {
                    s3Toast = " · S3 err"
                    lastStyles3Status = "Styles 3 error: \(error.localizedDescription)"
                }
            }

            let metaSummary = AGRAWEngine.inspectMetadata(data: originalData)
            _ = await library.saveCapture(
                renderedData: finalData,
                originalData: originalData,
                rawData: captured.rawDNGData,
                format: captured.formatUsed,
                livePhotoMovieURL: captured.livePhotoMovieURL,
                lensLabel: camera.activePhysicalCameraName,
                metadata: metaSummary,
                recipe: config,
                groupLabel: groupLbl
            )
            let badge = captured.rawDNGData != nil ? "DNG + \(outputFormat.rawValue)" : outputFormat.rawValue
            showToast("Saved \(badge)\(hdrCountLabel)\(s3Toast)")
            AGHaptics.success()
        } catch {
            AGHaptics.error()
            showToast("Capture failed: \(error.localizedDescription)")
        }
    }

    // MARK: Focus Bracketing & Stacking

    public func performFocusStackCapture() async {
        guard !isCapturing else { return }
        isCapturing = true
        showToast("Capturing \(settings.focusBracketCount) focus frames...")
        defer { isCapturing = false }

        do {
            let frames = try await captureEngine.captureFocusBracket(cameraEngine: camera, steps: settings.focusBracketCount)
            let ciFrames = frames.compactMap { $0.processedData.flatMap { CIImage(data: $0) } }
            guard ciFrames.count >= 2, let stacked = panoramaEngine.focusStack(ciFrames) else {
                showToast("Focus stacking needs at least 2 sharp frames.")
                return
            }
            guard let cg = renderer.renderToCGImage(stacked.image),
                  let data = AGCaptureEngine.encodeImage(cg, as: .heif) else { return }
            _ = await library.saveCapture(
                renderedData: data,
                originalData: data,
                rawData: nil,
                format: .heif,
                livePhotoMovieURL: nil,
                lensLabel: camera.activePhysicalCameraName,
                metadata: nil,
                recipe: settings.renderConfig,
                groupLabel: "Focus Stack (\(stacked.sourceFrameCount))"
            )
            showToast("Focus stack saved (\(stacked.sourceFrameCount) frames)")
            AGHaptics.success()
        } catch {
            showToast("Focus stack failed: \(error.localizedDescription)")
        }
    }

    // MARK: Long Exposure (Computational Multi-Frame Stack)

    public func toggleLongExposureCapture() {
        if isLongExposureActive {
            finalizeLongExposure()
        } else {
            longExposureFrames.removeAll()
            longExposureStart = Date()
            longExposureProgress = 0.0
            isLongExposureActive = true
            // Bug #2 fix: immediately enable live frame delivery even in Stock Off mode!
            syncSubsystemPowerStates()
            AGHaptics.detent()
            showToast("Stacking \(settings.longExposureMode.rawValue) (\(Int(settings.longExposureDurationSeconds))s)")
        }
    }

    private func handleLongExposureFrame(_ image: CIImage) {
        guard let start = longExposureStart else { return }
        if longExposureFrames.count < 24 {
            longExposureFrames.append(image)
        }
        let elapsed = Date().timeIntervalSince(start)
        let target = max(1.0, settings.longExposureDurationSeconds)
        longExposureProgress = AGMath.clamp(elapsed / target, min: 0.0, max: 1.0)
        if elapsed >= target {
            finalizeLongExposure()
        }
    }

    private func finalizeLongExposure() {
        isLongExposureActive = false
        syncSubsystemPowerStates()
        let frames = longExposureFrames
        longExposureFrames.removeAll()
        longExposureProgress = 0.0
        guard !frames.isEmpty else { return }

        Task {
            guard let stacked = longExposureEngine.stackFrames(frames, mode: settings.longExposureMode),
                  let cg = renderer.renderToCGImage(stacked),
                  let data = AGCaptureEngine.encodeImage(cg, as: .heif) else {
                showToast("Long exposure stacking failed.")
                return
            }
            _ = await library.saveCapture(
                renderedData: data,
                originalData: data,
                rawData: nil,
                format: .heif,
                livePhotoMovieURL: nil,
                lensLabel: camera.activePhysicalCameraName,
                metadata: nil,
                recipe: settings.renderConfig,
                groupLabel: "Stacked \(settings.longExposureMode.rawValue) (\(frames.count)f)"
            )
            showToast("Saved \(settings.longExposureMode.rawValue) · \(frames.count) stacked frames")
            AGHaptics.success()
        }
    }

    // MARK: Astrophotography (Computational Multi-Frame Stack)

    public func toggleAstroCapture() {
        if isAstroCapturing {
            finalizeAstroCapture()
        } else {
            astroFrames.removeAll()
            astroFramesCount = 0
            astroProgress = 0.0
            astroStart = Date()
            isAstroCapturing = true
            // Bug #2 fix: immediately enable live frame delivery even in Stock Off mode!
            syncSubsystemPowerStates()
            AGHaptics.detent()
            showToast("Astrophotography stacking (\(Int(settings.astroMaxSeconds))s)")
        }
    }

    private func handleAstroFrame(_ image: CIImage) {
        guard let start = astroStart else { return }
        if astroFrames.count < 36 {
            astroFrames.append(image)
            astroFramesCount = astroFrames.count
        }
        let elapsed = Date().timeIntervalSince(start)
        let target = max(4.0, settings.astroMaxSeconds)
        astroProgress = AGMath.clamp(elapsed / target, min: 0.0, max: 1.0)
        if elapsed >= target {
            finalizeAstroCapture()
        }
    }

    private func finalizeAstroCapture() {
        isAstroCapturing = false
        syncSubsystemPowerStates()
        let frames = astroFrames
        astroFrames.removeAll()
        astroProgress = 0.0
        guard !frames.isEmpty else { return }

        Task {
            guard let stacked = astroEngine.stackAndDenoise(frames: frames, isAstro: true, denoiseStrength: 0.6),
                  let cg = renderer.renderToCGImage(stacked),
                  let data = AGCaptureEngine.encodeImage(cg, as: .heif) else {
                showToast("Astro stack failed.")
                return
            }
            _ = await library.saveCapture(
                renderedData: data,
                originalData: data,
                rawData: nil,
                format: .heif,
                livePhotoMovieURL: nil,
                lensLabel: camera.activePhysicalCameraName,
                metadata: nil,
                recipe: settings.renderConfig,
                groupLabel: "Astro (\(frames.count)f)"
            )
            showToast("Saved Astro stack · \(frames.count) frames")
            AGHaptics.success()
        }
    }

    /// Runs `StylePortCore` (from nathanatgit/Shalielie) on a vault item so iOS 27 Photos
    /// unlocks native Photographic Styles 3 (Soft Skin, Glow, Film, Grain) controls.
    public func unlockStyles3ForVaultItem(_ item: AGVaultItem) async -> String {
        let origURL = library.urlForOriginal(item)
        let rawURL = library.urlForRAW(item)
        do {
            let result: IGStyles3BridgeResult
            if let rawURL,
               let dev = rawEngine.developRAW(url: rawURL, settings: .forNatural(intensity: item.recipe.processingIntensity)) {
                result = try styles3Bridge.unlockStyles3FromImage(dev, renderer: renderer, detectPeople: true)
            } else if let data = try? Data(contentsOf: origURL) {
                let elig = styles3Bridge.eligibility(of: data, allowSDR: true)
                if elig == .unsupported, let ci = CIImage(data: data) {
                    result = try styles3Bridge.unlockStyles3FromImage(ci, renderer: renderer, detectPeople: true)
                } else {
                    result = try styles3Bridge.unlockStyles3(heicData: data, detectPeople: true, allowSDR: true)
                }
            } else {
                return "Could not read original photo."
            }

            _ = await library.saveCapture(
                renderedData: result.data,
                originalData: result.data,
                rawData: nil,
                format: .heif,
                livePhotoMovieURL: nil,
                lensLabel: item.lensLabel,
                metadata: nil,
                recipe: item.recipe,
                groupLabel: "Styles 3 Unlocked (\(result.modeLabel))"
            )
            AGHaptics.success()
            return "Saved Styles 3 HEIC to Photos (\(result.textureSummary))"
        } catch {
            AGHaptics.error()
            return "Styles 3 patch error: \(error.localizedDescription)"
        }
    }

    // MARK: Panorama

    public func togglePanoramaCapture() {
        if isPanoramaCapturing {
            isPanoramaCapturing = false
            syncSubsystemPowerStates()
            let frames = panoramaFrames
            panoramaFrames.removeAll()
            panoramaFramesCount = 0
            guard frames.count >= 2 else {
                showToast("Pan slowly to capture at least 2 frames.")
                return
            }
            Task {
                guard let result = panoramaEngine.stitchPanorama(frames),
                      let cg = renderer.renderToCGImage(result.image),
                      let data = AGCaptureEngine.encodeImage(cg, as: .heif) else {
                    showToast("Panorama stitch failed.")
                    return
                }
                _ = await library.saveCapture(
                    renderedData: data,
                    originalData: data,
                    rawData: nil,
                    format: .heif,
                    livePhotoMovieURL: nil,
                    lensLabel: camera.activePhysicalCameraName,
                    metadata: nil,
                    recipe: settings.renderConfig,
                    groupLabel: "Pano \(result.width)×\(result.height)"
                )
                showToast("Panorama saved (\(result.width)×\(result.height))")
                AGHaptics.success()
            }
        } else {
            panoramaFrames.removeAll()
            isPanoramaCapturing = true
            // Bug #2 fix: immediately enable live frame delivery so previewCIImage populates in Stock Off mode!
            syncSubsystemPowerStates()
            addPanoramaSampleFrame()
        }
    }

    public func addPanoramaSampleFrame() {
        guard isPanoramaCapturing else { return }
        pendingPanoCapture = true
    }

    // MARK: Video

    public func toggleVideoRecording() {
        if videoEngine.isRecording {
            Task {
                let url = await videoEngine.stopRecording()
                syncSubsystemPowerStates()
                if let url {
                    let ok = await library.saveVideoToPhotos(url: url)
                    showToast(ok ? "Video saved to Photos" : "Video saved locally: \(url.lastPathComponent)")
                } else {
                    showToast(videoEngine.lastError ?? "Recording stopped with error.")
                }
            }
        } else {
            guard !videoEngine.isFinishing else {
                showToast("Finishing previous recording…")
                return
            }
            do {
                var extURL: URL? = nil
                if settings.recordToExternalStorage {
                    if let path = settings.externalStoragePath {
                        extURL = URL(fileURLWithPath: path)
                    } else {
                        showToast("No external folder selected; saving internally.")
                    }
                }
                let isPortrait = AGVideoEngine.isPortraitOrientation(
                    imageSize: camera.activePreviewImageSize,
                    deviceOrientation: UIDevice.current.orientation
                )
                let didPromote = try videoEngine.startRecording(
                    resolution: settings.videoResolution,
                    fps: settings.videoFPS,
                    codec: settings.videoCodec,
                    colorProfile: settings.videoColorProfile,
                    portrait: isPortrait,
                    externalStorageDirectory: extURL
                )
                syncSubsystemPowerStates()
                if let warn = camera.lastVideoFormatWarning {
                    showToast(warn)
                } else if didPromote {
                    showToast("HEVC Main10 used for 10-bit \(settings.videoColorProfile.rawValue)")
                } else {
                    showToast("Recording \(settings.videoResolution.rawValue) \(settings.videoFPS)fps · \(settings.videoCodec.rawValue)")
                }
            } catch {
                syncSubsystemPowerStates()
                showToast("Video error: \(error.localizedDescription)")
            }
        }
    }

    public func reloadLUTLibrary() {
        availableLUTs = lutEngine.loadLibrary()
    }

    public func showToast(_ message: String) {
        statusToast = message
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if !Task.isCancelled {
                self.statusToast = nil
            }
        }
    }
}

public enum AGDrawerType: String, Identifiable {
    case styles
    case beauty
    case pro

    public var id: String { rawValue }
}
