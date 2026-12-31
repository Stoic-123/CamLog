import Foundation
import AVFoundation
import VideoToolbox
import Photos

enum RecordingCodecOption: String, CaseIterable, Identifiable {
    case hevc10Bit100 = "HEVC 10-bit • 100 Mbps"
    case hevc10Bit200 = "HEVC 10-bit • 200 Mbps"
    case hevc10Bit300 = "HEVC 10-bit • 300 Mbps"
    case proRes422LT  = "ProRes 422 LT (10-bit)"
    case proRes422HQ  = "ProRes 422 HQ (10-bit)"

    var id: String { rawValue }

    var shortBadge: String {
        switch self {
        case .hevc10Bit100: return "HEVC 10b 100M"
        case .hevc10Bit200: return "HEVC 10b 200M"
        case .hevc10Bit300: return "HEVC 10b 300M"
        case .proRes422LT:  return "ProRes LT"
        case .proRes422HQ:  return "ProRes HQ"
        }
    }

    var targetBitrateBps: Int {
        switch self {
        case .hevc10Bit100: return 100_000_000
        case .hevc10Bit200: return 200_000_000
        case .hevc10Bit300: return 300_000_000
        case .proRes422LT:  return 120_000_000
        case .proRes422HQ:  return 240_000_000
        }
    }
}

final class LogVideoRecorder {
    private let writerQueue = DispatchQueue(label: "com.logcamera.assetwriter", qos: .userInitiated)

    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?

    private var isWriting = false
    private var sessionStarted = false
    private var firstFramePTS: CMTime = .invalid
    private var lastVideoPTS: CMTime = .invalid
    private(set) var currentOutputURL: URL?

    var autoSaveToPhotoLibrary: Bool = true

