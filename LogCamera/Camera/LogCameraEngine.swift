import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import UIKit
import Combine

enum CaptureEngineMode: String, CaseIterable, Identifiable {
    case openGate10Bit   = "Open Gate 4:3 (10-bit)"
    case trueRAWOpenGate = "True RAW 4:3 (Zero-ISP)"
    case cinema4K10Bit   = "Cinema 4K 16:9 (60fps)"

    var id: String { rawValue }

    var shortBadge: String {
        switch self {
        case .openGate10Bit:   return "OPEN GATE 4:3"
        case .trueRAWOpenGate: return "TRUE RAW 14-BIT"
        case .cinema4K10Bit:   return "4K 16:9 LOG"
        }
    }

    var subtitle: String {
        switch self {
        case .openGate10Bit:
            return "Full 4:3 uncropped sensor • 10-bit HDR → Linear Rec.2020 → Apple Log"
        case .trueRAWOpenGate:
            return "14-bit Bayer RAW mosaic • 5×5 Metal GPU Debayer • Zero Apple ISP sharpening"
        case .cinema4K10Bit:
            return "16:9 3840×2160 up to 60fps • Smooth 10-bit Rec.2020 Apple Log"
        }
    }
}

enum CameraLensChoice: String, CaseIterable, Identifiable {
    case ultraWide = "0.5×"
    case mainWide  = "1×"
    case tele      = "2×"
    case front     = "Front"

    var id: String { rawValue }
}

enum FrameGuideOption: UInt32, CaseIterable, Identifiable {
    case none = 0
    case widescreen16x9 = 1
    case anamorphic239 = 2

    var id: UInt32 { rawValue }

    var label: String {
        switch self {
        case .none: return "Guide Off"
        case .widescreen16x9: return "16:9 Guide"
        case .anamorphic239: return "2.39:1 Scope"
        }
    }
}

final class LogCameraEngine: NSObject, ObservableObject {
    // MARK: - Published UI State
    @Published var engineMode: CaptureEngineMode = .openGate10Bit
    @Published var selectedLens: CameraLensChoice = .mainWide
    @Published var availableLenses: [CameraLensChoice] = [.ultraWide, .mainWide, .front]
    @Published var targetFPS: Double = 24.0
    @Published var codecOption: RecordingCodecOption = .hevc10Bit200
    @Published var frameGuide: FrameGuideOption = .none

    // Exposure / Manual Cinema Controls
    @Published var exposureEV: Float = 0.0
    @Published var isManualExposure: Bool = false
    @Published var lock180DegreeShutter: Bool = true
    @Published var manualISO: Float = 100.0
    @Published var minISO: Float = 32.0
    @Published var maxISO: Float = 3200.0

    @Published var isManualFocus: Bool = false
    @Published var manualLensPosition: Float = 0.5 // 0.0 near .. 1.0 infinity
    @Published var isAEAFLocked: Bool = false
    @Published var isAdjustingFocus: Bool = false

    @Published var isWhiteBalanceLocked: Bool = false
    @Published var whiteBalanceKelvin: Float = 5600.0

    // Live Telemetry
    @Published var isSessionRunning: Bool = false
    @Published var isRecording: Bool = false
    @Published var recordingDuration: TimeInterval = 0
    @Published var recordedBytes: Int64 = 0
    @Published var activeResolutionBadge: String = "Initializing…"
    @Published var measuredFPS: Double = 0.0
    @Published var thermalStateLabel: String = "Nominal"
    @Published var histogramBins: [Float] = Array(repeating: 0, count: 64)
    @Published var statusBanner: String?
    @Published var lastRecordedURL: URL?

    // Core Subsystems
    let lutManager: CubeLUTManager
    let metalProcessor: MetalLogProcessor?
    let recorder = LogVideoRecorder()

    private let captureSession = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.logcamera.session", qos: .userInitiated)
    private let videoDataQueue = DispatchQueue(label: "com.logcamera.videodata", qos: .userInteractive)
    private let audioDataQueue = DispatchQueue(label: "com.logcamera.audiodata", qos: .userInitiated)

    private var activeVideoDevice: AVCaptureDevice?
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private let videoDataOutput = AVCaptureVideoDataOutput()
    private let audioDataOutput = AVCaptureAudioDataOutput()
    private let photoOutput = AVCapturePhotoOutput()

