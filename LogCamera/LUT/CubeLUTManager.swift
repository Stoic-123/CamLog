import Foundation
import Metal
import Combine

enum PreviewLUTMode: UInt32, CaseIterable, Identifiable {
    case flatLog = 0
    case builtInRec709 = 1
    case customCube = 2

    var id: UInt32 { rawValue }

    var shortLabel: String {
        switch self {
        case .flatLog: return "LOG OFF"
        case .builtInRec709: return "REC.709"
        case .customCube: return "3D .CUBE"
        }
    }

    var title: String {
        switch self {
        case .flatLog: return "Flat Apple Log (Unmonitored)"
        case .builtInRec709: return "Apple Log → Rec.709 Official Curve"
        case .customCube: return "Custom 3D .cube LUT"
        }
    }
}

struct CustomLUTItem: Identifiable, Equatable {
    let id: String
    let name: String
    let fileURL: URL
    let dimension: Int
}

struct ParsedCubeLUT {
    let title: String
    let dimension: Int
    let domainMin: SIMD3<Float>
    let domainMax: SIMD3<Float>
    /// RGBA16Float packed UInt16 words (length = dimension^3 * 4)
    let rgba16HalfWords: [UInt16]
}

final class CubeLUTManager: ObservableObject {
    @Published var mode: PreviewLUTMode = .builtInRec709
    @Published var intensity: Float = 1.0
    @Published var bakeIntoRecording: Bool = false
    @Published var savedLUTs: [CustomLUTItem] = []
    @Published var selectedLUT: CustomLUTItem?
    @Published var lastErrorMessage: String?

    private let device: MTLDevice?
    private(set) var active3DTexture: MTLTexture?
    private(set) var fallbackIdentityTexture: MTLTexture?
    private(set) var activeDomainMin = SIMD4<Float>(0, 0, 0, 0)
    private(set) var activeDomainMax = SIMD4<Float>(1, 1, 1, 1)

    private var lutsDirectoryURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("LUTs", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        self.device = device
        self.fallbackIdentityTexture = Self.makeIdentity3DTexture(device: device)
        self.active3DTexture = self.fallbackIdentityTexture
        seedStarterCinemaLUTIfNeeded()
        reloadSavedLUTs()
    }

    /// Generates a ready-to-use 17x17x17 Apple Log -> Warm Cinema Film Print .cube LUT on first launch
    private func seedStarterCinemaLUTIfNeeded() {
        let starterURL = lutsDirectoryURL.appendingPathComponent("AppleLog_WarmCinema2383.cube")
        guard !FileManager.default.fileExists(atPath: starterURL.path) else { return }

        let n = 17
        var lines: [String] = [
            "TITLE \"Apple Log → Warm Cinema Print\"",
            "LUT_3D_SIZE \(n)",
            "DOMAIN_MIN 0.0 0.0 0.0",
            "DOMAIN_MAX 1.0 1.0 1.0"
        ]
        lines.reserveCapacity(n * n * n + 4)

        let r0: Float = -0.05641088
        let c: Float  = 47.28711236
        let beta: Float  = 0.00964052
        let gamma: Float = 0.08550479
        let delta: Float = 0.69336945
        let pt: Float    = 0.20855534

        func decodeLog(_ p: Float) -> Float {
            if p <= 0 { return r0 }
            if p < pt { return sqrt(p / c) + r0 }
            return pow(2.0, (p - delta) / gamma) - beta
        }

        func softScurve(_ x: Float) -> Float {
            let v = min(max(x, 0), 1)
            // Smooth cinema contrast S-curve + lifted film black floor (0.015)
            let s = v * v * (3.0 - 2.0 * v)
            return 0.015 + 0.975 * (0.65 * s + 0.35 * v)
        }

        func toSRGB(_ lin: Float) -> Float {
            let v = min(max(lin, 0), 1)
            return v <= 0.0031308 ? (12.92 * v) : (1.055 * pow(v, 1.0 / 2.4) - 0.055)
        }

        for bi in 0..<n {
            for gi in 0..<n {
                for ri in 0..<n {
                    let logR = Float(ri) / Float(n - 1)
                    let logG = Float(gi) / Float(n - 1)
                    let logB = Float(bi) / Float(n - 1)

                    let lR = max(decodeLog(logR), 0)
                    let lG = max(decodeLog(logG), 0)
                    let lB = max(decodeLog(logB), 0)

                    // Rec.2020 -> Rec.709
                    var r709 =  1.660491 * lR - 0.587641 * lG - 0.072850 * lB
                    var g709 = -0.124550 * lR + 1.132900 * lG - 0.008349 * lB
                    var b709 = -0.018151 * lR - 0.100579 * lG + 1.118730 * lB

                    // Soft filmic shoulder + subtle teal-shadow / warm-highlight split tone
                    r709 = r709 / (1.0 + 0.32 * max(r709, 0)) * 1.26
                    g709 = g709 / (1.0 + 0.32 * max(g709, 0)) * 1.24
                    b709 = b709 / (1.0 + 0.34 * max(b709, 0)) * 1.21

                    let outR = softScurve(toSRGB(r709) * 1.02)
                    let outG = softScurve(toSRGB(g709))
                    let outB = softScurve(toSRGB(b709) * 0.97 + 0.012 * (1.0 - toSRGB(g709)))

                    lines.append(String(format: "%.6f %.6f %.6f", outR, outG, outB))
                }
            }
        }

        let content = lines.joined(separator: "\n")
        try? content.write(to: starterURL, atomically: true, encoding: .utf8)
    }

