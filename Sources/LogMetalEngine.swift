import CoreVideo
import Foundation
import Metal
import simd

private struct LogShaderParams {
    var warp: simd_float3x3
    var exposureScale: Float
    var profile: UInt32       // 0=AppleLog, 1=AppleLog2, 2=Rec709Filmic, 3=Rec709Std, 4=HLG
    var warpOn: UInt32
    var bakeLUT: UInt32
    var monitorMode: UInt32   // 0=off, 1=lut, 2=zebras, 3=falseColor
    var focal: Float
    var zoom: Float
    var width: Float
    var height: Float
    var lutSize: Float
    var zebraThreshold: Float
    var _pad0: Float = 0
}

final class LogMetalEngine {
    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let yPipeline: MTLComputePipelineState
    private let uvPipeline: MTLComputePipelineState
    private let monitorPipeline: MTLComputePipelineState
    private var textureCache: CVMetalTextureCache?
    private var frameCounter: Int = 0
    private let fallbackLUT: MTLTexture

    static let baseExposureScale: Float = 3.77

    var profile: ColorProfile = .appleLog
    var exposureStops: Float = 0
    var bakeLUT = false
    var zebraThreshold: Float = 0.95
    var lutTexture: MTLTexture?
    var lutSize: Int = 2

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct LogShaderParams {
        float3x3 warp;
        float exposureScale;
        uint profile;
        uint warpOn;
        uint bakeLUT;
        uint monitorMode;
        float focal;
        float zoom;
        float width;
        float height;
        float lutSize;
        float zebraThreshold;
        float _pad0;
    };

    float2 warpUV(float2 uv, constant LogShaderParams &p) {
        if (p.warpOn == 0u) return uv;
        float x = uv.x * p.width;
        float y = uv.y * p.height;
        float sc = p.focal * p.zoom;
        float3 r = float3((x - 0.5f * p.width) / sc, -(y - 0.5f * p.height) / sc, -1.0f);
        float3 q = p.warp * r;
        if (q.z > -0.0001f) return uv;
        float px = p.focal * (q.x / -q.z) + 0.5f * p.width;
        float py = -p.focal * (q.y / -q.z) + 0.5f * p.height;
        return float2(px / p.width, py / p.height);
    }

    float hlgToLinear(float e) {
        const float a = 0.17883277f;
        const float b = 0.28466892f;
        const float c = 0.55991073f;
        if (e <= 0.5f) {
            return (e * e) / 3.0f;
        } else {
            return (exp((e - c) / a) + b) / 12.0f;
        }
    }

    // Official Apple Log OETF
    float linearToAppleLog(float r) {
        const float R0 = -0.05641088f;
        const float Rt = 0.01f;
        const float c  = 47.28711236f;
        const float beta  = 0.00964052f;
        const float gamma = 0.08550479f;
        const float delta = 0.69336945f;

        if (r >= Rt) {
            return gamma * log2(r + beta) + delta;
        } else if (r >= R0) {
            float d = r - R0;
            return c * d * d;
        } else {
            return 0.0f;
        }
    }

    // Apple Log 2-style extended wide-gamut curve: gentler highlight compression + cleaner shadow toe
    float linearToAppleLog2(float r) {
        float x = max(r, 0.0f);
        // Gentle highlight compression above 1.5 linear to preserve sky/specular detail on 10-bit A15 HLG
        float compressed = (x > 1.5f) ? (1.5f + log(1.0f + (x - 1.5f))) : x;
        float baseLog = linearToAppleLog(compressed * 0.92f + 0.003f);
        // Slight mid-shadow lift for cleaner grading latitude
        return clamp(baseLog * 0.96f + 0.025f, 0.0f, 1.0f);
    }

    float softShoulder(float l) {
        if (l < 0.55f) return max(l, 0.0f);
        return 0.55f + 0.45f * tanh((l - 0.55f) / 0.45f);
    }

    float oetf709(float l) {
        l = clamp(l, 0.0f, 1.0f);
        if (l < 0.018f) {
            return 4.5f * l;
        }
        return 1.099f * pow(l, 0.45f) - 0.099f;
    }

    float3 sample3DLUT(texture3d<float, access::sample> lut, float3 rgb, float size) {
        constexpr sampler ls(coord::normalized, address::clamp_to_edge, filter::linear);
        float3 c = clamp(rgb, 0.0f, 1.0f);
        float3 coord = (c * (size - 1.0f) + 0.5f) / size;
        return lut.sample(ls, coord).rgb;
    }