    // True RAW 14-bit Bayer Burst Pipeline State
    private var activeBayerRAWFormat: OSType = 0
    private var isNativeBayerVideoStreamActive: Bool = false
    private var rawBurstTimer: DispatchSourceTimer?
    private var inflightRAWCaptures: Int = 0
    private let rawCaptureLock = NSLock()
    private var cachedRAWMetadata = BayerRAWMetadata()

    // Active dimensions for AssetWriter
    private var activeOutputWidth: Int = 3840
    private var activeOutputHeight: Int = 2160
    private var lastFrameTimestamp: CFTimeInterval = 0
    private var smoothedFPS: Double = 24.0
    private var focusAdjustingObservation: NSKeyValueObservation?
    private var subjectAreaObserver: NSObjectProtocol?

    override init() {
        let processor = MetalLogProcessor()
        self.metalProcessor = processor
        self.lutManager = CubeLUTManager(device: processor?.device)
        super.init()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleThermalStateChange),
            name: ProcessInfo.thermalStateDidChangeNotification,
            object: nil
        )
        updateThermalLabel()
    }

    deinit {
        stopRAWBurstTimer()
        focusAdjustingObservation?.invalidate()
        if let obs = subjectAreaObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Permissions & Lifecycle

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            guard let self = self else { return }
            if !granted {
                DispatchQueue.main.async {
                    self.statusBanner = "Camera permission denied. Enable Camera access in Settings."
                }
                return
            }
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                self.sessionQueue.async {
                    self.discoverAvailableLenses()
                    self.configureSessionLocked()
                    if !self.captureSession.isRunning {
                        self.captureSession.startRunning()
                    }
                    DispatchQueue.main.async {
                        self.isSessionRunning = self.captureSession.isRunning
                    }
                }
            }
        }
    }

    func stop() {
        if isRecording {
            stopRecording()
        }
        stopRAWBurstTimer()
        sessionQueue.async {
            if self.captureSession.isRunning {
                self.captureSession.stopRunning()
            }
            DispatchQueue.main.async {
                self.isSessionRunning = false
            }
        }
    }

    // MARK: - Mode / Lens / FPS Switching

    func setEngineMode(_ mode: CaptureEngineMode) {
        guard !isRecording else { return }
        engineMode = mode
        if mode == .trueRAWOpenGate && targetFPS > 24.0 {
            targetFPS = 24.0
        } else if mode == .openGate10Bit && targetFPS > 30.0 {
            targetFPS = 30.0
        }
        reconfigurePipeline()
    }

    func setLens(_ lens: CameraLensChoice) {
        guard !isRecording else { return }
        selectedLens = lens
        reconfigurePipeline()
    }

    func setTargetFPS(_ fps: Double) {
        guard !isRecording else { return }
        if engineMode == .trueRAWOpenGate && fps > 30.0 {
            targetFPS = 24.0
        } else if engineMode == .openGate10Bit && fps > 30.0 {
            targetFPS = 30.0
        } else {
            targetFPS = fps
        }
        reconfigurePipeline()
    }

    private func reconfigurePipeline() {
        sessionQueue.async {
            self.configureSessionLocked()
        }
    }

    // MARK: - Core AVFoundation Session & Sensor Format Selection

    private func discoverAvailableLenses() {
        var found: [CameraLensChoice] = []
        if AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back) != nil {
            found.append(.ultraWide)
        }
        if AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) != nil {
            found.append(.mainWide)
        }
        if AVCaptureDevice.default(.builtInTelephotoCamera, for: .video, position: .back) != nil {
            found.append(.tele)
        }
        if AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) != nil {
            found.append(.front)
        }
        DispatchQueue.main.async {
            self.availableLenses = found
        }
    }

    private func resolveCaptureDevice(for choice: CameraLensChoice) -> AVCaptureDevice? {
        switch choice {
        case .ultraWide:
            return AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        case .mainWide:
            return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        case .tele:
            return AVCaptureDevice.default(.builtInTelephotoCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        case .front:
            return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        }
    }

    private func configureSessionLocked() {
        stopRAWBurstTimer()

        captureSession.beginConfiguration()
        captureSession.sessionPreset = .inputPriority

        // 1. Remove previous video input if changed
        if let existingInput = videoInput {
            captureSession.removeInput(existingInput)
            videoInput = nil
        }

        guard let device = resolveCaptureDevice(for: selectedLens),
              let newVideoInput = try? AVCaptureDeviceInput(device: device),
              captureSession.canAddInput(newVideoInput) else {
            captureSession.commitConfiguration()
            DispatchQueue.main.async {
                self.statusBanner = "Could not initialize camera sensor input."
            }
            return
        }

        captureSession.addInput(newVideoInput)
        self.videoInput = newVideoInput
        self.activeVideoDevice = device
        observeDeviceFocusAndSubjectArea(for: device)

        // 2. Attach microphone audio input once
        if audioInput == nil,
           let mic = AVCaptureDevice.default(for: .audio),
           let newAudioInput = try? AVCaptureDeviceInput(device: mic),
           captureSession.canAddInput(newAudioInput) {
            captureSession.addInput(newAudioInput)
            self.audioInput = newAudioInput
        }

        // 3. Attach Video & Audio Data Outputs
        if !captureSession.outputs.contains(videoDataOutput) && captureSession.canAddOutput(videoDataOutput) {
            videoDataOutput.alwaysDiscardsLateVideoFrames = true
            videoDataOutput.setSampleBufferDelegate(self, queue: videoDataQueue)
            captureSession.addOutput(videoDataOutput)
        }

        if !captureSession.outputs.contains(audioDataOutput) && captureSession.canAddOutput(audioDataOutput) {
            audioDataOutput.setSampleBufferDelegate(self, queue: audioDataQueue)
            captureSession.addOutput(audioDataOutput)
        }

        // 4. Attach PhotoOutput when True RAW 14-bit Open Gate mode is selected
        if engineMode == .trueRAWOpenGate {
            if !captureSession.outputs.contains(photoOutput) && captureSession.canAddOutput(photoOutput) {
                captureSession.addOutput(photoOutput)
            }
        } else if captureSession.outputs.contains(photoOutput) {
            captureSession.removeOutput(photoOutput)
        }

        // 5. Choose optimal native sensor format for the chosen Dual-Engine Mode
        let chosen = Self.selectBestFormat(for: device, mode: engineMode, desiredFPS: targetFPS)

        do {
            try device.lockForConfiguration()
            if let format = chosen {
                device.activeFormat = format

                // Enable 10-bit BT.2020 HDR sensor readout whenever supported so our Metal shader
                // receives full 10-bit linearizable dynamic range before Apple Log encoding.
                if engineMode != .trueRAWOpenGate {
                    device.automaticallyAdjustsVideoHDREnabled = false
                    if format.isVideoHDRSupported {
                        device.isVideoHDREnabled = true
                    }
                }

                // Clamp & lock exact frame rate safely within hardware supported range
                let clampedFPS = Self.clampFPS(targetFPS, for: format)
                let frameDuration = CMTime(value: 1000, timescale: CMTimeScale(clampedFPS * 1000.0))
                device.activeVideoMinFrameDuration = frameDuration
                device.activeVideoMaxFrameDuration = frameDuration

                if device.isLowLightBoostSupported {
                    device.automaticallyEnablesLowLightBoostWhenAvailable = false
                }
            }
            device.unlockForConfiguration()
        } catch {
            print("Format lock error: \(error)")
        }

        // 6. Configure VideoDataOutput pixel format (10-bit 'x420' preferred, or native Bayer if exposed)
        configureVideoOutputPixelFormat(for: device)

        // 7. Disable video stabilization in Open Gate 4:3 modes so 0% of the sensor is cropped!
        if let connection = videoDataOutput.connection(with: .video) {
            if connection.isVideoStabilizationSupported {
                connection.preferredVideoStabilizationMode = (engineMode == .cinema4K10Bit) ? .standard : .off
            }
        }

        // 8. Configure 14-bit Bayer RAW capability if in True RAW Open Gate mode
        activeBayerRAWFormat = 0
        if engineMode == .trueRAWOpenGate && !isNativeBayerVideoStreamActive {
            let bayerFormats = photoOutput.availableRawPhotoPixelFormatTypes.filter {
                AVCapturePhotoOutput.isBayerRAWPixelFormat($0)
            }
            if let firstBayer = bayerFormats.first {
                activeBayerRAWFormat = firstBayer
                photoOutput.maxPhotoQualityPrioritization = .speed
                if photoOutput.isZeroShutterLagSupported {
                    photoOutput.isZeroShutterLagEnabled = true
                }
                if photoOutput.isResponsiveCaptureSupported {
                    photoOutput.isResponsiveCaptureEnabled = true
                }
                if photoOutput.isFastCapturePrioritizationSupported {
                    photoOutput.isFastCapturePrioritizationEnabled = true
                }
            }
        }

        captureSession.commitConfiguration()

        // Apply active cinema exposure / shutter / WB settings & publish telemetry
        applyExposureSettingsLocked(on: device)
        publishActiveFormatInfo(for: device)
    }

    private func configureVideoOutputPixelFormat(for device: AVCaptureDevice) {
        let supported = videoDataOutput.availableVideoPixelFormatTypes
        isNativeBayerVideoStreamActive = false

        // Check if hardware exposes 14-bit Bayer directly over AVCaptureVideoDataOutput
        if engineMode == .trueRAWOpenGate {
            let bayerTypes: [OSType] = [
                kCVPixelFormatType_14Bayer_RGGB,
                kCVPixelFormatType_14Bayer_BGGR,
                kCVPixelFormatType_14Bayer_GRBG,
                kCVPixelFormatType_14Bayer_GBRG
            ]
            if let nativeBayer = bayerTypes.first(where: { supported.contains($0) }) {
                videoDataOutput.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: Int(nativeBayer),
                    kCVPixelBufferMetalCompatibilityKey as String: true
                ]
                isNativeBayerVideoStreamActive = true
                return
            }
        }

        // Prefer 10-bit Bi-Planar 'x420' -> fallback to 8-bit '420v'
        if supported.contains(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange) {
            videoDataOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange),
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
        } else {
            videoDataOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
        }
    }

    private func publishActiveFormatInfo(for device: AVCaptureDevice) {
        let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let w = min(Int(dims.width), 4032) & ~1
        let h = (engineMode == .cinema4K10Bit)
            ? (min(Int(dims.height), 2160) & ~1)
            : (min(Int(dims.height), 3024) & ~1)

        self.activeOutputWidth = max(w, 1280)
        self.activeOutputHeight = max(h, 720)

        let subType = CMFormatDescriptionGetMediaSubType(device.activeFormat.formatDescription)
        let is10Bit = (subType == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                       subType == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange ||
                       device.activeFormat.isVideoHDRSupported)

        let ratioTag = (abs(Double(dims.width) / Double(max(dims.height, 1)) - (4.0 / 3.0)) < 0.08) ? "4:3 OG" : "16:9"
        let depthTag: String
        if engineMode == .trueRAWOpenGate && (isNativeBayerVideoStreamActive || activeBayerRAWFormat != 0) {
            depthTag = "14-bit RAW → 10b Log"
        } else {
            depthTag = is10Bit ? "10-bit Apple Log" : "8→10b Apple Log"
        }

        let minISOVal = device.activeFormat.minISO
        let maxISOVal = device.activeFormat.maxISO

        DispatchQueue.main.async {
            self.minISO = minISOVal
            self.maxISO = maxISOVal
            self.manualISO = min(max(self.manualISO, minISOVal), maxISOVal)
            self.activeResolutionBadge = "\(self.activeOutputWidth)×\(self.activeOutputHeight) \(ratioTag) • \(Int(self.targetFPS))p • \(depthTag)"
        }
    }

    // MARK: - Format Ranking Heuristic

    private static func selectBestFormat(
        for device: AVCaptureDevice,
        mode: CaptureEngineMode,
        desiredFPS: Double
    ) -> AVCaptureDevice.Format? {
        let formats = device.formats

        let wantFourThree = (mode == .openGate10Bit || mode == .trueRAWOpenGate)

        var bestFormat: AVCaptureDevice.Format?
        var bestScore: Double = -1e9

        for fmt in formats {
            let desc = fmt.formatDescription
            let dims = CMVideoFormatDescriptionGetDimensions(desc)
            let w = Int(dims.width)
            let h = Int(dims.height)
            guard w >= 1280 && h >= 720 else { continue }

            let maxSupportedFPS = fmt.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 0
            if maxSupportedFPS + 0.5 < desiredFPS {
                continue
            }

            let aspect = Double(w) / Double(h)
            let is4x3 = abs(aspect - (4.0 / 3.0)) < 0.06
            let is16x9 = abs(aspect - (16.0 / 9.0)) < 0.06

            let subType = CMFormatDescriptionGetMediaSubType(desc)
            let is10BitX420 = (subType == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                               subType == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)

            var score: Double = 0

            if wantFourThree {
                if is4x3 { score += 50_000 }
                // Cap video stream dimension preference around 4032x3024 for hardware HEVC Main10 compatibility
                if w <= 4032 {
                    score += Double(w * h) / 1000.0
                } else {
                    score += 8_000
                }
            } else {
                if is16x9 { score += 50_000 }
                if w == 3840 && h == 2160 { score += 25_000 }
                else if w <= 4096 { score += Double(w * h) / 1000.0 }
            }

            if is10BitX420 { score += 30_000 }
            if fmt.isVideoHDRSupported { score += 15_000 }

            if mode == .trueRAWOpenGate {
                // In True RAW mode via AVCapturePhotoOutput, prefer formats that support highest RAW photo dimensions
                let supportsHighRAW = !fmt.supportedMaxPhotoDimensions.isEmpty
                if supportsHighRAW { score += 12_000 }
            }

            if score > bestScore {
                bestScore = score
                bestFormat = fmt
            }
        }

        return bestFormat ?? formats.last
    }

    private static func clampFPS(_ desired: Double, for format: AVCaptureDevice.Format) -> Double {
        guard let range = format.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) else {
            return 24.0
        }
        return min(max(desired, range.minFrameRate), range.maxFrameRate)
    }

    // MARK: - Manual Cinema Controls (ISO, 180° Shutter, WB Kelvin, Focus)

    func updateExposureControls() {
        sessionQueue.async {
            guard let device = self.activeVideoDevice else { return }
            self.applyExposureSettingsLocked(on: device)
        }
    }

    private func applyExposureSettingsLocked(on device: AVCaptureDevice) {
        do {
            try device.lockForConfiguration()
            if isManualExposure && device.isExposureModeSupported(.custom) {
                let shutterSeconds = lock180DegreeShutter ? (1.0 / (2.0 * max(targetFPS, 1.0))) : (1.0 / max(targetFPS, 1.0))
                var duration = CMTimeMakeWithSeconds(shutterSeconds, preferredTimescale: 1_000_000)
                let minD = device.activeFormat.minExposureDuration
                let maxD = device.activeFormat.maxExposureDuration
                if CMTimeCompare(duration, minD) < 0 { duration = minD }
                if CMTimeCompare(duration, maxD) > 0 { duration = maxD }

                let clampedISO = min(max(manualISO, device.activeFormat.minISO), device.activeFormat.maxISO)
                device.setExposureModeCustom(duration: duration, iso: clampedISO, completionHandler: nil)
            } else if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            device.unlockForConfiguration()
        } catch {
            print("Exposure control error: \(error)")
        }
    }

    func updateFocusControls() {
        sessionQueue.async {
            guard let device = self.activeVideoDevice else { return }
            do {
                try device.lockForConfiguration()
                if self.isManualFocus && device.isLockingFocusWithCustomLensPositionSupported {
                    let pos = min(max(self.manualLensPosition, 0.0), 1.0)
                    device.isSubjectAreaChangeMonitoringEnabled = false
                    device.setFocusModeLocked(lensPosition: pos, completionHandler: nil)
                    DispatchQueue.main.async { self.isAEAFLocked = false }
                } else {
                    if device.isFocusPointOfInterestSupported {
                        device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5)
                    }
                    if device.isFocusModeSupported(.continuousAutoFocus) {
                        device.focusMode = .continuousAutoFocus
                    }
                    device.isSubjectAreaChangeMonitoringEnabled = false
                    DispatchQueue.main.async { self.isAEAFLocked = false }
                }
                device.unlockForConfiguration()
            } catch {
                print("Focus control error: \(error)")
            }
        }
    }

    /// Focuses and spot-meters at an exact normalized sensor coordinate (0..1 in unrotated landscape-right sensor space).
    /// When `lockAEAF` is true (long-press), focus and exposure remain locked until the next tap.
    func focusAtNormalizedPoint(_ point: CGPoint, lockAEAF: Bool = false) {
        let clamped = CGPoint(
            x: min(max(point.x, 0.02), 0.98),
            y: min(max(point.y, 0.02), 0.98)
        )

        DispatchQueue.main.async {
            self.isManualFocus = false
            self.isAEAFLocked = lockAEAF
        }

        sessionQueue.async {
            guard let device = self.activeVideoDevice else { return }
            do {
                try device.lockForConfiguration()

                // 1. Focus at tapped sensor coordinate
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = clamped
                }
                if device.isFocusModeSupported(.autoFocus) {
                    device.focusMode = .autoFocus
                } else if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }

                // 2. Spot-meter exposure at tapped sensor coordinate (unless user is in full manual ISO/Shutter mode)
                if !self.isManualExposure {
                    if device.isExposurePointOfInterestSupported {
                        device.exposurePointOfInterest = clamped
                    }
                    if device.isExposureModeSupported(.autoExpose) {
                        device.exposureMode = .autoExpose
                    } else if device.isExposureModeSupported(.continuousAutoExposure) {
                        device.exposureMode = .continuousAutoExposure
                    }
                }

                // 3. Enable scene-change monitoring for normal tap-to-focus so reframing smoothly resumes continuous AF/AE,
                //    or disable it when AE/AF Lock is engaged so focus & exposure hold indefinitely.
                device.isSubjectAreaChangeMonitoringEnabled = !lockAEAF

                device.unlockForConfiguration()
            } catch {
                print("Tap focus error: \(error)")
            }
        }
    }

    func resetToContinuousAutoFocusAndExposure() {
        DispatchQueue.main.async {
            self.isAEAFLocked = false
            self.isManualFocus = false
        }
        sessionQueue.async {
            guard let device = self.activeVideoDevice else { return }
            do {
                try device.lockForConfiguration()
                let center = CGPoint(x: 0.5, y: 0.5)
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = center
                }
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                if !self.isManualExposure {
                    if device.isExposurePointOfInterestSupported {
                        device.exposurePointOfInterest = center
                    }
                    if device.isExposureModeSupported(.continuousAutoExposure) {
                        device.exposureMode = .continuousAutoExposure
                    }
                }
                device.isSubjectAreaChangeMonitoringEnabled = false
                device.unlockForConfiguration()
            } catch {
                print("Reset AF/AE error: \(error)")
            }
        }
    }

    private func observeDeviceFocusAndSubjectArea(for device: AVCaptureDevice) {
        focusAdjustingObservation?.invalidate()
        focusAdjustingObservation = device.observe(\.isAdjustingFocus, options: [.initial, .new]) { [weak self] dev, _ in
            let adjusting = dev.isAdjustingFocus
            DispatchQueue.main.async {
                self?.isAdjustingFocus = adjusting
            }
        }

        if let existing = subjectAreaObserver {
            NotificationCenter.default.removeObserver(existing)
        }
        subjectAreaObserver = NotificationCenter.default.addObserver(
            forName: .AVCaptureDeviceSubjectAreaDidChange,
            object: device,
            queue: nil
        ) { [weak self] _ in
            guard let self = self, !self.isAEAFLocked, !self.isManualFocus else { return }
            self.resetToContinuousAutoFocusAndExposure()
        }
    }

    func updateWhiteBalance() {
        sessionQueue.async {
            guard let device = self.activeVideoDevice else { return }
            do {
                try device.lockForConfiguration()
                if self.isWhiteBalanceLocked && device.isWhiteBalanceModeSupported(.locked) {
                    let tempAndTint = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(
                        temperature: self.whiteBalanceKelvin,
                        tint: 0.0
                    )
                    var gains = device.deviceWhiteBalanceGains(for: tempAndTint)
                    let maxG = device.maxWhiteBalanceGain
                    gains.redGain   = min(max(gains.redGain,   1.0), maxG)
                    gains.greenGain = min(max(gains.greenGain, 1.0), maxG)
                    gains.blueGain  = min(max(gains.blueGain,  1.0), maxG)
                    device.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
                } else if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                device.unlockForConfiguration()
            } catch {
                print("White balance error: \(error)")
            }
        }
    }

    // MARK: - Recording Start / Stop

    func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    func startRecording() {
        guard !isRecording else { return }

        let orientation = UIDevice.current.orientation
        let transform = Self.videoTransform(for: orientation, isFront: selectedLens == .front)

        isRecording = true
        recordingDuration = 0
        recordedBytes = 0
        statusBanner = nil

        recorder.startRecording(
            width: activeOutputWidth,
            height: activeOutputHeight,
            fps: targetFPS,
            codecOption: codecOption,
            videoTransform: transform,
            engineLabel: engineMode.rawValue
        ) { [weak self] errMsg in
            DispatchQueue.main.async {
                self?.isRecording = false
                self?.stopRAWBurstTimer()
                self?.statusBanner = errMsg
            }
        }

        if engineMode == .trueRAWOpenGate && !isNativeBayerVideoStreamActive && activeBayerRAWFormat != 0 {
            startRAWBurstTimer()
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        stopRAWBurstTimer()
        isRecording = false

        recorder.stopRecording { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let url):
                self.lastRecordedURL = url
                self.statusBanner = "Saved 10-bit Apple Log clip: \(url.lastPathComponent)"
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
                    if self.statusBanner?.contains(url.lastPathComponent) == true {
                        self.statusBanner = nil
                    }
                }
            case .failure(let err):
                self.statusBanner = "Save error: \(err.localizedDescription)"
            }
        }
    }

    // MARK: - Continuous 14-bit Bayer RAW Burst Streamer

    private func startRAWBurstTimer() {
        stopRAWBurstTimer()
        guard activeBayerRAWFormat != 0 else { return }

        let interval = 1.0 / max(min(targetFPS, 24.0), 12.0)
        let timer = DispatchSource.makeTimerSource(queue: sessionQueue)
        timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            self?.triggerSingleBayerRAWFrame()
        }
        self.rawBurstTimer = timer
        timer.resume()
    }

    private func stopRAWBurstTimer() {
        rawBurstTimer?.cancel()
        rawBurstTimer = nil
    }

    private func triggerSingleBayerRAWFrame() {
        guard isRecording, activeBayerRAWFormat != 0 else { return }

        rawCaptureLock.lock()
        if inflightRAWCaptures >= 2 {
            rawCaptureLock.unlock()
            return
        }
        inflightRAWCaptures += 1
        rawCaptureLock.unlock()

        let settings = AVCapturePhotoSettings(rawPixelFormatType: activeBayerRAWFormat)
        settings.flashMode = .off
        settings.photoQualityPrioritization = .speed
        photoOutput.capturePhoto(with: settings, delegate: self)
    }

    // MARK: - Orientation & Thermal Helpers

    private static func videoTransform(for orientation: UIDeviceOrientation, isFront: Bool) -> CGAffineTransform {
        switch orientation {
        case .landscapeLeft:
            // Device top on left -> natural home-button-right landscape
            return isFront ? CGAffineTransform(rotationAngle: .pi) : .identity
        case .landscapeRight:
            return isFront ? .identity : CGAffineTransform(rotationAngle: .pi)
        case .portraitUpsideDown:
            return CGAffineTransform(rotationAngle: -.pi / 2)
        default:
            return CGAffineTransform(rotationAngle: .pi / 2)
        }
    }

    @objc private func handleThermalStateChange() {
        updateThermalLabel()
    }

    private func updateThermalLabel() {
        let label: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal:  label = "Nominal"
        case .fair:     label = "Warm"
        case .serious:  label = "Hot"
        case .critical: label = "Critical"
        @unknown default: label = "Nominal"
        }
        DispatchQueue.main.async {
            self.thermalStateLabel = label
        }
    }

    private func updateFPSMeasurement(pts: CMTime) {
        let sec = CMTimeGetSeconds(pts)
        guard sec.isFinite else { return }
        if lastFrameTimestamp > 0 {
            let dt = sec - lastFrameTimestamp
            if dt > 0.002 && dt < 1.0 {
                let inst = 1.0 / dt
                smoothedFPS = smoothedFPS * 0.85 + inst * 0.15
                DispatchQueue.main.async {
                    self.measuredFPS = self.smoothedFPS
                }
            }
        }
        lastFrameTimestamp = sec
    }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate & Audio Delegate