    func reloadSavedLUTs() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: lutsDirectoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        var items: [CustomLUTItem] = []
        for url in urls where url.pathExtension.lowercased() == "cube" {
            let name = url.deletingPathExtension().lastPathComponent
            items.append(CustomLUTItem(id: url.lastPathComponent, name: name, fileURL: url, dimension: 33))
        }
        items.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        DispatchQueue.main.async {
            self.savedLUTs = items
            if self.selectedLUT == nil, let first = items.first {
                self.selectLUT(first, switchMode: false)
            }
        }
    }

    func importCubeFile(from externalURL: URL) {
        let didAccess = externalURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                externalURL.stopAccessingSecurityScopedResource()
            }
        }

        do {
            let rawText = try String(contentsOf: externalURL, encoding: .utf8)
            let parsed = try Self.parseCubeString(rawText, fallbackName: externalURL.deletingPathExtension().lastPathComponent)

            let destFileName = externalURL.lastPathComponent
            let destURL = lutsDirectoryURL.appendingPathComponent(destFileName)
            if FileManager.default.fileExists(atPath: destURL.path) {
                try FileManager.default.removeItem(at: destURL)
            }
            try rawText.write(to: destURL, atomically: true, encoding: .utf8)

            let newItem = CustomLUTItem(
                id: destFileName,
                name: parsed.title.isEmpty ? destURL.deletingPathExtension().lastPathComponent : parsed.title,
                fileURL: destURL,
                dimension: parsed.dimension
            )

            try uploadParsedLUTToGPU(parsed)
            reloadSavedLUTs()

            DispatchQueue.main.async {
                self.selectedLUT = newItem
                self.mode = .customCube
                self.lastErrorMessage = nil
            }
        } catch {
            DispatchQueue.main.async {
                self.lastErrorMessage = "LUT Import Failed: \(error.localizedDescription)"
            }
        }
    }

    func selectLUT(_ item: CustomLUTItem, switchMode: Bool = true) {
        do {
            let text = try String(contentsOf: item.fileURL, encoding: .utf8)
            let parsed = try Self.parseCubeString(text, fallbackName: item.name)
            try uploadParsedLUTToGPU(parsed)
            DispatchQueue.main.async {
                self.selectedLUT = item
                if switchMode {
                    self.mode = .customCube
                }
                self.lastErrorMessage = nil
            }
        } catch {
            DispatchQueue.main.async {
                self.lastErrorMessage = "Could not load \(item.name): \(error.localizedDescription)"
            }
        }
    }

    func deleteLUT(_ item: CustomLUTItem) {
        try? FileManager.default.removeItem(at: item.fileURL)
        if selectedLUT?.id == item.id {
            selectedLUT = nil
            active3DTexture = fallbackIdentityTexture
            if mode == .customCube {
                mode = .builtInRec709
            }
        }
        reloadSavedLUTs()
    }

    private func uploadParsedLUTToGPU(_ parsed: ParsedCubeLUT) throws {
        guard let device = device else { return }
        let n = parsed.dimension
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba16Float
        desc.width = n
        desc.height = n
        desc.depth = n
        desc.usage = [.shaderRead]
        desc.storageMode = .shared

        guard let tex = device.makeTexture(descriptor: desc) else {
            throw NSError(domain: "CubeLUTManager", code: -2, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate 3D Metal texture."])
        }

        let bytesPerRow = n * 4 * MemoryLayout<UInt16>.size
        let bytesPerImage = n * bytesPerRow
        parsed.rgba16HalfWords.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake3D(0, 0, 0, n, n, n),
                mipmapLevel: 0,
                slice: 0,
                withBytes: base,
                bytesPerRow: bytesPerRow,
                bytesPerImage: bytesPerImage
            )
        }

        self.activeDomainMin = SIMD4<Float>(parsed.domainMin.x, parsed.domainMin.y, parsed.domainMin.z, 0)
        self.activeDomainMax = SIMD4<Float>(parsed.domainMax.x, parsed.domainMax.y, parsed.domainMax.z, 1)
        self.active3DTexture = tex
    }

    // MARK: - .cube Parser (Supports 17x, 32x, 33x, 64x, 65x Resolve / FCP / Adobe LUTs)

    static func parseCubeString(_ content: String, fallbackName: String) throws -> ParsedCubeLUT {
        var title = fallbackName
        var size = 0
        var domainMin = SIMD3<Float>(0, 0, 0)
        var domainMax = SIMD3<Float>(1, 1, 1)
        var halfWords: [UInt16] = []

        let lines = content.components(separatedBy: .newlines)
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") {
                continue
            }

            let upper = line.uppercased()
            if upper.hasPrefix("TITLE") {
                if let firstQuote = line.firstIndex(of: "\""),
                   let lastQuote = line.lastIndex(of: "\""),
                   firstQuote < lastQuote {
                    title = String(line[line.index(after: firstQuote)..<lastQuote])
                }
                continue
            } else if upper.hasPrefix("LUT_3D_SIZE") {
                let parts = line.split(whereSeparator: { $0.isWhitespace })
                if parts.count >= 2, let n = Int(parts[1]), n >= 2 && n <= 129 {
                    size = n
                    halfWords.reserveCapacity(n * n * n * 4)
                }
                continue
            } else if upper.hasPrefix("LUT_1D_SIZE") {
                throw NSError(domain: "CubeLUTManager", code: -3, userInfo: [NSLocalizedDescriptionKey: "1D LUTs are not supported; please import a 3D .cube LUT (e.g. 33x33x33 or 65x65x65)."])
            } else if upper.hasPrefix("DOMAIN_MIN") {
                let parts = line.split(whereSeparator: { $0.isWhitespace })
                if parts.count >= 4,
                   let r = Float(parts[1]), let g = Float(parts[2]), let b = Float(parts[3]) {
                    domainMin = SIMD3<Float>(r, g, b)
                }
                continue
            } else if upper.hasPrefix("DOMAIN_MAX") {
                let parts = line.split(whereSeparator: { $0.isWhitespace })
                if parts.count >= 4,
                   let r = Float(parts[1]), let g = Float(parts[2]), let b = Float(parts[3]) {
                    domainMax = SIMD3<Float>(r, g, b)
                }
                continue
            } else if upper.hasPrefix("LUT_3D_INPUT_RANGE") {
                let parts = line.split(whereSeparator: { $0.isWhitespace })
                if parts.count >= 3, let lo = Float(parts[1]), let hi = Float(parts[2]) {
                    domainMin = SIMD3<Float>(repeating: lo)
                    domainMax = SIMD3<Float>(repeating: hi)
                }
                continue
            }

            let parts = line.split(whereSeparator: { $0.isWhitespace })
            if parts.count >= 3,
               let r = Float(parts[0]),
               let g = Float(parts[1]),
               let b = Float(parts[2]) {
                halfWords.append(floatToHalfBits(r))
                halfWords.append(floatToHalfBits(g))
                halfWords.append(floatToHalfBits(b))
                halfWords.append(0x3C00) // 1.0 in IEEE-754 binary16
            }
        }

        let expectedSamples = size * size * size * 4
        guard size >= 2, halfWords.count == expectedSamples else {
            throw NSError(
                domain: "CubeLUTManager",
                code: -4,
                userInfo: [NSLocalizedDescriptionKey: "Invalid .cube table (expected \(size)^3 RGB triples, found \(halfWords.count / 4))."]
            )
        }

        return ParsedCubeLUT(
            title: title,
            dimension: size,
            domainMin: domainMin,
            domainMax: domainMax,
            rgba16HalfWords: halfWords
        )
    }

    private static func makeIdentity3DTexture(device: MTLDevice?) -> MTLTexture? {
        guard let device = device else { return nil }
        let n = 2
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba16Float
        desc.width = n
        desc.height = n
        desc.depth = n
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }

        var words: [UInt16] = []
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n {
                    words.append(r == 0 ? 0x0000 : 0x3C00)
                    words.append(g == 0 ? 0x0000 : 0x3C00)
                    words.append(b == 0 ? 0x0000 : 0x3C00)
                    words.append(0x3C00)
                }
            }
        }
        words.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                tex.replace(
                    region: MTLRegionMake3D(0, 0, 0, n, n, n),
                    mipmapLevel: 0,
                    slice: 0,
                    withBytes: base,
                    bytesPerRow: n * 4 * 2,
                    bytesPerImage: n * n * 4 * 2
                )
            }
        }
        return tex
    }

    /// Pure-Swift IEEE-754 Float32 -> Float16 bit converter (compiles identically on arm64 & x86_64)
    static func floatToHalfBits(_ value: Float) -> UInt16 {
        let bits = value.bitPattern
        let sign = UInt16((bits >> 16) & 0x8000)
        let exp = Int((bits >> 23) & 0xFF) - 127 + 15
        var mantissa = bits & 0x007FFFFF

        if exp <= 0 {
            if exp < -10 {
                return sign
            }
            mantissa = (mantissa | 0x00800000) >> (1 - exp)
            return sign | UInt16((mantissa + 0x00001000) >> 13)
        } else if exp >= 31 {
            return sign | 0x7C00
        } else {
            return sign | UInt16(exp << 10) | UInt16((mantissa + 0x00001000) >> 13)
        }
    }
}
