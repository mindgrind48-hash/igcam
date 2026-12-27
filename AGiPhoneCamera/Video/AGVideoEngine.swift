import Foundation
import AVFoundation
import CoreMedia
import CoreImage
import CoreVideo
import Combine
import VideoToolbox
import UIKit

public enum IGVideoError: LocalizedError {
    case cannotAddVideoInput
    case cannotAddAudioInput
    case failedToStartWriter(String)

    public var errorDescription: String? {
        switch self {
        case .cannotAddVideoInput: return "Unable to add video encoder input to AVAssetWriter."
        case .cannotAddAudioInput: return "Unable to add audio encoder input to AVAssetWriter."
        case .failedToStartWriter(let msg): return "Failed to start video recording: \(msg)"
        }
    }
}

@MainActor
public final class AGVideoEngine: ObservableObject {
    @Published public private(set) var isRecording = false
    @Published public private(set) var isFinishing = false
    @Published public private(set) var recordedDurationSeconds: Double = 0.0
    @Published public private(set) var lastRecordedURL: URL? = nil
    @Published public private(set) var lastError: String? = nil

    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var targetWidth: Int = 1920
    private var targetHeight: Int = 1080
    private var targetPixelFormat: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    private var targetColorSpace: CGColorSpace? = CGColorSpace(name: CGColorSpace.itur_709)
    private var activeColorProfile: AGVideoColorProfile = .sdr
    private var startPTS: CMTime?
    private let writerQueue = DispatchQueue(label: "com.mindgrind.igcam.videowriter", qos: .userInitiated)
    /// 16-bit half-float working CIContext preserves full 10-bit HDR HLG / Apple Log / Log 2 precision during resize/conversion!
    private let ciContext = CIContext(options: [
        .workingFormat: CIFormat.RGBAh,
        .cacheIntermediates: false
    ])
    private var durationTimer: Timer?
    private var recordingStartDate: Date?
    /// Synchronizes enqueueing frames/audio vs closing submissions on stop so zero trailing samples are lost.
    private let submissionLock = NSLock()
    nonisolated(unsafe) private var acceptingNewSubmissions = false

    public init() {}

    /// Chooses native YUV 8-bit (`420f`) for SDR and true 10-bit (`x420`) for HDR HLG / Apple Log / Apple Log 2
    /// so we avoid destructive 10-bit -> 8-bit BGRA truncation!
    nonisolated public static func preferredWriterPixelFormat(for colorProfile: AGVideoColorProfile) -> OSType {
        switch colorProfile {
        case .sdr:
            return kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        case .hdrHLG, .appleLog, .appleLog2:
            return kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        }
    }

    /// Resolves output video dimensions respecting physical device orientation, including square
    /// 1:1 sensors (iPhone 17 Pro Max front Center Stage camera) where `width == height` cannot
    /// distinguish upright portrait from landscape!
    nonisolated public static func isPortraitOrientation(imageSize: CGSize, deviceOrientation: UIDeviceOrientation) -> Bool {
        if abs(imageSize.width - imageSize.height) > 4.0 {
            return imageSize.height > imageSize.width
        }
        if deviceOrientation.isLandscape {
            return false
        }
        return true
    }

    /// Resolves output video dimensions respecting device orientation so upright portrait recording
    /// does not center-crop ~68% of the frame and matches rotated `CVPixelBuffer`s for zero-copy passthrough.
    nonisolated public static func resolvedDimensions(for resolution: AGVideoResolution, portrait: Bool) -> (width: Int, height: Int) {
        portrait ? (resolution.height, resolution.width) : (resolution.width, resolution.height)
    }

    /// Returns `true` for Apple Log and Apple Log 2 so Core Image skips Rec.709 color conversion
    /// and preserves raw logarithmic code values verbatim during any resize.
    nonisolated public static func shouldBypassColorConversion(for colorProfile: AGVideoColorProfile) -> Bool {
        colorProfile == .appleLog || colorProfile == .appleLog2
    }

    /// Promotes 8-bit H.264 to 10-bit HEVC Main10 for HDR HLG / Apple Log / Apple Log 2
    /// so we never feed 10-bit `x420` buffers into an incompatible encoder configuration.
    nonisolated public static func resolvedCodec(requested: AGVideoCodec, colorProfile: AGVideoColorProfile) -> (codec: AGVideoCodec, didPromote: Bool) {
        if colorProfile != .sdr && requested == .h264 {
            return (.hevc, true)
        }
        return (requested, false)
    }