    float3 bt2020To709(float3 lin) {
        return float3(
             1.6605f * lin.r - 0.5876f * lin.g - 0.0728f * lin.b,
            -0.1246f * lin.r + 1.1329f * lin.g - 0.0083f * lin.b,
            -0.0182f * lin.r - 0.1006f * lin.g + 1.1187f * lin.b
        );
    }

    float3 hlgYCbCrToLinear2020(float yRaw, float2 cbcrRaw, float exposureScale) {
        float y  = (yRaw - 0.06256109f) * 1.16438356f;
        float cb = (cbcrRaw.x - 0.50048876f) * 1.13839286f;
        float cr = (cbcrRaw.y - 0.50048876f) * 1.13839286f;

        float rP = clamp(y + 1.4746f * cr, 0.0f, 1.0f);
        float gP = clamp(y - 0.16455313f * cb - 0.57135313f * cr, 0.0f, 1.0f);
        float bP = clamp(y + 1.8814f * cb, 0.0f, 1.0f);
        return float3(hlgToLinear(rP), hlgToLinear(gP), hlgToLinear(bP)) * exposureScale;
    }

    float3 convertToDisplayRGB(float yRaw, float2 cbcrRaw, texture3d<float, access::sample> lutTex, constant LogShaderParams &p, bool applyLUT) {
        float3 lin = hlgYCbCrToLinear2020(yRaw, cbcrRaw, p.exposureScale);
        if (p.profile == 0u || p.profile == 1u) {
            float3 logRGB;
            if (p.profile == 1u) {
                logRGB = float3(linearToAppleLog2(lin.r), linearToAppleLog2(lin.g), linearToAppleLog2(lin.b));
            } else {
                logRGB = clamp(float3(linearToAppleLog(lin.r), linearToAppleLog(lin.g), linearToAppleLog(lin.b)), 0.0f, 1.0f);
            }
            if (applyLUT && p.lutSize >= 2.0f) {
                return clamp(sample3DLUT(lutTex, logRGB, p.lutSize), 0.0f, 1.0f);
            }
            return logRGB;
        } else if (p.profile == 2u) {
            float3 l709 = bt2020To709(lin);
            return float3(oetf709(softShoulder(l709.r)), oetf709(softShoulder(l709.g)), oetf709(softShoulder(l709.b)));
        } else {
            // Standard Rec.709 or HLG preview
            float3 l709 = bt2020To709(lin * 0.85f);
            return float3(oetf709(l709.r), oetf709(l709.g), oetf709(l709.b));
        }
    }

    float3 convertToOutputYCbCr(float yRaw, float2 cbcrRaw, texture3d<float, access::sample> lutTex, constant LogShaderParams &p) {
        if (p.profile == 4u) {
            return float3(yRaw, cbcrRaw.x, cbcrRaw.y);
        }
        float3 lin = hlgYCbCrToLinear2020(yRaw, cbcrRaw, p.exposureScale);
        float outY, outCb, outCr;

        if (p.profile == 2u || p.profile == 3u) {
            float3 l709 = bt2020To709(p.profile == 3u ? (lin * 0.85f) : lin);
            float eR = oetf709(p.profile == 2u ? softShoulder(l709.r) : l709.r);
            float eG = oetf709(p.profile == 2u ? softShoulder(l709.g) : l709.g);
            float eB = oetf709(p.profile == 2u ? softShoulder(l709.b) : l709.b);
            outY  = 0.2126f * eR + 0.7152f * eG + 0.0722f * eB;
            outCb = (eB - outY) / 1.8556f;
            outCr = (eR - outY) / 1.5748f;
        } else {
            float3 logRGB;
            if (p.profile == 1u) {
                logRGB = float3(linearToAppleLog2(lin.r), linearToAppleLog2(lin.g), linearToAppleLog2(lin.b));
            } else {
                logRGB = clamp(float3(linearToAppleLog(lin.r), linearToAppleLog(lin.g), linearToAppleLog(lin.b)), 0.0f, 1.0f);
            }
            if (p.bakeLUT == 1u && p.lutSize >= 2.0f) {
                float3 graded = clamp(sample3DLUT(lutTex, logRGB, p.lutSize), 0.0f, 1.0f);
                outY  = 0.2126f * graded.r + 0.7152f * graded.g + 0.0722f * graded.b;
                outCb = (graded.b - outY) / 1.8556f;
                outCr = (graded.r - outY) / 1.5748f;
            } else {
                outY  = 0.2627f * logRGB.r + 0.6780f * logRGB.g + 0.0593f * logRGB.b;
                outCb = (logRGB.b - outY) / 1.8814f;
                outCr = (logRGB.r - outY) / 1.4746f;
            }
        }

        // Exact 10-bit ITU-R video range (Y: 64..940 / 1023, CbCr: 64..960 / 1023)
        float yOut  = clamp(outY * 0.856305f + 0.06256109f, 0.06256109f, 0.91886608f);
        float cbOut = clamp(outCb * 0.875855f + 0.50048876f, 0.06256109f, 0.93841642f);
        float crOut = clamp(outCr * 0.875855f + 0.50048876f, 0.06256109f, 0.93841642f);
        return float3(yOut, cbOut, crOut);
    }