extension LogCameraEngine: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        if output === audioDataOutput {
            if isRecording {
                recorder.appendAudioSampleBuffer(sampleBuffer)
            }
            return
        }

        // When recording in True RAW Photo Burst mode, photoOutput supplies the recorded 14-bit frames;
        // pause videoDataOutput recording appends so timestamps don't collide.
        let usingPhotoBurstRAW = (engineMode == .trueRAWOpenGate && !isNativeBayerVideoStreamActive && activeBayerRAWFormat != 0 && isRecording)
        if usingPhotoBurstRAW {
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let processor = metalProcessor else {
            return
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        updateFPSMeasurement(pts: pts)

        let fourCC = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let isBayerBuffer = (fourCC == kCVPixelFormatType_14Bayer_RGGB ||
                             fourCC == kCVPixelFormatType_14Bayer_BGGR ||
                             fourCC == kCVPixelFormatType_14Bayer_GRBG ||
                             fourCC == kCVPixelFormatType_14Bayer_GBRG)

        if isBayerBuffer {
            processor.processBayerRAWFrame(
                bayerPixelBuffer: pixelBuffer,
                presentationTime: pts,
                rawMeta: cachedRAWMetadata,
                targetMaxWidth: activeOutputWidth,
                lutManager: lutManager,
                exposureEV: exposureEV,
                onHistogramSample: { [weak self] bins in
                    DispatchQueue.main.async { self?.histogramBins = bins }
                },
                onEncodedBufferReady: { [weak self] encodedPB, framePTS in
                    self?.handleEncodedOutputBuffer(encodedPB, pts: framePTS)
                }
            )
        } else {
            processor.processYCbCrFrame(
                pixelBuffer: pixelBuffer,
                presentationTime: pts,
                lutManager: lutManager,
                exposureEV: exposureEV,
                onHistogramSample: { [weak self] bins in
                    DispatchQueue.main.async { self?.histogramBins = bins }
                },
                onEncodedBufferReady: { [weak self] encodedPB, framePTS in
                    self?.handleEncodedOutputBuffer(encodedPB, pts: framePTS)
                }
            )
        }
    }

    fileprivate func handleEncodedOutputBuffer(_ encodedPB: CVPixelBuffer, pts: CMTime) {
        guard isRecording else { return }
        recorder.appendVideoPixelBuffer(encodedPB, presentationTime: pts) { [weak self] elapsed, bytes in
            DispatchQueue.main.async {
                self?.recordingDuration = elapsed
                self?.recordedBytes = bytes
            }
        }
    }
}