    static var capturesDirectoryURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Captures", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    func startRecording(
        width: Int,
        height: Int,
        fps: Double,
        codecOption: RecordingCodecOption,
        videoTransform: CGAffineTransform,
        engineLabel: String,
        onError: @escaping (String) -> Void
    ) {
        writerQueue.async { [weak self] in
            guard let self = self, !self.isWriting else { return }

            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd_HHmmss"
            let filename = "LOGCAM_\(formatter.string(from: Date())).mov"
            let outputURL = Self.capturesDirectoryURL.appendingPathComponent(filename)
            try? FileManager.default.removeItem(at: outputURL)

            do {
                let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
                writer.movieFragmentInterval = CMTime(seconds: 2.0, preferredTimescale: 600)
                writer.metadata = Self.buildQuickTimeMetadata(engineLabel: engineLabel)

                let videoSettings = Self.makeVideoOutputSettings(
                    for: writer,
                    width: width,
                    height: height,
                    fps: fps,
                    option: codecOption
                )

                let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
                vInput.expectsMediaDataInRealTime = true
                vInput.transform = videoTransform

                let sourcePixelAttrs: [String: Any] = [
                    kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange),
                    kCVPixelBufferWidthKey as String: width,
                    kCVPixelBufferHeightKey as String: height,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                    kCVPixelBufferMetalCompatibilityKey as String: true
                ]
                let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                    assetWriterInput: vInput,
                    sourcePixelBufferAttributes: sourcePixelAttrs
                )

                guard writer.canAdd(vInput) else {
                    onError("Hardware encoder rejected \(width)x\(height) 10-bit configuration.")
                    return
                }
                writer.add(vInput)

                // Stereo 48kHz High-Bitrate AAC Audio Track
                let audioSettings: [String: Any] = [
                    AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                    AVSampleRateKey: 48_000,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 256_000
                ]
                let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                aInput.expectsMediaDataInRealTime = true
                if writer.canAdd(aInput) {
                    writer.add(aInput)
                    self.audioInput = aInput
                }

                guard writer.startWriting() else {
                    onError(writer.error?.localizedDescription ?? "Failed to start AVAssetWriter.")
                    return
                }

                self.assetWriter = writer
                self.videoInput = vInput
                self.pixelBufferAdaptor = adaptor
                self.currentOutputURL = outputURL
                self.sessionStarted = false
                self.firstFramePTS = .invalid
                self.lastVideoPTS = .invalid
                self.isWriting = true
            } catch {
                onError("Recorder init failed: \(error.localizedDescription)")
            }
        }
    }

    func appendVideoPixelBuffer(
        _ pixelBuffer: CVPixelBuffer,
        presentationTime: CMTime,
        onProgress: @escaping (TimeInterval, Int64) -> Void
    ) {
        writerQueue.async { [weak self] in
            guard let self = self,
                  self.isWriting,
                  let writer = self.assetWriter,
                  writer.status == .writing,
                  let vInput = self.videoInput,
                  let adaptor = self.pixelBufferAdaptor else {
                return
            }

            if !self.sessionStarted {
                writer.startSession(atSourceTime: presentationTime)
                self.sessionStarted = true
                self.firstFramePTS = presentationTime
            }

            // Ensure strictly monotonically increasing presentation timestamps
            if self.lastVideoPTS.isValid && CMTimeCompare(presentationTime, self.lastVideoPTS) <= 0 {
                return
            }

            if vInput.isReadyForMoreMediaData {
                if adaptor.append(pixelBuffer, withPresentationTime: presentationTime) {
                    self.lastVideoPTS = presentationTime
                    let elapsed = CMTimeGetSeconds(CMTimeSubtract(presentationTime, self.firstFramePTS))
                    let bytes = (try? FileManager.default.attributesOfItem(atPath: writer.outputURL.path)[.size] as? Int64) ?? 0
                    onProgress(max(0, elapsed), bytes)
                }
            }
        }
    }

    func appendAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        writerQueue.async { [weak self] in
            guard let self = self,
                  self.isWriting,
                  self.sessionStarted,
                  let writer = self.assetWriter,
                  writer.status == .writing,
                  let aInput = self.audioInput,
                  aInput.isReadyForMoreMediaData else {
                return
            }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            if self.firstFramePTS.isValid && CMTimeCompare(pts, self.firstFramePTS) >= 0 {
                aInput.append(sampleBuffer)
            }
        }
    }

    func stopRecording(completion: @escaping (Result<URL, Error>) -> Void) {
        writerQueue.async { [weak self] in
            guard let self = self, self.isWriting, let writer = self.assetWriter else {
                return
            }
            self.isWriting = false

            guard self.sessionStarted && writer.status == .writing else {
                writer.cancelWriting()
                let err = NSError(domain: "LogVideoRecorder", code: -10, userInfo: [NSLocalizedDescriptionKey: "No video frames were captured."])
                DispatchQueue.main.async { completion(.failure(err)) }
                return
            }

            self.videoInput?.markAsFinished()
            self.audioInput?.markAsFinished()
            let outputURL = writer.outputURL
            let shouldSaveToPhotos = self.autoSaveToPhotoLibrary

            writer.finishWriting {
                if let error = writer.error {
                    DispatchQueue.main.async { completion(.failure(error)) }
                    return
                }

                if shouldSaveToPhotos {
                    Self.saveToPhotoLibrary(fileURL: outputURL)
                }
                DispatchQueue.main.async {
                    completion(.success(outputURL))
                }
            }
        }
    }

    // MARK: - 10-bit Hardware Encoder Settings & Color Tagging

    private static func makeVideoOutputSettings(
        for writer: AVAssetWriter,
        width: Int,
        height: Int,
        fps: Double,
        option: RecordingCodecOption
    ) -> [String: Any] {
        // Tag container NCLC as Rec.2020 Gamut + Matrix (standard container for Apple Log)
        let colorProps: [String: Any] = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2
        ]

        // Attempt ProRes 422 HQ / LT when requested and supported by the device's media engine
        if option == .proRes422HQ || option == .proRes422LT {
            let requestedProRes: AVVideoCodecType = (option == .proRes422HQ) ? .proRes422HQ : .proRes422LT
            let proResSettings: [String: Any] = [
                AVVideoCodecKey: requestedProRes,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoColorPropertiesKey: colorProps
            ]
            if writer.canApply(outputSettings: proResSettings, forMediaType: .video) {
                return proResSettings
            }
        }

        // Universal A19 Hardware 10-bit HEVC Main10 configuration (works on ALL base iPhones)
        let compressionProps: [String: Any] = [
            AVVideoAverageBitRateKey: option.targetBitrateBps,
            AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String,
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoAllowFrameReorderingKey: false,
            AVVideoMaxKeyFrameIntervalKey: max(Int(fps), 24)
        ]

        return [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: colorProps,
            AVVideoCompressionPropertiesKey: compressionProps
        ]
    }

    private static func buildQuickTimeMetadata(engineLabel: String) -> [AVMetadataItem] {
        let commentItem = AVMutableMetadataItem()
        commentItem.keySpace = .quickTimeMetadata
        commentItem.key = AVMetadataKey.quickTimeMetadataKeyComment.rawValue as NSString
        commentItem.value = "Apple Log (Rec.2020 10-bit) • \(engineLabel)" as NSString

        let softwareItem = AVMutableMetadataItem()
        softwareItem.keySpace = .quickTimeMetadata
        softwareItem.key = AVMetadataKey.quickTimeMetadataKeySoftware.rawValue as NSString
        softwareItem.value = "LogCam Open Gate 1.0" as NSString

        return [commentItem, softwareItem]
    }

    private static func saveToPhotoLibrary(fileURL: URL) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else { return }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
            }, completionHandler: { success, error in
                if !success, let error = error {
                    print("Photo Library save warning: \(error.localizedDescription)")
                }
            })
        }
    }
}
