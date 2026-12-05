import AVFoundation
import SwiftUI
import UIKit

enum CapabilityReport {
    static func build() -> String {
        var out = "Reel capability report\n"
        out += "\(UIDevice.current.model), iOS \(UIDevice.current.systemVersion)\n"

        for lens in CameraLens.allCases {
            guard let d = lens.device else {
                out += "\n[\(lens.rawValue)] not available\n"
                continue
            }
            out += "\n[\(lens.rawValue)] \(d.localizedName)\n"
            var bestPixels = 0
            var bestDims: CMVideoDimensions?
            for f in d.formats {
                for dim in f.supportedMaxPhotoDimensions {
                    let px = Int(dim.width) * Int(dim.height)
                    if px > bestPixels { bestPixels = px; bestDims = dim }
                }
            }
            if let still = bestDims {
                out += "Largest still: \(still.width)x\(still.height)\n"
            }
            let stabs: [(String, AVCaptureVideoStabilizationMode)] = [
                ("STD", .standard), ("CINE", .cinematic), ("CINE+", .cinematicExtended)
            ]
            for f in d.formats {
                let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                guard dims.width >= 1920 else { continue }
                let maxFPS = f.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 0
                let hlg = f.supportedColorSpaces.contains(.HLG_BT2020)
                let sList = stabs.filter { f.isVideoStabilizationModeSupported($0.1) }.map { $0.0 }
                out += "\(dims.width)x\(dims.height) @\(Int(maxFPS)) \(hlg ? "10-bit HLG" : "8-bit SDR") stab:\(sList.joined(separator: ","))\n"
            }
        }
        return out
    }
}

struct DiagnosticsView: View {
    @State private var report = ""
    @State private var log = ""

    var body: some View {
        List {
            Section("Camera capabilities") {
                Text(report)
                    .font(.system(size: 10, design: .monospaced))
                    .textSelection(.enabled)
                ShareLink(item: report) {
                    Label("Share report", systemImage: "square.and.arrow.up")
                }
            }
            Section("Log") {
                Text(log.isEmpty ? "(empty)" : log)
                    .font(.system(size: 10, design: .monospaced))
                    .textSelection(.enabled)
                Button("Clear log", role: .destructive) {
                    DebugLog.clear()
                    log = ""
                }
            }
        }
        .cuFormStyle()
        .navigationTitle("Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            report = CapabilityReport.build()
            log = DebugLog.read()
        }
    }
}
