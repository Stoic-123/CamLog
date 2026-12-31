import Foundation
import Metal
import MetalKit
import CoreVideo
import CoreMedia
import IOSurface

/// Exact 144-byte match with `struct LogPipelineUniforms` in AppleLogShaders.metal
struct LogPipelineUniforms {
    var inputTransferMode: UInt32 = 0     // 0 = HLG, 1 = PQ, 2 = SDR BT.709, 3 = Bayer RAW
    var inputColorGamut: UInt32 = 0       // 0 = Rec.2020, 1 = Rec.709, 2 = Camera Native Matrix
    var bayerPattern: UInt32 = 0          // 0 = RGGB, 1 = BGGR, 2 = GRBG, 3 = GBRG
    var bakeLUTIntoRecording: UInt32 = 0  // 0 = Pure Apple Log, 1 = Bake active LUT

    var previewLUTMode: UInt32 = 1        // 0 = Flat Log, 1 = Built-in Rec.709, 2 = Custom .cube
    var lutIntensity: Float = 1.0
    var exposureEV: Float = 0.0
    var rawBlackLevel: Float = 528.0

    var rawWhiteLevel: Float = 16383.0
    var isFullRangeYCbCr: UInt32 = 0
    var is8BitInput: UInt32 = 0
    var reservedPad: UInt32 = 0

    var whiteBalanceGains = SIMD4<Float>(2.0, 1.0, 1.8, 1.0)

    var camToRec2020Row0 = SIMD4<Float>(1.0, 0.0, 0.0, 0.0)
    var camToRec2020Row1 = SIMD4<Float>(0.0, 1.0, 0.0, 0.0)
    var camToRec2020Row2 = SIMD4<Float>(0.0, 0.0, 1.0, 0.0)

    var lutDomainMin = SIMD4<Float>(0.0, 0.0, 0.0, 0.0)
    var lutDomainMax = SIMD4<Float>(1.0, 1.0, 1.0, 1.0)
}

/// Exact 16-byte match with `struct ViewfinderUniforms` in AppleLogShaders.metal
struct ViewfinderUniforms {
    var scale = SIMD2<Float>(1.0, 1.0)
    var rotationMode: UInt32 = 1    // Default portrait 90 deg CW for back sensor
    var showFrameGuide: UInt32 = 0  // 0 = Off, 1 = 16:9, 2 = 2.39:1
}

struct BayerRAWMetadata {
    var blackLevel: Float = 528.0
    var whiteLevel: Float = 16383.0
    var wbGains = SIMD3<Float>(1.95, 1.0, 1.65)
    var camToRec2020: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) = (
        SIMD4<Float>( 1.18, -0.14, -0.04, 0),
        SIMD4<Float>(-0.08,  1.14, -0.06, 0),
        SIMD4<Float>(-0.02, -0.15,  1.17, 0)
    )
}

final class MetalLogProcessor {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    private var textureCache: CVMetalTextureCache?

    private let ycbcrComputePSO: MTLComputePipelineState
    private let bayerComputePSO: MTLComputePipelineState
    let viewfinderRenderPSO: MTLRenderPipelineState

    private let inflightSemaphore = DispatchSemaphore(value: 3)
    private let poolLock = NSLock()

    private var outputBufferPool: CVPixelBufferPool?
    private var poolWidth: Int = 0
    private var poolHeight: Int = 0

    private(set) var latestPreviewTexture: MTLTexture?
    private var fallbackBayerTexture: MTLTexture?
    private var frameCounter: UInt64 = 0