    kernel void processLogY(
        texture2d<float, access::sample> inY [[texture(0)]],
        texture2d<float, access::sample> inUV [[texture(1)]],
        texture2d<float, access::write> outY [[texture(2)]],
        texture3d<float, access::sample> lutTex [[texture(3)]],
        constant LogShaderParams &p [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= outY.get_width() || gid.y >= outY.get_height()) return;
        constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 uv = warpUV((float2(gid) + 0.5f) / float2(p.width, p.height), p);
        float yVal = inY.sample(s, uv).r;
        float2 uvVal = inUV.sample(s, uv).rg;
        float3 res = convertToOutputYCbCr(yVal, uvVal, lutTex, p);
        outY.write(float4(res.x, 0, 0, 1), gid);
    }

    kernel void processLogUV(
        texture2d<float, access::sample> inY [[texture(0)]],
        texture2d<float, access::sample> inUV [[texture(1)]],
        texture2d<float, access::write> outUV [[texture(2)]],
        texture3d<float, access::sample> lutTex [[texture(3)]],
        constant LogShaderParams &p [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= outUV.get_width() || gid.y >= outUV.get_height()) return;
        constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 uv = warpUV((float2(gid) + 0.5f) / float2(float(outUV.get_width()), float(outUV.get_height())), p);
        float yVal = inY.sample(s, uv).r;
        float2 uvVal = inUV.sample(s, uv).rg;
        float3 res = convertToOutputYCbCr(yVal, uvVal, lutTex, p);
        outUV.write(float4(res.y, res.z, 0, 1), gid);
    }

    float3 falseColorMap(float luma) {
        if (luma < 0.05f) return float3(0.45f, 0.05f, 0.75f);       // Crushed black (purple)
        if (luma < 0.16f) return float3(0.08f, 0.32f, 0.90f);       // Deep shadow (blue)
        if (luma > 0.95f) return float3(0.95f, 0.12f, 0.12f);       // Clipping (red)
        if (luma > 0.85f) return float3(0.96f, 0.82f, 0.12f);       // High highlight (yellow)
        if (luma >= 0.42f && luma <= 0.48f) return float3(0.18f, 0.78f, 0.28f); // Middle gray (green)
        if (luma >= 0.56f && luma <= 0.65f) return float3(0.95f, 0.58f, 0.68f); // Skin tone (pink)
        return float3(luma);
    }

    kernel void renderMonitorBGRA(
        texture2d<float, access::sample> inY [[texture(0)]],
        texture2d<float, access::sample> inUV [[texture(1)]],
        texture2d<float, access::write> outBGRA [[texture(2)]],
        texture3d<float, access::sample> lutTex [[texture(3)]],
        constant LogShaderParams &p [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = outBGRA.get_width();
        uint h = outBGRA.get_height();
        if (gid.x >= w || gid.y >= h) return;
        constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 uv = (float2(gid) + 0.5f) / float2(float(w), float(h));
        float yVal = inY.sample(s, uv).r;
        float2 uvVal = inUV.sample(s, uv).rg;

        bool wantLUT = (p.monitorMode == 1u);
        float3 rgb = convertToDisplayRGB(yVal, uvVal, lutTex, p, wantLUT);
        float luma = dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));

        if (p.monitorMode == 2u) {
            if (luma >= p.zebraThreshold) {
                uint stripe = ((gid.x + gid.y) / 6u) & 1u;
                rgb = (stripe == 0u) ? float3(1.0f, 0.92f, 0.15f) : float3(0.08f, 0.08f, 0.08f);
            }
        } else if (p.monitorMode == 3u) {
            rgb = falseColorMap(luma);
        }

