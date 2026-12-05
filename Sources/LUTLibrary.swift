import Foundation
import Metal

struct LUTEntry: Identifiable, Equatable {
    let id: String
    let name: String
    let url: URL?
}

final class LUTLibrary: ObservableObject {
    static let shared = LUTLibrary()

    static let builtinLUTs: [LUTEntry] = [
        LUTEntry(id: "builtin_rec709", name: "Apple Log → 709", url: nil),
        LUTEntry(id: "builtin_kodak2383", name: "Kodak 2383 Film", url: nil),
        LUTEntry(id: "builtin_tealorange", name: "Cinema Teal & Orange", url: nil),
        LUTEntry(id: "builtin_eterna", name: "Fuji Eterna Soft", url: nil),
        LUTEntry(id: "builtin_vivid", name: "Vivid Daylight", url: nil),
        LUTEntry(id: "builtin_noir", name: "Moody Noir B&W", url: nil)
    ]

    @Published private(set) var luts: [LUTEntry] = LUTLibrary.builtinLUTs

    var folderURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("_LUTs", isDirectory: true)
    }

    func ensureFolderAndReload() {
        try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        reload()
    }

    func reload() {
        var list = Self.builtinLUTs
        if let urls = try? FileManager.default.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            let cubes = urls
                .filter { $0.pathExtension.lowercased() == "cube" }
                .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
            for u in cubes {
                let stem = u.deletingPathExtension().lastPathComponent
                list.append(LUTEntry(id: u.lastPathComponent, name: stem, url: u))
            }
        }
        DispatchQueue.main.async {
            self.luts = list
        }
    }

    /// Loads a custom `.cube` file or generates one of the 6 built-in pro 3D LUTs into a Metal 3D texture.
    func makeTexture(for entry: LUTEntry, device: MTLDevice) -> (texture: MTLTexture, size: Int)? {
        if let url = entry.url {
            return parseCubeLUT(url: url, device: device)
        }
        return makeBuiltinLUT(id: entry.id, device: device)
    }

    private func makeBuiltinLUT(id: String, device: MTLDevice) -> (MTLTexture, Int)? {
        let size = 33
        var floats = [Float](repeating: 0, count: size * size * size * 4)

        func appleLogToLinear(_ y: Float) -> Float {
            let R0: Float = -0.05641088
            let Rt: Float = 0.01
            let c: Float = 47.28711236
            let beta: Float = 0.00964052
            let gamma: Float = 0.08550479
            let delta: Float = 0.69336945
            let yt = c * (Rt - R0) * (Rt - R0)
            if y >= yt {
                return pow(2.0, (y - delta) / gamma) - beta
            } else if y > 0 {
                return sqrt(y / c) + R0
            }
            return 0
        }

        func clamp01(_ x: Float) -> Float { min(1.0, max(0.0, x)) }

        func oetf709(_ x: Float) -> Float {
            let v = clamp01(x)
            return v < 0.018 ? (4.5 * v) : (1.099 * pow(v, 0.45) - 0.099)
        }

        func softRoll(_ x: Float, knee: Float = 0.55) -> Float {
            let v = max(0, x)
            if v < knee { return v }
            let room = max(0.05, 1.0 - knee)
            return knee + room * tanh((v - knee) / room)
        }

        func sCurve(_ x: Float, strength: Float) -> Float {
            let v = clamp01(x)
            let s = v * v * (3.0 - 2.0 * v)
            return clamp01(v * (1.0 - strength) + s * strength)
        }

        func applySaturation(_ r: Float, _ g: Float, _ b: Float, sat: Float) -> (Float, Float, Float) {
            let l = 0.2126 * r + 0.7152 * g + 0.0722 * b
            return (
                clamp01(l + (r - l) * sat),
                clamp01(l + (g - l) * sat),
                clamp01(l + (b - l) * sat)
            )
        }

        var idx = 0
        for b in 0..<size {
            let bf = Float(b) / Float(size - 1)
            let linB = max(0, appleLogToLinear(bf))
            for g in 0..<size {
                let gf = Float(g) / Float(size - 1)
                let linG = max(0, appleLogToLinear(gf))
                for r in 0..<size {
                    let rf = Float(r) / Float(size - 1)
                    let linR = max(0, appleLogToLinear(rf))

                    // BT.2020 -> Rec.709 linear
                    let r709 = 1.6605 * linR - 0.5876 * linG - 0.0728 * linB
                    let g709 = -0.1246 * linR + 1.1329 * linG - 0.0083 * linB
                    let b709 = -0.0182 * linR - 0.1006 * linG + 1.1187 * linB

                    var outR = oetf709(softRoll(r709))
                    var outG = oetf709(softRoll(g709))
                    var outB = oetf709(softRoll(b709))

                    switch id {
                    case "builtin_kodak2383":
                        // Rich 2383 film print: deep blacks, warm golden highlights, cool shadow toe
                        outR = sCurve(outR, strength: 0.34)
                        outG = sCurve(outG, strength: 0.32)
                        outB = sCurve(outB, strength: 0.36)
                        let l = 0.2126 * outR + 0.7152 * outG + 0.0722 * outB
                        // Warm highlights + subtle cool shadows
                        outR = clamp01(outR + 0.045 * l - 0.015 * (1.0 - l))
                        outG = clamp01(outG + 0.015 * l)
                        outB = clamp01(outB - 0.035 * l + 0.028 * (1.0 - l))
                        (outR, outG, outB) = applySaturation(outR, outG, outB, sat: 1.12)
                        // Subtle lifted film black floor
                        outR = outR * 0.96 + 0.02
                        outG = outG * 0.96 + 0.02
                        outB = outB * 0.96 + 0.025

                    case "builtin_tealorange":
                        // Blockbuster Teal & Orange split-tone
                        outR = sCurve(outR, strength: 0.28)
                        outG = sCurve(outG, strength: 0.26)
                        outB = sCurve(outB, strength: 0.28)
                        let l = 0.2126 * outR + 0.7152 * outG + 0.0722 * outB
                        let hi = clamp01((l - 0.35) / 0.65)
                        let sh = clamp01((0.55 - l) / 0.55)
                        outR = clamp01(outR + 0.08 * hi - 0.055 * sh)
                        outG = clamp01(outG + 0.015 * hi + 0.022 * sh)
                        outB = clamp01(outB - 0.075 * hi + 0.085 * sh)
                        (outR, outG, outB) = applySaturation(outR, outG, outB, sat: 1.14)

                    case "builtin_eterna":
                        // Fuji Eterna soft cinema: gentle contrast, silky muted greens/blues, lifted blacks
                        outR = oetf709(softRoll(r709 * 0.96, knee: 0.48))
                        outG = oetf709(softRoll(g709 * 0.98, knee: 0.48))
                        outB = oetf709(softRoll(b709 * 0.98, knee: 0.48))
                        outR = sCurve(outR, strength: 0.14) * 0.94 + 0.03
                        outG = sCurve(outG, strength: 0.14) * 0.94 + 0.032
                        outB = sCurve(outB, strength: 0.14) * 0.93 + 0.035
                        (outR, outG, outB) = applySaturation(outR, outG, outB, sat: 0.86)

                    case "builtin_vivid":
                        // Punchy travel/daylight look
                        outR = sCurve(outR, strength: 0.24)
                        outG = sCurve(outG, strength: 0.24)
                        outB = sCurve(outB, strength: 0.24)
                        (outR, outG, outB) = applySaturation(outR, outG, outB, sat: 1.24)

                    case "builtin_noir":
                        // Silver-gelatin high-contrast B&W
                        let mono = clamp01(0.28 * outR + 0.60 * outG + 0.12 * outB)
                        let c = sCurve(mono, strength: 0.46)
                        outR = c
                        outG = c
                        outB = clamp01(c * 1.015)

                    default:
                        // Clean Apple Log -> Rec.709
                        break
                    }

                    floats[idx] = clamp01(outR)
                    floats[idx + 1] = clamp01(outG)
                    floats[idx + 2] = clamp01(outB)
                    floats[idx + 3] = 1.0
                    idx += 4
                }
            }
        }
        return upload3DTexture(floats: floats, size: size, device: device)
    }

    private func parseCubeLUT(url: URL, device: MTLDevice) -> (MTLTexture, Int)? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var size = 0
        var values: [Float] = []
        values.reserveCapacity(33 * 33 * 33 * 4)

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("TITLE") || line.hasPrefix("DOMAIN_") {
                continue
            }
            if line.hasPrefix("LUT_3D_SIZE") {
                let parts = line.split(whereSeparator: \.isWhitespace)
                if parts.count >= 2, let n = Int(parts[1]), n >= 2, n <= 65 {
                    size = n
                }
                continue
            }
            let parts = line.split(whereSeparator: \.isWhitespace)
            if parts.count >= 3,
               let r = Float(parts[0]),
               let g = Float(parts[1]),
               let b = Float(parts[2]) {
                values.append(min(1, max(0, r)))
                values.append(min(1, max(0, g)))
                values.append(min(1, max(0, b)))
                values.append(1.0)
            }
        }

        let expected = size * size * size * 4
        guard size >= 2, values.count == expected else { return nil }
        return upload3DTexture(floats: values, size: size, device: device)
    }

    private func upload3DTexture(floats: [Float], size: Int, device: MTLDevice) -> (MTLTexture, Int)? {
        // Use .rgba16Float (Float16) because Apple A15/iPhone 13 GPUs require 16-bit float
        // for hardware trilinear filtering (filter::linear on .rgba32Float is unsupported on iOS).
        let halfs: [Float16] = floats.map { Float16($0) }

        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba16Float
        desc.width = size
        desc.height = size
        desc.depth = size
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }

        let bytesPerRow = size * 4 * MemoryLayout<Float16>.size
        let bytesPerImage = bytesPerRow * size
        halfs.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake3D(0, 0, 0, size, size, size),
                mipmapLevel: 0,
                slice: 0,
                withBytes: ptr,
                bytesPerRow: bytesPerRow,
                bytesPerImage: bytesPerImage
            )
        }
        return (tex, size)
    }
}