    /// Explicit `AVVideoColorPropertiesKey` tagging.
    /// For Apple Log and Apple Log 2, writer leaves nclc unset (never mis-tagging Log as Rec.709
    /// or Apple Gamut as BT.2020) so hardware `CVBuffer` attachments propagated from capture stay authoritative.
    nonisolated public static func preferredColorProperties(for colorProfile: AGVideoColorProfile) -> [String: Any]? {
        switch colorProfile {
        case .sdr, .appleLog, .appleLog2:
            return nil
        case .hdrHLG:
            return [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
            ]
        }
    }

    @discardableResult
    public func startRecording(
        resolution: AGVideoResolution,
        fps: Int,
        codec: AGVideoCodec,
        colorProfile: AGVideoColorProfile,
        portrait: Bool = false,
        externalStorageDirectory: URL? = nil
    ) throws -> Bool {
        guard !isRecording && !isFinishing else {
            lastError = isFinishing ? "Previous recording is still finalizing." : nil
            return false
        }

        let targetDir: URL
        if let ext = externalStorageDirectory, FileManager.default.isWritableFile(atPath: ext.path) {
            targetDir = ext
        } else {
            targetDir = FileManager.default.temporaryDirectory
        }
        let codecResult = Self.resolvedCodec(requested: codec, colorProfile: colorProfile)
        let effectiveCodec = codecResult.codec
        let extName = (effectiveCodec == .proRes422 || effectiveCodec == .proRes422HQ) ? "mov" : "mp4"
        let uniqueSuffix = UUID().uuidString.prefix(8)
        let outURL = targetDir.appendingPathComponent("IGCAM_VIDEO_\(Int(Date().timeIntervalSince1970))_\(uniqueSuffix).\(extName)")
        try? FileManager.default.removeItem(at: outURL)

        let fileType: AVFileType = (extName == "mov") ? .mov : .mp4
        let writer = try AVAssetWriter(outputURL: outURL, fileType: fileType)

        let avCodec: AVVideoCodecType
        switch effectiveCodec {
        case .hevc: avCodec = .hevc
        case .h264: avCodec = .h264
        case .proRes422: avCodec = .proRes422
        case .proRes422HQ: avCodec = .proRes422HQ
        }

        let dims = Self.resolvedDimensions(for: resolution, portrait: portrait)
        let w = dims.width
        let h = dims.height
        let chosenFmt = Self.preferredWriterPixelFormat(for: colorProfile)
        self.targetWidth = w
        self.targetHeight = h
        self.targetPixelFormat = chosenFmt
        self.activeColorProfile = colorProfile
        if Self.shouldBypassColorConversion(for: colorProfile) {
            self.targetColorSpace = nil
        } else if colorProfile == .hdrHLG {
            self.targetColorSpace = CGColorSpace(name: CGColorSpace.itur_2100_HLG)
        } else {
            self.targetColorSpace = CGColorSpace(name: CGColorSpace.itur_709)
        }

        var videoSettings: [String: Any] = [
            AVVideoCodecKey: avCodec,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h
        ]

        if effectiveCodec == .hevc || effectiveCodec == .h264 {
            let bitsPerPixel = resolution == .k4 ? (fps >= 60 ? 0.14 : 0.11) : 0.12
            let bitrate = Int(Double(w * h * max(24, fps)) * bitsPerPixel)
            var compression: [String: Any] = [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoAllowFrameReorderingKey: true
            ]
            // Request Main10 profile for true 10-bit HEVC HDR HLG / Apple Log / Log 2 encoding
            if effectiveCodec == .hevc && colorProfile != .sdr {
                compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String
            }
            videoSettings[AVVideoCompressionPropertiesKey] = compression
        }

        if let colorProps = Self.preferredColorProperties(for: colorProfile) {
            videoSettings[AVVideoColorPropertiesKey] = colorProps
        }

        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(vInput) else {
            throw IGVideoError.cannotAddVideoInput
        }
        writer.add(vInput)

        let aSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000
        ]
        let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
        aInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(aInput) else {
            throw IGVideoError.cannotAddAudioInput
        }
        writer.add(aInput)