    init?() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue(),
              let library = dev.makeDefaultLibrary() else {
            return nil
        }
        self.device = dev
        self.commandQueue = queue

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache)
        self.textureCache = cache

        do {
            guard let fnYCbCr = library.makeFunction(name: "processYCbCrToAppleLog"),
                  let fnBayer = library.makeFunction(name: "processBayerRAWToAppleLog"),
                  let fnVert  = library.makeFunction(name: "viewfinderVertex"),
                  let fnFrag  = library.makeFunction(name: "viewfinderFragment") else {
                return nil
            }
            self.ycbcrComputePSO = try dev.makeComputePipelineState(function: fnYCbCr)
            self.bayerComputePSO = try dev.makeComputePipelineState(function: fnBayer)

            let renderDesc = MTLRenderPipelineDescriptor()
            renderDesc.vertexFunction = fnVert
            renderDesc.fragmentFunction = fnFrag
            renderDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            self.viewfinderRenderPSO = try dev.makeRenderPipelineState(descriptor: renderDesc)
        } catch {
            print("MetalLogProcessor pipeline compile error: \(error)")
            return nil
        }
    }

    // MARK: - Frame Processing Entry Points

    /// Processes a 10-bit ('x420') or 8-bit ('420v'/'420f') YCbCr camera buffer into
    /// dual-path 10-bit Apple Log Rec.2020 'x420' output + LUT-monitored live preview.
    func processYCbCrFrame(
        pixelBuffer: CVPixelBuffer,
        presentationTime: CMTime,
        lutManager: CubeLUTManager,
        exposureEV: Float,
        onHistogramSample: (([Float]) -> Void)?,
        onEncodedBufferReady: @escaping (CVPixelBuffer, CMTime) -> Void
    ) {
        guard inflightSemaphore.wait(timeout: .now()) == .success else {
            return
        }
        guard let cache = textureCache else {
            inflightSemaphore.signal()
            return
        }

        let inWidth = CVPixelBufferGetWidth(pixelBuffer) & ~1
        let inHeight = CVPixelBufferGetHeight(pixelBuffer) & ~1
        guard inWidth >= 2, inHeight >= 2 else {
            inflightSemaphore.signal()
            return
        }

        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let is10Bit = (pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                       pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)
        let isFullRange = (pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                           pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)

        let lumaMTLFmt: MTLPixelFormat = is10Bit ? .r16Unorm : .r8Unorm
        let chromaMTLFmt: MTLPixelFormat = is10Bit ? .rg16Unorm : .rg8Unorm

        guard let inLumaTex = makePlaneTexture(from: pixelBuffer, cache: cache, format: lumaMTLFmt, plane: 0),
              let inChromaTex = makePlaneTexture(from: pixelBuffer, cache: cache, format: chromaMTLFmt, plane: 1),
              let (outPixelBuffer, outLumaTex, outChromaTex, previewTex) = prepareOutputs(width: inWidth, height: inHeight, cache: cache) else {
            inflightSemaphore.signal()
            return
        }

        var uniforms = buildBaseUniforms(lutManager: lutManager, exposureEV: exposureEV)
        uniforms.is8BitInput = is10Bit ? 0 : 1
        uniforms.isFullRangeYCbCr = isFullRange ? 1 : 0

        // Inspect CoreVideo color attachments to detect HLG vs PQ vs SDR BT.709 automatically
        let tf = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, nil) as? String
        if tf == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String) {
            uniforms.inputTransferMode = 0
        } else if tf == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) {
            uniforms.inputTransferMode = 1
        } else {
            uniforms.inputTransferMode = is10Bit ? 0 : 2
        }

        let primaries = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, nil) as? String
        if primaries == (kCVImageBufferColorPrimaries_ITU_R_2020 as String) || is10Bit {
            uniforms.inputColorGamut = 0
        } else {
            uniforms.inputColorGamut = 1
        }

        guard let cmdBuf = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeComputeCommandEncoder() else {
            inflightSemaphore.signal()
            return
        }

        let lutTex = lutManager.active3DTexture ?? lutManager.fallbackIdentityTexture
        encoder.setComputePipelineState(ycbcrComputePSO)
        encoder.setTexture(inLumaTex, index: 0)
        encoder.setTexture(inChromaTex, index: 1)
        encoder.setTexture(outLumaTex, index: 2)
        encoder.setTexture(outChromaTex, index: 3)
        encoder.setTexture(previewTex, index: 4)
        encoder.setTexture(lutTex, index: 5)
        encoder.setBytes(&uniforms, length: MemoryLayout<LogPipelineUniforms>.stride, index: 0)

        dispatchQuadGrid(encoder: encoder, pso: ycbcrComputePSO, width: inWidth, height: inHeight)
        encoder.endEncoding()

        frameCounter &+= 1
        let shouldComputeHist = (frameCounter % 6 == 0) && (onHistogramSample != nil)

        cmdBuf.addCompletedHandler { [weak self] _ in
            guard let self = self else { return }
            self.latestPreviewTexture = previewTex
            onEncodedBufferReady(outPixelBuffer, presentationTime)
            if shouldComputeHist {
                let bins = Self.sampleLumaHistogram(fromX420: outPixelBuffer)
                onHistogramSample?(bins)
            }
            self.inflightSemaphore.signal()
        }
        cmdBuf.commit()
    }

    /// Processes a 14-bit Bayer RAW sensor buffer ('rgg4'/'bgg4'/'grb4'/'gbr4') using
    /// 5x5 Malvar-He-Cutler demosaicing directly into Linear Rec.2020 -> 10-bit Apple Log.
    func processBayerRAWFrame(
        bayerPixelBuffer: CVPixelBuffer,
        presentationTime: CMTime,
        rawMeta: BayerRAWMetadata,
        targetMaxWidth: Int = 4032,
        lutManager: CubeLUTManager,
        exposureEV: Float,
        onHistogramSample: (([Float]) -> Void)?,
        onEncodedBufferReady: @escaping (CVPixelBuffer, CMTime) -> Void
    ) {
        guard inflightSemaphore.wait(timeout: .now()) == .success else {
            return
        }
        guard let cache = textureCache else {
            inflightSemaphore.signal()
            return
        }

        let rawW = CVPixelBufferGetWidth(bayerPixelBuffer)
        let rawH = CVPixelBufferGetHeight(bayerPixelBuffer)
        // Clamp output resolution to Hardware HEVC Main10 limits (e.g. max 4032x3024 4:3 Open Gate, even-aligned)
        let outW = min(rawW, targetMaxWidth) & ~1
        let outH = min(rawH, (targetMaxWidth * 3) / 4) & ~1

        guard outW >= 2, outH >= 2,
              let inBayerTex = makeBayerR16UintTexture(from: bayerPixelBuffer),
              let (outPixelBuffer, outLumaTex, outChromaTex, previewTex) = prepareOutputs(width: outW, height: outH, cache: cache) else {
            inflightSemaphore.signal()
            return
        }

        let fourCC = CVPixelBufferGetPixelFormatType(bayerPixelBuffer)
        var uniforms = buildBaseUniforms(lutManager: lutManager, exposureEV: exposureEV)
        uniforms.inputTransferMode = 3
        uniforms.inputColorGamut = 2
        uniforms.bayerPattern = Self.bayerPatternIndex(for: fourCC)
        uniforms.rawBlackLevel = rawMeta.blackLevel
        uniforms.rawWhiteLevel = rawMeta.whiteLevel
        uniforms.whiteBalanceGains = SIMD4<Float>(rawMeta.wbGains.x, rawMeta.wbGains.y, rawMeta.wbGains.z, 1.0)
        uniforms.camToRec2020Row0 = rawMeta.camToRec2020.0
        uniforms.camToRec2020Row1 = rawMeta.camToRec2020.1
        uniforms.camToRec2020Row2 = rawMeta.camToRec2020.2

        guard let cmdBuf = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeComputeCommandEncoder() else {
            inflightSemaphore.signal()
            return
        }

        let lutTex = lutManager.active3DTexture ?? lutManager.fallbackIdentityTexture
        encoder.setComputePipelineState(bayerComputePSO)
        encoder.setTexture(inBayerTex, index: 0)
        encoder.setTexture(outLumaTex, index: 1)
        encoder.setTexture(outChromaTex, index: 2)
        encoder.setTexture(previewTex, index: 3)
        encoder.setTexture(lutTex, index: 4)
        encoder.setBytes(&uniforms, length: MemoryLayout<LogPipelineUniforms>.stride, index: 0)

        dispatchQuadGrid(encoder: encoder, pso: bayerComputePSO, width: outW, height: outH)
        encoder.endEncoding()

        frameCounter &+= 1
        let shouldComputeHist = (frameCounter % 4 == 0) && (onHistogramSample != nil)

        cmdBuf.addCompletedHandler { [weak self] _ in
            guard let self = self else { return }
            self.latestPreviewTexture = previewTex
            onEncodedBufferReady(outPixelBuffer, presentationTime)
            if shouldComputeHist {
                let bins = Self.sampleLumaHistogram(fromX420: outPixelBuffer)
                onHistogramSample?(bins)
            }
            self.inflightSemaphore.signal()
        }
        cmdBuf.commit()
    }

    // MARK: - Helpers

    private func buildBaseUniforms(lutManager: CubeLUTManager, exposureEV: Float) -> LogPipelineUniforms {
        var u = LogPipelineUniforms()
        u.previewLUTMode = lutManager.mode.rawValue
        u.lutIntensity = lutManager.intensity
        u.bakeLUTIntoRecording = lutManager.bakeIntoRecording ? 1 : 0
        u.exposureEV = exposureEV
        u.lutDomainMin = lutManager.activeDomainMin
        u.lutDomainMax = lutManager.activeDomainMax
        return u
    }

    private func dispatchQuadGrid(encoder: MTLComputeCommandEncoder, pso: MTLComputePipelineState, width: Int, height: Int) {
        let quadW = (width + 1) / 2
        let quadH = (height + 1) / 2
        let w = max(min(16, pso.threadExecutionWidth), 1)
        let h = max(min(16, pso.maxTotalThreadsPerThreadgroup / w), 1)
        let threadsPerGroup = MTLSize(width: w, height: h, depth: 1)
        let threadgroups = MTLSize(
            width: (quadW + w - 1) / w,
            height: (quadH + h - 1) / h,
            depth: 1
        )
        encoder.dispatchThreadgroups(threadgroups, threadsPerThreadgroup: threadsPerGroup)
    }

    private func makePlaneTexture(
        from pixelBuffer: CVPixelBuffer,
        cache: CVMetalTextureCache,
        format: MTLPixelFormat,
        plane: Int
    ) -> MTLTexture? {
        let w = CVPixelBufferGetWidthOfPlane(pixelBuffer, plane)
        let h = CVPixelBufferGetHeightOfPlane(pixelBuffer, plane)
        var cvTex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            pixelBuffer,
            nil,
            format,
            w,
            h,
            plane,
            &cvTex
        )
        guard status == kCVReturnSuccess, let unwrapped = cvTex else {
            return nil
        }
        return CVMetalTextureGetTexture(unwrapped)
    }

    private func makeBayerR16UintTexture(from pixelBuffer: CVPixelBuffer) -> MTLTexture? {
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)

        // Path 1: Zero-copy IOSurface bind as .r16Uint
        if let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .r16Uint,
                width: w,
                height: h,
                mipmapped: false
            )
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            if let tex = device.makeTexture(descriptor: desc, iosurface: surface, plane: 0) {
                return tex
            }
        }

        // Path 2: Guaranteed fallback copy into reusable .r16Uint MTLTexture
        if fallbackBayerTexture == nil || fallbackBayerTexture?.width != w || fallbackBayerTexture?.height != h {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .r16Uint,
                width: w,
                height: h,
                mipmapped: false
            )
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            fallbackBayerTexture = device.makeTexture(descriptor: desc)
        }

        guard let tex = fallbackBayerTexture else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
            let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
            tex.replace(
                region: MTLRegionMake2D(0, 0, w, h),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: bpr
            )
            return tex
        }
        return nil
    }

    private func prepareOutputs(
        width: Int,
        height: Int,
        cache: CVMetalTextureCache
    ) -> (CVPixelBuffer, MTLTexture, MTLTexture, MTLTexture)? {
        poolLock.lock()
        if outputBufferPool == nil || poolWidth != width || poolHeight != height {
            outputBufferPool = Self.create10BitX420Pool(width: width, height: height)
            poolWidth = width
            poolHeight = height

            let prevDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float,
                width: width,
                height: height,
                mipmapped: false
            )
            prevDesc.usage = [.shaderWrite, .shaderRead]
            prevDesc.storageMode = .private
            latestPreviewTexture = device.makeTexture(descriptor: prevDesc)
        }
        let pool = outputBufferPool
        let prevTex = latestPreviewTexture
        poolLock.unlock()

        guard let activePool = pool, let previewTexture = prevTex else { return nil }

        var outPB: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, activePool, &outPB) == kCVReturnSuccess,
              let pixelBuffer = outPB else {
            return nil
        }

        // Tag output pixel buffer with ITU-R BT.2020 attachments
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)

        guard let outLuma = makePlaneTexture(from: pixelBuffer, cache: cache, format: .r16Unorm, plane: 0),
              let outChroma = makePlaneTexture(from: pixelBuffer, cache: cache, format: .rg16Unorm, plane: 1) else {
            return nil
        }
        return (pixelBuffer, outLuma, outChroma, previewTexture)
    }

    private static func create10BitX420Pool(width: Int, height: Int) -> CVPixelBufferPool? {
        let poolAttrs: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: 6
        ]
        let bufferAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, bufferAttrs as CFDictionary, &pool)
        return pool
    }

    private static func bayerPatternIndex(for fourCC: OSType) -> UInt32 {
        switch fourCC {
        case kCVPixelFormatType_14Bayer_RGGB: return 0
        case kCVPixelFormatType_14Bayer_BGGR: return 1
        case kCVPixelFormatType_14Bayer_GRBG: return 2
        case kCVPixelFormatType_14Bayer_GBRG: return 3
        default: return 0
        }
    }

    /// Lightweight sparse luma histogram sampler (64 bins across 10-bit Apple Log code range)
    private static func sampleLumaHistogram(fromX420 pb: CVPixelBuffer) -> [Float] {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else {
            return Array(repeating: 0, count: 64)
        }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0)
        let h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let strideU16 = CVPixelBufferGetBytesPerRowOfPlane(pb, 0) / 2
        let ptr = base.assumingMemoryBound(to: UInt16.self)

        var counts = [Int](repeating: 0, count: 64)
        let stepX = max(w / 64, 4)
        let stepY = max(h / 48, 4)
        var total = 0

        var y = 0
        while y < h {
            let row = ptr.advanced(by: y * strideU16)
            var x = 0
            while x < w {
                let val10 = Int(row[x] >> 6) // 0..1023
                let norm = max(0, min(63, ((val10 - 64) * 63) / 876))
                counts[norm] &+= 1
                total &+= 1
                x += stepX
            }
            y += stepY
        }

        let maxBin = Float(max(counts.max() ?? 1, 1))
        return counts.map { Float($0) / maxBin }
    }
}