        // Write BGRA8 (Metal bgra8Unorm swizzles .rgba -> BGRA automatically)
        outBGRA.write(float4(rgb.r, rgb.g, rgb.b, 1.0f), gid);
    }
    """

    init?() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let q = dev.makeCommandQueue(),
              let lib = try? dev.makeLibrary(source: Self.shaderSource, options: nil),
              let fnY = lib.makeFunction(name: "processLogY"),
              let fnUV = lib.makeFunction(name: "processLogUV"),
              let fnMon = lib.makeFunction(name: "renderMonitorBGRA"),
              let pY = try? dev.makeComputePipelineState(function: fnY),
              let pUV = try? dev.makeComputePipelineState(function: fnUV),
              let pMon = try? dev.makeComputePipelineState(function: fnMon) else {
            return nil
        }

        // Create tiny 2x2x2 identity fallback LUT texture (.rgba16Float for A15 hardware trilinear filtering)
        let lDesc = MTLTextureDescriptor()
        lDesc.textureType = .type3D
        lDesc.pixelFormat = .rgba16Float
        lDesc.width = 2; lDesc.height = 2; lDesc.depth = 2
        lDesc.usage = [.shaderRead]
        guard let fbLUT = dev.makeTexture(descriptor: lDesc) else { return nil }
        var idData: [Float16] = []
        for b in 0..<2 {
            for g in 0..<2 {
                for r in 0..<2 {
                    idData.append(contentsOf: [Float16(r), Float16(g), Float16(b), Float16(1.0)])
                }
            }
        }
        idData.withUnsafeBytes { raw in
            if let ptr = raw.baseAddress {
                fbLUT.replace(
                    region: MTLRegionMake3D(0, 0, 0, 2, 2, 2),
                    mipmapLevel: 0,
                    slice: 0,
                    withBytes: ptr,
                    bytesPerRow: 2 * 4 * MemoryLayout<Float16>.size,
                    bytesPerImage: 2 * 2 * 4 * MemoryLayout<Float16>.size
                )
            }
        }

        self.device = dev
        self.commandQueue = q
        self.yPipeline = pY
        self.uvPipeline = pUV
        self.monitorPipeline = pMon
        self.fallbackLUT = fbLUT
        CVMetalTextureCacheCreate(nil, nil, dev, nil, &textureCache)
    }

    func process10BitFrame(src: CVPixelBuffer, dst: CVPixelBuffer, warp: WarpParams?) -> Bool {
        guard let cache = textureCache else { return false }
        let srcW = CVPixelBufferGetWidthOfPlane(src, 0)
        let srcH = CVPixelBufferGetHeightOfPlane(src, 0)
        let dstW = CVPixelBufferGetWidthOfPlane(dst, 0)
        let dstH = CVPixelBufferGetHeightOfPlane(dst, 0)

        let srcFmt = CVPixelBufferGetPixelFormatType(src)
        let dstFmt = CVPixelBufferGetPixelFormatType(dst)
        let srcIs10 = (srcFmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || srcFmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)
        let dstIs10 = (dstFmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || dstFmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)

        guard let inY = makeTexture(cache: cache, pb: src, fmt: srcIs10 ? .r16Unorm : .r8Unorm, w: srcW, h: srcH, plane: 0),
              let inUV = makeTexture(cache: cache, pb: src, fmt: srcIs10 ? .rg16Unorm : .rg8Unorm, w: srcW / 2, h: srcH / 2, plane: 1),
              let outY = makeTexture(cache: cache, pb: dst, fmt: dstIs10 ? .r16Unorm : .r8Unorm, w: dstW, h: dstH, plane: 0),
              let outUV = makeTexture(cache: cache, pb: dst, fmt: dstIs10 ? .rg16Unorm : .rg8Unorm, w: dstW / 2, h: dstH / 2, plane: 1),
              let cmd = commandQueue.makeCommandBuffer() else {
            return false
        }

        var params = makeParams(width: dstW, height: dstH, warp: warp, monitorMode: .off)
        let lut = lutTexture ?? fallbackLUT

        if let enc = cmd.makeComputeCommandEncoder() {
            enc.setComputePipelineState(yPipeline)
            enc.setTexture(inY, index: 0)
            enc.setTexture(inUV, index: 1)
            enc.setTexture(outY, index: 2)
            enc.setTexture(lut, index: 3)
            enc.setBytes(&params, length: MemoryLayout<LogShaderParams>.stride, index: 0)
            dispatch(enc, pipeline: yPipeline, w: dstW, h: dstH)
            enc.endEncoding()
        }

        if let enc = cmd.makeComputeCommandEncoder() {
            enc.setComputePipelineState(uvPipeline)
            enc.setTexture(inY, index: 0)
            enc.setTexture(inUV, index: 1)
            enc.setTexture(outUV, index: 2)
            enc.setTexture(lut, index: 3)
            enc.setBytes(&params, length: MemoryLayout<LogShaderParams>.stride, index: 0)
            dispatch(enc, pipeline: uvPipeline, w: dstW / 2, h: dstH / 2)
            enc.endEncoding()
        }

        cmd.commit()
        cmd.waitUntilCompleted()
        frameCounter += 1
        if frameCounter % 60 == 0 {
            CVMetalTextureCacheFlush(cache, 0)
        }
        return cmd.error == nil
    }

    func renderMonitorFrame(src: CVPixelBuffer, dstBGRA: CVPixelBuffer, mode: MonitorMode) -> Bool {
        guard let cache = textureCache else { return false }
        let srcW = CVPixelBufferGetWidthOfPlane(src, 0)
        let srcH = CVPixelBufferGetHeightOfPlane(src, 0)
        let dstW = CVPixelBufferGetWidth(dstBGRA)
        let dstH = CVPixelBufferGetHeight(dstBGRA)
        let fmt = CVPixelBufferGetPixelFormatType(src)
        let is10Bit = (fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)
        let yFmt: MTLPixelFormat = is10Bit ? .r16Unorm : .r8Unorm
        let uvFmt: MTLPixelFormat = is10Bit ? .rg16Unorm : .rg8Unorm

        guard let inY = makeTexture(cache: cache, pb: src, fmt: yFmt, w: srcW, h: srcH, plane: 0),
              let inUV = makeTexture(cache: cache, pb: src, fmt: uvFmt, w: srcW / 2, h: srcH / 2, plane: 1),
              let outTex = makeTexture(cache: cache, pb: dstBGRA, fmt: .bgra8Unorm, w: dstW, h: dstH, plane: 0),
              let cmd = commandQueue.makeCommandBuffer() else {
            return false
        }

        var params = makeParams(width: dstW, height: dstH, warp: nil, monitorMode: mode)
        let lut = lutTexture ?? fallbackLUT

        if let enc = cmd.makeComputeCommandEncoder() {
            enc.setComputePipelineState(monitorPipeline)
            enc.setTexture(inY, index: 0)
            enc.setTexture(inUV, index: 1)
            enc.setTexture(outTex, index: 2)
            enc.setTexture(lut, index: 3)
            enc.setBytes(&params, length: MemoryLayout<LogShaderParams>.stride, index: 0)
            dispatch(enc, pipeline: monitorPipeline, w: dstW, h: dstH)
            enc.endEncoding()
        }

        cmd.commit()
        cmd.waitUntilCompleted()
        frameCounter += 1
        if frameCounter % 60 == 0 {
            CVMetalTextureCacheFlush(cache, 0)
        }
        return cmd.error == nil
    }

    private func makeParams(width: Int, height: Int, warp: WarpParams?, monitorMode: MonitorMode) -> LogShaderParams {
        let expScale = Self.baseExposureScale * powf(2.0, exposureStops)
        return LogShaderParams(
            warp: warp?.matrix ?? matrix_identity_float3x3,
            exposureScale: expScale,
            profile: UInt32(profile.rawValue),
            warpOn: warp != nil ? 1 : 0,
            bakeLUT: (bakeLUT && profile.isLogCurve && lutTexture != nil) ? 1 : 0,
            monitorMode: UInt32(monitorMode.rawValue),
            focal: warp?.focalPx ?? 1000.0,
            zoom: warp?.zoom ?? 1.0,
            width: Float(width),
            height: Float(height),
            lutSize: Float(lutTexture != nil ? lutSize : 2),
            zebraThreshold: zebraThreshold
        )
    }

    private func makeTexture(cache: CVMetalTextureCache, pb: CVPixelBuffer, fmt: MTLPixelFormat, w: Int, h: Int, plane: Int) -> MTLTexture? {
        var cvTex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, fmt, w, h, plane, &cvTex)
        guard status == kCVReturnSuccess, let t = cvTex else { return nil }
        return CVMetalTextureGetTexture(t)
    }

    private func dispatch(_ enc: MTLComputeCommandEncoder, pipeline: MTLComputePipelineState, w: Int, h: Int) {
        let tw = pipeline.threadExecutionWidth
        let th = max(1, pipeline.maxTotalThreadsPerThreadgroup / tw)
        enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
    }
}
