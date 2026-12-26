import Foundation
import AVFoundation
import CoreMedia
import Combine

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
    private var startPTS: CMTime?
    private let writerQueue = DispatchQueue(label: "com.mindgrind.agiphonecamera.videowriter", qos: .userInitiated)
    private var durationTimer: Timer?
    private var recordingStartDate: Date?

    public init() {}

    public func startRecording(
        resolution: AGVideoResolution,
        fps: Int,
        codec: AGVideoCodec,
        colorProfile: AGVideoColorProfile,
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
        let outURL = targetDir.appendingPathComponent("AG_VIDEO_\(Int(Date().timeIntervalSince1970)).\(extName)")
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

        var videoSettings: [String: Any] = [
            AVVideoCodecKey: avCodec,
            AVVideoWidthKey: resolution.width,
            AVVideoHeightKey: resolution.height
        ]

        if codec == .hevc || codec == .h264 {
            // Generous high-bitrate encoding tuned for iPhone 17 Pro Max 4K fidelity
            let bitsPerPixel = resolution == .k4 ? (fps >= 60 ? 0.14 : 0.11) : 0.12
            let bitrate = Int(Double(resolution.width * resolution.height * max(24, fps)) * bitsPerPixel)
            videoSettings[AVVideoCompressionPropertiesKey] = [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoAllowFrameReorderingKey: true
            ]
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
        if writer.canAdd(vInput) { writer.add(vInput) }

        let aSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000
        ]
        let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
        aInput.expectsMediaDataInRealTime = true
        if writer.canAdd(aInput) { writer.add(aInput) }

        let pxAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: resolution.width,
                kCVPixelBufferHeightKey as String: resolution.height
            ]
        )

        self.assetWriter = writer
        self.videoInput = vInput
        self.audioInput = aInput
        self.adaptor = pxAdaptor
        self.startPTS = nil
        self.recordedDurationSeconds = 0.0
        self.lastError = nil
        self.recordingStartDate = Date()

        writer.startWriting()
        isRecording = true
        AGHaptics.detent()

        durationTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let start = self.recordingStartDate else { return }
                self.recordedDurationSeconds = Date().timeIntervalSince(start)
            }
        }
    }

    public func appendVideoFrame(_ pixelBuffer: CVPixelBuffer, presentationTime: CMTime) {
        guard isRecording else { return }
        writerQueue.async { [weak self] in
            guard let self, let writer = self.assetWriter, let vIn = self.videoInput, let adaptor = self.adaptor else { return }
            if writer.status == .writing {
                if self.startPTS == nil {
                    self.startPTS = presentationTime
                    writer.startSession(atSourceTime: presentationTime)
                }
                if vIn.isReadyForMoreMediaData {
                    adaptor.append(pixelBuffer, withPresentationTime: presentationTime)
                }
            }
        }
    }

    public func appendAudioSample(_ sampleBuffer: CMSampleBuffer) {
        guard isRecording else { return }
        writerQueue.async { [weak self] in
            guard let self, let writer = self.assetWriter, let aIn = self.audioInput, self.startPTS != nil else { return }
            if writer.status == .writing && aIn.isReadyForMoreMediaData {
                aIn.append(sampleBuffer)
            }
        }
    }

    public func stopRecording() async -> URL? {
        guard isRecording else { return nil }
        isRecording = false
        durationTimer?.invalidate()
        durationTimer = nil
        AGHaptics.shutter()

        guard let writer = assetWriter else { return nil }
        let outURL = writer.outputURL
        videoInput?.markAsFinished()
        audioInput?.markAsFinished()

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
