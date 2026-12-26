import Foundation
import AVFoundation
import CoreMedia
import CoreImage
import CoreVideo
import Combine
import VideoToolbox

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
    private var startPTS: CMTime?
    private let writerQueue = DispatchQueue(label: "com.mindgrind.igcam.videowriter", qos: .userInitiated)
    /// 16-bit half-float working CIContext preserves full 10-bit HDR HLG / Apple Log / Log 2 precision during resize/conversion!
    private let ciContext = CIContext(options: [
        .workingFormat: CIFormat.RGBAh,
        .cacheIntermediates: false
    ])
    private var durationTimer: Timer?
    private var recordingStartDate: Date?
    /// Blocks only *new* submissions after `stopRecording()` begins — already-queued frames ALWAYS drain cleanly!
    nonisolated(unsafe) private var acceptingNewSubmissions = false

    public init() {}

    /// Chooses native YUV 8-bit (`420f`) for SDR and true 10-bit (`x420`) for HDR HLG / Apple Log / Apple Log 2
    /// so we avoid destructive 10-bit -> 8-bit BGRA truncation!
    public static func preferredWriterPixelFormat(for colorProfile: AGVideoColorProfile) -> OSType {
        switch colorProfile {
        case .sdr:
            return kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        case .hdrHLG, .appleLog, .appleLog2:
            return kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        }
    }

    /// Resolves output video dimensions respecting device orientation so upright portrait recording
    /// does not center-crop ~68% of the frame and matches rotated `CVPixelBuffer`s for zero-copy passthrough.
    public static func resolvedDimensions(for resolution: AGVideoResolution, portrait: Bool) -> (width: Int, height: Int) {
        portrait ? (resolution.height, resolution.width) : (resolution.width, resolution.height)
    }

    public func startRecording(
        resolution: AGVideoResolution,
        fps: Int,
        codec: AGVideoCodec,
        colorProfile: AGVideoColorProfile,
        portrait: Bool = false,
        externalStorageDirectory: URL? = nil
    ) throws {
        guard !isRecording else { return }

        let targetDir: URL
        if let ext = externalStorageDirectory, FileManager.default.isWritableFile(atPath: ext.path) {
            targetDir = ext
        } else {
            targetDir = FileManager.default.temporaryDirectory
        }
        let extName = (codec == .proRes422 || codec == .proRes422HQ) ? "mov" : "mp4"
        let outURL = targetDir.appendingPathComponent("IGCAM_VIDEO_\(Int(Date().timeIntervalSince1970)).\(extName)")
        try? FileManager.default.removeItem(at: outURL)

        let fileType: AVFileType = (extName == "mov") ? .mov : .mp4
        let writer = try AVAssetWriter(outputURL: outURL, fileType: fileType)

        let avCodec: AVVideoCodecType
        switch codec {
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
        self.targetColorSpace = (colorProfile == .hdrHLG)
            ? CGColorSpace(name: CGColorSpace.itur_2100_HLG)
            : CGColorSpace(name: CGColorSpace.itur_709)

        var videoSettings: [String: Any] = [
            AVVideoCodecKey: avCodec,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h
        ]

        if codec == .hevc || codec == .h264 {
            let bitsPerPixel = resolution == .k4 ? (fps >= 60 ? 0.14 : 0.11) : 0.12
            let bitrate = Int(Double(w * h * max(24, fps)) * bitsPerPixel)
            var compression: [String: Any] = [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoAllowFrameReorderingKey: true
            ]
            // Request Main10 profile for true 10-bit HEVC HDR HLG / Apple Log / Log 2 encoding
            if codec == .hevc && colorProfile != .sdr {
                compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String
            }
            videoSettings[AVVideoCompressionPropertiesKey] = compression
        }

        if colorProfile == .hdrHLG {
            videoSettings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
            ]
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
        self.acceptingNewSubmissions = true
        isRecording = true
        AGHaptics.detent()

        durationTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let start = self.recordingStartDate else { return }
                self.recordedDurationSeconds = Date().timeIntervalSince(start)
            }
        }
    }

    /// Appends a video frame.
    /// - Zero-copy passthrough when incoming `CVPixelBuffer` already matches native `420f` / `x420` 10-bit format & size!
    /// - Otherwise converts/resizes via 16-bit half-float `CIContext` into the pooled `x420` / `420f` buffer.
    public func appendVideoFrame(_ pixelBuffer: CVPixelBuffer, presentationTime: CMTime) {
        // Bug #3 fix: check `acceptingNewSubmissions` ONLY at enqueue time, never inside the queued closure,
        // so every already-queued frame drains completely when Stop is tapped!
        guard acceptingNewSubmissions else { return }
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

            let srcCI = CIImage(cvPixelBuffer: pixelBuffer)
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
            let cs = self.targetColorSpace ?? CGColorSpaceCreateDeviceRGB()
            self.ciContext.render(cropped, to: dest, bounds: outBounds, colorSpace: cs)
            adaptor.append(dest, withPresentationTime: presentationTime)
        }
    }

    public func appendAudioSample(_ sampleBuffer: CMSampleBuffer) {
        guard acceptingNewSubmissions else { return }
        writerQueue.async { [weak self] in
            guard let self,
                  let writer = self.assetWriter,
                  let aIn = self.audioInput,
                  self.startPTS != nil,
                  writer.status == .writing,
                  aIn.isReadyForMoreMediaData else { return }
            aIn.append(sampleBuffer)
        }
    }

    public func stopRecording() async -> URL? {
        guard isRecording else { return nil }
        // Block only NEW enqueues; all frames already queued on `writerQueue` finish writing cleanly!
        acceptingNewSubmissions = false
        isRecording = false
        durationTimer?.invalidate()
        durationTimer = nil
        AGHaptics.shutter()

        guard let writer = assetWriter else { return nil }
        let outURL = writer.outputURL

        let didStartSession = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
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
