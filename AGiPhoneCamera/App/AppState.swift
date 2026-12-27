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

    private struct PipelineStateSnapshot {
        var isPreviewBusy = false
        var isVisionBusy = false
        var pendingVideoBakeFrames = 0
        var lastVisionTimestamp: CFAbsoluteTime = 0
        var latestConfig: AGRenderConfiguration = .stockDefault
        var latestThermal: ProcessInfo.ThermalState = .nominal
        var isBeforeAfter = false
        var cachedSkinMask: CIImage?
        var cachedDepthMap: CIImage?
        var activeLiveCaptureStacking = false
        var activeVideoRecording = false
        var activeBakeVideoEffects = false
        var videoLiveBeautyEnabled = false
        var isLongExp = false
        var isAstro = false
        var longExpInterval: Double = 0.25
        var astroInterval: Double = 0.65
        var activeStackToken: UUID? = nil
        var activePanoToken: UUID? = nil
        var pendingPanoCount = 0
        var inFlightPanoRenders = 0
        var lastStackCaptureTime: CFAbsoluteTime = 0
    }

    private let previewQueue = DispatchQueue(label: "com.mindgrind.igcam.preview", qos: .userInteractive)
    private let visionQueue = DispatchQueue(label: "com.mindgrind.igcam.vision", qos: .utility)
    private let videoBakeQueue = DispatchQueue(label: "com.mindgrind.igcam.videobake", qos: .userInitiated)
    private let stateLock = NSLock()
    private var pipelineState = PipelineStateSnapshot()
    private var configCancellables: Set<AnyCancellable> = []

    private static let maxPanoramaFrames = 12
    private static let maxPendingVideoBakeFrames = 3
    private var longExposureFrames: [CIImage] = []
    private var longExposureStart: Date?
    private var longExposureToken: UUID?
    private var astroFrames: [CIImage] = []
    private var astroStart: Date?
    private var astroToken: UUID?
    private var panoramaFrames: [CIImage] = []
    private var panoramaToken: UUID?
    private var toastTask: Task<Void, Never>?
    private var latestRawPixelBuffer: CVPixelBuffer?

    private func withPipelineState<T>(_ body: (inout PipelineStateSnapshot) -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body(&pipelineState)
    }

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
            applyHardwareSettingsToCamera()
            if settings.recordToExternalStorage {
                let res = settings.resolveExternalStorageURL()
                if let warn = res.warning {
                    showToast(warn)
                }
            }
        }
    }

    /// Pushes current persisted/reset hardware preferences directly to `AGCameraEngine`
    /// so startup and Reset All always leave the real camera matching the UI!
    public func applyHardwareSettingsToCamera() {
        camera.setMirrorFrontCamera(settings.mirrorFrontCamera)
        camera.setVideoStabilizationEnabled(settings.videoStabilizationEnabled)
        camera.setSmartFramingEnabled(settings.centerStage.smartFramingEnabled)
        if settings.centerStage.fullSquareSensor {
            settings.aspectRatio = .oneOne
            camera.applyDynamicAspectRatio(.oneOne)
        } else {
            camera.applyDynamicAspectRatio(settings.aspectRatio)
        }
    }

    public func onDisappear() {
        motion.stop()
        camera.isLiveFrameProcessingEnabled = false
        camera.isHistogramEnabled = false
        camera.stopSession()
    }

    /// STRICT POWER & GPU GATE: Every module that is OFF consumes ZERO GPU/CPU/ISP/CoreMotion resources.
    /// NEVER suspends `AVCaptureSession` during active video recording or multi-frame stacking!
    public func syncSubsystemPowerStates() {
        let overlayOpen = showingLibrary || showingSettings || showingLUTStudio
        let hasActiveCapture = videoEngine.isRecording || videoEngine.isFinishing || isLongExposureActive || isAstroCapturing || isPanoramaCapturing
        camera.setSuspendedForOverlay(overlayOpen && !hasActiveCapture)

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
        // Opening Settings/LUT sheet mid-recording MUST NOT freeze video or drop audio/video sync!
        let needsStack = isLongExposureActive || isAstroCapturing || isPanoramaCapturing
        let bakeEffectsToVideo = videoEngine.isRecording && settings.applyEffectsToVideo && (settings.renderConfig.hasAnyActiveProcessing || settings.videoLiveBeautyEnabled)
        let needsGPU = needsStack || bakeEffectsToVideo || (!overlayOpen && settings.needsGPUViewfinder)

        camera.isVideoFrameDeliveryEnabled = videoEngine.isRecording && !bakeEffectsToVideo
        camera.isLiveFrameProcessingEnabled = needsGPU

        let longExpInt = max(0.22, settings.longExposureDurationSeconds / 24.0)
        let astroInt = max(0.25, settings.astroMaxSeconds / 36.0)
        let cfgSnap = settings.renderConfig
        let thermalSnap = camera.thermalState
        let cmpSnap = isBeforeAfterComparing
        let beautyVideoOn = settings.videoLiveBeautyEnabled
        let leActive = isLongExposureActive
        let astroActive = isAstroCapturing
        let recActive = videoEngine.isRecording
        let activeTok = astroActive ? astroToken : (leActive ? longExposureToken : nil)
        let panoTok = isPanoramaCapturing ? panoramaToken : nil

        withPipelineState { st in
            st.activeLiveCaptureStacking = leActive || astroActive
            st.isLongExp = leActive
            st.isAstro = astroActive
            st.longExpInterval = longExpInt
            st.astroInterval = astroInt
            st.activeStackToken = activeTok
            st.activePanoToken = panoTok
            st.activeVideoRecording = recActive
            st.activeBakeVideoEffects = bakeEffectsToVideo
            st.videoLiveBeautyEnabled = beautyVideoOn
            st.latestConfig = cfgSnap
            st.latestThermal = thermalSnap
            st.isBeforeAfter = cmpSnap
            if !needsGPU {
                st.cachedSkinMask = nil
            }
        }

        if !needsGPU {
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
            let depthImg = AGPortraitEngine.normalizedDisparityImage(from: depthData, targetSize: CGSize(width: 480, height: 640))
            self.withPipelineState { st in st.cachedDepthMap = depthImg }
        }

        camera.onAudioSample = { [weak self] sample in
            Task { @MainActor [weak self] in
                guard let self, self.videoEngine.isRecording else { return }
                self.videoEngine.appendAudioSample(sample)
            }
        }

        camera.onRawVideoSample = { [weak self] pixelBuffer, pts in
            guard let self else { return }
            let shouldSend = self.withPipelineState { $0.activeVideoRecording && !$0.activeBakeVideoEffects }
            guard shouldSend else { return }
            self.videoEngine.appendVideoFrame(pixelBuffer, presentationTime: pts)
        }

        camera.onVideoFrame = { [weak self] pixelBuffer, pts in
            guard let self else { return }

            // Bounded FIFO queue (max 3 in-flight frames) for opt-in baked video effects so
            // short 60fps processing bursts never drop frames while preventing runaway memory!
            let bakeSnap = self.withPipelineState { st -> (config: AGRenderConfiguration, comparing: Bool, skinMask: CIImage?, depthMap: CIImage?, liveBeauty: Bool)? in
                guard st.activeVideoRecording && st.activeBakeVideoEffects else { return nil }
                guard st.pendingVideoBakeFrames < Self.maxPendingVideoBakeFrames else { return nil }
                st.pendingVideoBakeFrames += 1
                return (st.latestConfig, st.isBeforeAfter, st.cachedSkinMask, st.cachedDepthMap, st.videoLiveBeautyEnabled)
            }
            if let bake = bakeSnap {
                self.videoBakeQueue.async { [weak self] in
                    guard let self else { return }
                    defer { self.withPipelineState { $0.pendingVideoBakeFrames = max(0, $0.pendingVideoBakeFrames - 1) } }
                    autoreleasepool {
                        let fullCI = CIImage(cvPixelBuffer: pixelBuffer)
                        var cfg = bake.config
                        if bake.liveBeauty && !cfg.beauty.isEnabled {
                            cfg.beauty.apply(preset: .natural)
                        }
                        let outCI = (!bake.comparing && cfg.hasAnyActiveProcessing)
                            ? self.pipeline.process(
                                fullCI,
                                configuration: cfg,
                                skinMask: bake.skinMask,
                                depthMap: bake.depthMap,
                                isFinalCapture: false
                            )
                            : fullCI
                        self.videoEngine.appendVideoCIImage(outCI, sourceBuffer: pixelBuffer, presentationTime: pts)
                    }
                }
            }

            // Lock-synchronized preview busy flag (zero cross-queue race!)
            let snap = self.withPipelineState { st -> (config: AGRenderConfiguration, thermal: ProcessInfo.ThermalState, comparing: Bool, shouldAccumulate: Bool, isAstro: Bool, minInterval: Double, stackToken: UUID?, skinMask: CIImage?, depthMap: CIImage?)? in
                guard !st.isPreviewBusy else { return nil }
                st.isPreviewBusy = true
                let interval = st.isAstro ? st.astroInterval : st.longExpInterval
                return (st.latestConfig, st.latestThermal, st.isBeforeAfter, st.activeLiveCaptureStacking, st.isAstro, interval, st.activeStackToken, st.cachedSkinMask, st.cachedDepthMap)
            }
            guard let s = snap else { return }

            self.previewQueue.async { [weak self] in
                guard let self else { return }
                defer { self.withPipelineState { $0.isPreviewBusy = false } }

                autoreleasepool {
                    let fullCI = CIImage(cvPixelBuffer: pixelBuffer)
                    let fullMaxEdge = max(fullCI.extent.width, fullCI.extent.height)

                    // Token-guarded counter-based Panorama frame grab (tracks in-flight renders & prevents cross-session leaks!)
                    let panoReq = self.withPipelineState { st -> UUID? in
                        guard st.pendingPanoCount > 0, let tok = st.activePanoToken else { return nil }
                        st.pendingPanoCount -= 1
                        st.inFlightPanoRenders += 1
                        return tok
                    }
                    if let panoTok = panoReq, fullMaxEdge > 0 {
                        let pScale = min(1.0, 3840.0 / fullMaxEdge)
                        let panoCI = pScale < 1.0 ? fullCI.transformed(by: CGAffineTransform(scaleX: pScale, y: pScale)) : fullCI
                        if let cg = self.renderer.renderToCGImage(panoCI) {
                            let ownedPano = CIImage(cgImage: cg)
                            Task { @MainActor [weak self] in
                                guard let self else { return }
                                self.withPipelineState { $0.inFlightPanoRenders = max(0, $0.inFlightPanoRenders - 1) }
                                guard self.isPanoramaCapturing, self.panoramaToken == panoTok, self.panoramaFrames.count < Self.maxPanoramaFrames else { return }
                                self.panoramaFrames.append(ownedPano)
                                self.panoramaFramesCount = self.panoramaFrames.count
                                AGHaptics.tick()
                            }
                        } else {
                            self.withPipelineState { $0.inFlightPanoRenders = max(0, $0.inFlightPanoRenders - 1) }
                        }
                    } else if panoReq != nil {
                        self.withPipelineState { $0.inFlightPanoRenders = max(0, $0.inFlightPanoRenders - 1) }
                    }

                    // Duration-spaced Long Exposure / Astro high-res frame grab tagged with unique session token
                    if s.shouldAccumulate, let tok = s.stackToken, fullMaxEdge > 0 {
                        let shouldGrab = self.withPipelineState { st -> Bool in
                            let now = CFAbsoluteTimeGetCurrent()
                            guard now - st.lastStackCaptureTime >= s.minInterval else { return false }
                            st.lastStackCaptureTime = now
                            return true
                        }
                        if shouldGrab {
                            let sScale = min(1.0, 2560.0 / fullMaxEdge)
                            let stackCI = sScale < 1.0 ? fullCI.transformed(by: CGAffineTransform(scaleX: sScale, y: sScale)) : fullCI
                            if let cg = self.renderer.renderToCGImage(stackCI) {
                                let ownedCI = CIImage(cgImage: cg)
                                Task { @MainActor [weak self] in
                                    guard let self else { return }
                                    if s.isAstro {
                                        self.handleAstroFrame(ownedCI, token: tok)
                                    } else {
                                        self.handleLongExposureFrame(ownedCI, token: tok)
                                    }
                                }
                            }
                        }
                    }

                    // Cap live GPU preview to max 960px (and downscale further under heat) so A19 Pro stays cool!
                    var ci = fullCI
                    let targetEdge = 960.0 * Double(AGMetalRenderer.thermalPreviewScale(for: s.thermal))
                    if fullMaxEdge > targetEdge && fullMaxEdge > 0 {
                        let scale = CGFloat(targetEdge / fullMaxEdge)
                        ci = ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                    }

                    // Throttled background Vision face/skin mask (max ~2.5 Hz at 384px — NEVER on MainActor!)
                    let beautyActive = s.config.beauty.hasActiveEffect ||
                        (s.config.style.texturePreset == .softSkin && s.config.style.textureIntensity > 0.05)
                    if beautyActive && s.thermal != .critical {
                        let startVision = self.withPipelineState { st -> Bool in
                            let now = CFAbsoluteTimeGetCurrent()
                            guard !st.isVisionBusy && (now - st.lastVisionTimestamp) >= 0.40 else { return false }
                            st.isVisionBusy = true
                            st.lastVisionTimestamp = now
                            return true
                        }
                        if startVision {
                            let vScale = min(1.0, 384.0 / max(ci.extent.width, ci.extent.height, 1.0))
                            let smallCI = ci.transformed(by: CGAffineTransform(scaleX: vScale, y: vScale))
                            let extent = ci.extent
                            self.visionQueue.async { [weak self] in
                                guard let self else { return }
                                defer { self.withPipelineState { $0.isVisionBusy = false } }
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
                                            let scaledMask = rawMask.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                                            self.withPipelineState { $0.cachedSkinMask = scaledMask }
                                        }
                                    }
                                }
                            }
                        }
                    } else if !beautyActive {
                        self.withPipelineState { $0.cachedSkinMask = nil }
                    }

                    let outCI: CIImage
                    if s.comparing || !s.config.hasAnyActiveProcessing {
                        outCI = ci
                    } else {
                        outCI = self.pipeline.process(
                            ci,
                            configuration: s.config,
                            skinMask: s.skinMask,
                            depthMap: s.depthMap,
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

    public var isCaptureSessionBusy: Bool {
        videoEngine.isRecording || videoEngine.isFinishing || isPanoramaCapturing || isLongExposureActive || isAstroCapturing
    }

    public func switchMode(_ mode: AGCameraMode) {
        guard mode != selectedMode else { return }
        guard !isCaptureSessionBusy else {
            showToast("Stop current capture before switching modes.")
            AGHaptics.error()
            return
        }
        let wasVideo = (selectedMode == .video)
        selectedMode = mode
        AGHaptics.detent()
        if wasVideo && mode != .video {
            // Restore full-resolution still-photo format when exiting Video mode!
            camera.restoreStillPhotoFormat()
        }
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
        // Always prioritize stopping an active recording regardless of mode state!
        if videoEngine.isRecording {
            toggleVideoRecording()
            return
        }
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
                // Cap HDR bracket resolution at 24MP to prevent 3-5x 48MP Jetsam memory spikes
                let bracketRes: AGResolutionPreference = (cap.resolution == .max48MP) ? .balanced24MP : cap.resolution
                if cap.resolution == .max48MP {
                    showToast("HDR bracket capped at 24MP for memory safety.")
                }
                let bracketFrames = try await captureEngine.captureExposureBracket(
                    frameCount: cap.exposureBracketCount,
                    spreadEV: config.hdrLevel.bracketSpreadEV,
                    preferRAW: false,
                    resolution: bracketRes,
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

            // Round-6 fix: inspect ACTUAL EXIF-oriented captured still photo dimensions (NOT video preview size!)
            let actualPhotoSize: CGSize? = captured.processedData.flatMap { AGCaptureEngine.imageDimensions(from: $0) }
                ?? captured.rawDNGData.flatMap { AGCaptureEngine.imageDimensions(from: $0) }
            let cropNeedsSoftware: Bool
            if let sz = actualPhotoSize, sz.height > 0 {
                cropNeedsSoftware = abs(Double(sz.width / sz.height) - cap.aspectRatio.ratio) > 0.025
            } else {
                cropNeedsSoftware = false
            }

            let needsSoftwarePixelPipeline =
                hdrFusedCI != nil ||
                nonPortraitSoftwareEdits ||
                portraitCustomEffects ||
                cropNeedsSoftware ||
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
            var didUpscaleFront = false
            if camera.activePosition == .front && cap.upscaleFrontTo24MP {
                let sr = IGSuperResEngine.upscaleTo24MPIfNeeded(finalCI)
                finalCI = sr.image
                didUpscaleFront = sr.wasUpscaled
                lastFrontResolutionNote = sr.label
            } else if camera.activePosition == .front {
                let mp = Double(finalCI.extent.width * finalCI.extent.height) / 1_000_000.0
                lastFrontResolutionNote = String(format: "Native %.0fMP", mp.rounded())
            }

            let outputFormat: AGCaptureFormat = (cap.format == .tiff || cap.format == .jpeg) ? cap.format : .heif
            // Round-5 fix: embed depth ONLY when the software Portrait stage did NOT already blur pixels
            // AND geometry was unchanged (no HDR fusion / crop / upscale misalignment!).
            let portraitStageDidRun = config.portrait.isEnabled && (depthCI != nil || personMask != nil)
            let geometryChanged = (hdrFusedCI != nil) || cropNeedsSoftware || didUpscaleFront
            let embedDepthOnOutput = !portraitStageDidRun && !geometryChanged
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
                    // Prefer direct HEIC patching when depth was embedded so we don't re-render and strip depth!
                    let patched: IGStyles3BridgeResult
                    if embedDepthOnOutput, let direct = try? styles3Bridge.unlockStyles3(heicData: finalData, analyzePhoto: true, detectPeople: true, allowSDR: true) {
                        patched = direct
                    } else {
                        patched = try styles3Bridge.unlockStyles3FromImage(finalCI, renderer: renderer, metadata: captured.metadata)
                    }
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
            longExposureToken = UUID()
            longExposureProgress = 0.0
            isLongExposureActive = true
            syncSubsystemPowerStates()
            AGHaptics.detent()
            showToast("Stacking \(settings.longExposureMode.rawValue) (\(Int(settings.longExposureDurationSeconds))s)")
        }
    }

    private func handleLongExposureFrame(_ image: CIImage, token: UUID) {
        guard isLongExposureActive, longExposureToken == token, let start = longExposureStart else { return }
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
        guard isLongExposureActive else { return }
        isLongExposureActive = false
        longExposureStart = nil
        longExposureToken = nil
        syncSubsystemPowerStates()
        let frames = longExposureFrames
        let mode = settings.longExposureMode
        let recipe = settings.renderConfig
        let lensName = camera.activePhysicalCameraName
        longExposureFrames.removeAll()
        longExposureProgress = 0.0
        guard !frames.isEmpty else { return }

        Task {
            let encoded = await Task.detached(priority: .userInitiated) { [longExposureEngine, renderer] () -> Data? in
                guard let stacked = longExposureEngine.stackFrames(frames, mode: mode),
                      let cg = renderer.renderToCGImage(stacked) else { return nil }
                return AGCaptureEngine.encodeImage(cg, as: .heif)
            }.value
            guard let data = encoded else {
                showToast("Long exposure stacking failed.")
                return
            }
            _ = await library.saveCapture(
                renderedData: data,
                originalData: data,
                rawData: nil,
                format: .heif,
                livePhotoMovieURL: nil,
                lensLabel: lensName,
                metadata: nil,
                recipe: recipe,
                groupLabel: "Stacked \(mode.rawValue) (\(frames.count)f)"
            )
            showToast("Saved \(mode.rawValue) · \(frames.count) stacked frames")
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
            astroToken = UUID()
            isAstroCapturing = true
            syncSubsystemPowerStates()
            AGHaptics.detent()
            showToast("Astrophotography stacking (\(Int(settings.astroMaxSeconds))s)")
        }
    }

    private func handleAstroFrame(_ image: CIImage, token: UUID) {
        guard isAstroCapturing, astroToken == token, let start = astroStart else { return }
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
        guard isAstroCapturing else { return }
        isAstroCapturing = false
        astroStart = nil
        astroToken = nil
        syncSubsystemPowerStates()
        let frames = astroFrames
        let recipe = settings.renderConfig
        let lensName = camera.activePhysicalCameraName
        astroFrames.removeAll()
        astroProgress = 0.0
        guard !frames.isEmpty else { return }

        Task {
            let encoded = await Task.detached(priority: .userInitiated) { [astroEngine, renderer] () -> Data? in
                guard let stacked = astroEngine.stackAndDenoise(frames: frames, isAstro: true, denoiseStrength: 0.6),
                      let cg = renderer.renderToCGImage(stacked) else { return nil }
                return AGCaptureEngine.encodeImage(cg, as: .heif)
            }.value
            guard let data = encoded else {
                showToast("Astro stack failed.")
                return
            }
            _ = await library.saveCapture(
                renderedData: data,
                originalData: data,
                rawData: nil,
                format: .heif,
                livePhotoMovieURL: nil,
                lensLabel: lensName,
                metadata: nil,
                recipe: recipe,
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
            panoramaToken = nil
            withPipelineState {
                $0.activePanoToken = nil
                $0.pendingPanoCount = 0
            }
            syncSubsystemPowerStates()
            let frames = panoramaFrames
            let recipe = settings.renderConfig
            let lensName = camera.activePhysicalCameraName
            panoramaFrames.removeAll()
            panoramaFramesCount = 0
            guard frames.count >= 2 else {
                showToast("Pan slowly to capture at least 2 frames.")
                return
            }
            Task {
                let stitched = await Task.detached(priority: .userInitiated) { [panoramaEngine, renderer] () -> (data: Data, w: Int, h: Int)? in
                    guard let result = panoramaEngine.stitchPanorama(frames),
                          let cg = renderer.renderToCGImage(result.image),
                          let data = AGCaptureEngine.encodeImage(cg, as: .heif) else { return nil }
                    return (data, result.width, result.height)
                }.value
                guard let stitched else {
                    showToast("Panorama stitch failed.")
                    return
                }
                _ = await library.saveCapture(
                    renderedData: stitched.data,
                    originalData: stitched.data,
                    rawData: nil,
                    format: .heif,
                    livePhotoMovieURL: nil,
                    lensLabel: lensName,
                    metadata: nil,
                    recipe: recipe,
                    groupLabel: "Pano \(stitched.w)×\(stitched.h)"
                )
                showToast("Panorama saved (\(stitched.w)×\(stitched.h))")
                AGHaptics.success()
            }
        } else {
            panoramaFrames.removeAll()
            let newTok = UUID()
            panoramaToken = newTok
            withPipelineState {
                $0.activePanoToken = newTok
                $0.pendingPanoCount = 0
                $0.inFlightPanoRenders = 0
            }
            isPanoramaCapturing = true
            syncSubsystemPowerStates()
            addPanoramaSampleFrame()
        }
    }

    public func addPanoramaSampleFrame() {
        guard isPanoramaCapturing else { return }
        let accepted = withPipelineState { st -> Bool in
            let total = panoramaFrames.count + st.pendingPanoCount + st.inFlightPanoRenders
            guard total < Self.maxPanoramaFrames else { return false }
            st.pendingPanoCount += 1
            return true
        }
        if !accepted {
            showToast("Panorama max \(Self.maxPanoramaFrames) frames reached.")
        }
    }

    private func flushVideoBakeQueue() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            videoBakeQueue.async { cont.resume() }
        }
    }

    // MARK: Video

    public func toggleVideoRecording() {
        if videoEngine.isRecording {
            Task {
                // Stop accepting new frames into videoBakeQueue & drain already-queued baked frames before finalizing!
                withPipelineState { $0.activeVideoRecording = false }
                await flushVideoBakeQueue()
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
            guard !videoEngine.isFinishing && !camera.isConfiguringVideoFormat else {
                showToast(camera.isConfiguringVideoFormat ? "Applying video format…" : "Finishing previous recording…")
                return
            }
            Task {
                // Round-6 fix: confirm video format synchronously on sessionQueue BEFORE starting writer!
                let check = await camera.applyVideoColorProfileAndWait(
                    settings.videoColorProfile,
                    resolution: settings.videoResolution,
                    fps: settings.videoFPS,
                    stabilizationEnabled: settings.videoStabilizationEnabled
                )
                guard check.ok else {
                    showToast(check.warning ?? "Requested video format is unavailable.")
                    AGHaptics.error()
                    return
                }
                do {
                    let extResult = settings.resolveExternalStorageURL()
                    if let warn = extResult.warning {
                        showToast(warn)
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
                        externalStorageDirectory: extResult.url
                    )
                    syncSubsystemPowerStates()
                    if didPromote {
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