        let pxAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: chosenFmt,
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h
            ]
        )

        guard writer.startWriting() else {
            let msg = writer.error?.localizedDescription ?? "Unknown AVAssetWriter error"
            lastError = msg
            throw IGVideoError.failedToStartWriter(msg)
        }

        self.assetWriter = writer
        self.videoInput = vInput
        self.audioInput = aInput
        self.adaptor = pxAdaptor
        self.startPTS = nil
        self.recordedDurationSeconds = 0.0
        self.lastError = nil
        self.recordingStartDate = Date()
        submissionLock.lock()
        self.acceptingNewSubmissions = true
        submissionLock.unlock()
        isRecording = true
        AGHaptics.detent()

        durationTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let start = self.recordingStartDate else { return }
                self.recordedDurationSeconds = Date().timeIntervalSince(start)
            }
        }
        return codecResult.didPromote
    }

    /// Appends a video frame.
    /// - Atomic enqueue barrier under `submissionLock` prevents trailing frame loss during stop.
    /// - Zero-copy passthrough when incoming `CVPixelBuffer` already matches native `420f` / `x420` 10-bit format & size!
    /// - Otherwise resizes via color-managed `CIContext` (or raw `NSNull()` bypass for Apple Log / Log 2)
    ///   and propagates source `CVBuffer` color/log attachments verbatim.
    public func appendVideoFrame(_ pixelBuffer: CVPixelBuffer, presentationTime: CMTime) {
        submissionLock.lock()
        guard acceptingNewSubmissions else {
            submissionLock.unlock()
            return
        }
        writerQueue.async { [weak self] in
            guard let self,
                  let writer = self.assetWriter,
                  let vIn = self.videoInput,
                  let adaptor = self.adaptor,
                  writer.status == .writing else { return }

            if self.startPTS == nil {
                self.startPTS = presentationTime
                writer.startSession(atSourceTime: presentationTime)
            }
            guard vIn.isReadyForMoreMediaData else { return }

            let srcW = CVPixelBufferGetWidth(pixelBuffer)
            let srcH = CVPixelBufferGetHeight(pixelBuffer)
            let srcFmt = CVPixelBufferGetPixelFormatType(pixelBuffer)

            if srcW == self.targetWidth && srcH == self.targetHeight && srcFmt == self.targetPixelFormat {
                adaptor.append(pixelBuffer, withPresentationTime: presentationTime)
                return
            }

            guard let pool = adaptor.pixelBufferPool else { return }
            var outBuf: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outBuf) == kCVReturnSuccess,
                  let dest = outBuf else { return }

            let bypassColor = Self.shouldBypassColorConversion(for: self.activeColorProfile)
            let srcCI: CIImage = bypassColor
                ? CIImage(cvPixelBuffer: pixelBuffer, options: [.colorSpace: NSNull()])
                : CIImage(cvPixelBuffer: pixelBuffer)

            let scaleX = CGFloat(self.targetWidth) / max(srcCI.extent.width, 1)
            let scaleY = CGFloat(self.targetHeight) / max(srcCI.extent.height, 1)
            let scale = max(scaleX, scaleY)
            let scaled = srcCI.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let ox = (scaled.extent.width - CGFloat(self.targetWidth)) * 0.5
            let oy = (scaled.extent.height - CGFloat(self.targetHeight)) * 0.5
            let outBounds = CGRect(x: 0, y: 0, width: self.targetWidth, height: self.targetHeight)
            let cropped = scaled
                .cropped(to: CGRect(x: ox, y: oy, width: CGFloat(self.targetWidth), height: CGFloat(self.targetHeight)))
                .transformed(by: CGAffineTransform(translationX: -ox, y: -oy))

            if bypassColor {
                // Propagate hardware color/log attachments BEFORE Core Image renders to YUV
                // (never write a hand-typed "AppleLog2" string — rely on real hardware attachments!).
                CVBufferPropagateAttachments(pixelBuffer, dest)
                if self.activeColorProfile == .appleLog,
                   CVBufferCopyAttachment(dest, kCVImageBufferLogTransferFunctionKey, nil) == nil {
                    CVBufferSetAttachment(dest, kCVImageBufferLogTransferFunctionKey, kCVImageBufferLogTransferFunction_AppleLog, .shouldPropagate)
                }
                self.ciContext.render(cropped, to: dest, bounds: outBounds, colorSpace: nil)
            } else {
                CVBufferPropagateAttachments(pixelBuffer, dest)
                let cs = self.targetColorSpace ?? CGColorSpaceCreateDeviceRGB()
                self.ciContext.render(cropped, to: dest, bounds: outBounds, colorSpace: cs)
            }
            adaptor.append(dest, withPresentationTime: presentationTime)
        }
        submissionLock.unlock()
    }

    public func appendAudioSample(_ sampleBuffer: CMSampleBuffer) {
        submissionLock.lock()
        guard acceptingNewSubmissions else {
            submissionLock.unlock()
            return
        }
        writerQueue.async { [weak self] in
            guard let self,
                  let writer = self.assetWriter,
                  let aIn = self.audioInput,
                  self.startPTS != nil,
                  writer.status == .writing,
                  aIn.isReadyForMoreMediaData else { return }
            aIn.append(sampleBuffer)
        }
        submissionLock.unlock()
    }

    /// Appends a processed `CIImage` (when user explicitly opts into live video effects/beauty)
    /// reusing the writer's own pooled buffer and propagating source color/log attachments.
    public func appendVideoCIImage(_ image: CIImage, sourceBuffer: CVPixelBuffer, presentationTime: CMTime) {
        submissionLock.lock()
        guard acceptingNewSubmissions else {
            submissionLock.unlock()
            return
        }
        writerQueue.async { [weak self] in
            guard let self,
                  let writer = self.assetWriter,
                  let vIn = self.videoInput,
                  let adaptor = self.adaptor,
                  writer.status == .writing else { return }

            if self.startPTS == nil {
                self.startPTS = presentationTime
                writer.startSession(atSourceTime: presentationTime)
            }
            guard vIn.isReadyForMoreMediaData,
                  let pool = adaptor.pixelBufferPool else { return }
            var outBuf: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outBuf) == kCVReturnSuccess,
                  let dest = outBuf else { return }

            let scaleX = CGFloat(self.targetWidth) / max(image.extent.width, 1)
            let scaleY = CGFloat(self.targetHeight) / max(image.extent.height, 1)
            let scale = max(scaleX, scaleY)
            let shifted = image.transformed(by: CGAffineTransform(translationX: -image.extent.origin.x, y: -image.extent.origin.y)
                .concatenating(CGAffineTransform(scaleX: scale, y: scale)))
            let ox = (shifted.extent.width - CGFloat(self.targetWidth)) * 0.5
            let oy = (shifted.extent.height - CGFloat(self.targetHeight)) * 0.5
            let outBounds = CGRect(x: 0, y: 0, width: self.targetWidth, height: self.targetHeight)
            let cropped = shifted
                .cropped(to: CGRect(x: ox, y: oy, width: CGFloat(self.targetWidth), height: CGFloat(self.targetHeight)))
                .transformed(by: CGAffineTransform(translationX: -ox, y: -oy))

            let bypassColor = Self.shouldBypassColorConversion(for: self.activeColorProfile)
            // Propagate hardware color/log attachments BEFORE Core Image renders to the pooled YUV buffer
            CVBufferPropagateAttachments(sourceBuffer, dest)
            self.ciContext.render(cropped, to: dest, bounds: outBounds, colorSpace: bypassColor ? nil : (self.targetColorSpace ?? CGColorSpaceCreateDeviceRGB()))
            adaptor.append(dest, withPresentationTime: presentationTime)
        }
        submissionLock.unlock()
    }

    public func stopRecording() async -> URL? {
        guard isRecording else { return nil }
        // Round-4 fix: guard `isFinishing` until writer finalization fully finishes and clears references,
        // preventing quick-restart races from overwriting writer/input state!
        isRecording = false
        isFinishing = true
        defer { isFinishing = false }
        durationTimer?.invalidate()
        durationTimer = nil
        AGHaptics.shutter()

        guard let writer = assetWriter else {
            submissionLock.lock()
            acceptingNewSubmissions = false
            submissionLock.unlock()
            return nil
        }
        let outURL = writer.outputURL

        // Atomically close new submissions AND enqueue the finish barrier under the same lock
        // so zero in-flight frame/audio callbacks can slip past the stop barrier!
        let didStartSession = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            submissionLock.lock()
            acceptingNewSubmissions = false
            writerQueue.async { [weak self] in
                guard let self else {
                    cont.resume(returning: false)
                    return
                }
                let started = (self.startPTS != nil)
                self.videoInput?.markAsFinished()
                self.audioInput?.markAsFinished()
                cont.resume(returning: started)
            }
            submissionLock.unlock()
        }

        if !didStartSession {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: outURL)
            assetWriter = nil
            videoInput = nil
            audioInput = nil
            adaptor = nil
            lastError = "No frames were recorded."
            return nil
        }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            writer.finishWriting { cont.resume() }
        }

        assetWriter = nil
        videoInput = nil
        audioInput = nil
        adaptor = nil

        if writer.status == .completed {
            lastRecordedURL = outURL
            return outURL
        } else {
            lastError = writer.error?.localizedDescription ?? "Recording failed."
            return nil
        }
    }
}