// MARK: - AVCapturePhotoCaptureDelegate (14-bit Bayer RAW Demosaic Stream)

extension LogCameraEngine: AVCapturePhotoCaptureDelegate {
    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        rawCaptureLock.lock()
        inflightRAWCaptures = max(0, inflightRAWCaptures - 1)
        rawCaptureLock.unlock()

        guard error == nil,
              photo.isRawPhoto,
              let rawPixelBuffer = photo.pixelBuffer,
              let processor = metalProcessor else {
            return
        }

        let pts = photo.timestamp
        updateFPSMeasurement(pts: pts)

        // Parse real sensor BlackLevel, WhiteLevel & AsShotNeutral White Balance from DNG metadata
        var meta = cachedRAWMetadata
        if let dng = photo.metadata["{DNG}"] as? [String: Any] {
            if let bl = dng["BlackLevel"] as? Float {
                meta.blackLevel = bl
            } else if let blArr = dng["BlackLevel"] as? [NSNumber], let first = blArr.first {
                meta.blackLevel = first.floatValue
            }
            if let wl = dng["WhiteLevel"] as? NSNumber {
                meta.whiteLevel = wl.floatValue
            }
            if let neutral = dng["AsShotNeutral"] as? [NSNumber], neutral.count >= 3 {
                let rN = max(neutral[0].floatValue, 0.05)
                let gN = max(neutral[1].floatValue, 0.05)
                let bN = max(neutral[2].floatValue, 0.05)
                meta.wbGains = SIMD3<Float>(gN / rN, 1.0, gN / bN)
            }
        }
        self.cachedRAWMetadata = meta

        processor.processBayerRAWFrame(
            bayerPixelBuffer: rawPixelBuffer,
            presentationTime: pts,
            rawMeta: meta,
            targetMaxWidth: activeOutputWidth,
            lutManager: lutManager,
            exposureEV: exposureEV,
            onHistogramSample: { [weak self] bins in
                DispatchQueue.main.async { self?.histogramBins = bins }
            },
            onEncodedBufferReady: { [weak self] encodedPB, framePTS in
                self?.handleEncodedOutputBuffer(encodedPB, pts: framePTS)
            }
        )
    }
}
