import AVFoundation
import CoreGraphics
import Foundation
import SwiftUI

// MARK: - UserDefaults Helper

enum Defaults {
    static func int(_ key: String, _ fallback: Int) -> Int {
        UserDefaults.standard.object(forKey: key) as? Int ?? fallback
    }
    static func bool(_ key: String, _ fallback: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? fallback
    }
    static func double(_ key: String, _ fallback: Double) -> Double {
        UserDefaults.standard.object(forKey: key) as? Double ?? fallback
    }
    static func string(_ key: String, _ fallback: String) -> String {
        UserDefaults.standard.string(forKey: key) ?? fallback
    }
    static func set(_ value: Any, _ key: String) {
        UserDefaults.standard.set(value, forKey: key)
    }
}

// MARK: - Color Profiles (Log & Non-Log)

enum ColorProfile: Int, CaseIterable, Identifiable {
    case appleLog = 0
    case appleLog2 = 1
    case rec709Filmic = 2
    case rec709Standard = 3
    case hlg10Bit = 4

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .appleLog: return "Apple Log (10-bit Flat)"
        case .appleLog2: return "Apple Log 2 (Wide Gamut Roll-off)"
        case .rec709Filmic: return "Rec.709 Filmic (Non-Log Cinema)"
        case .rec709Standard: return "Rec.709 Standard (Non-Log Natural)"
        case .hlg10Bit: return "HLG 10-bit HDR (Native Fastest)"
        }
    }

    var shortLabel: String {
        switch self {
        case .appleLog: return "LOG"
        case .appleLog2: return "LOG2"
        case .rec709Filmic: return "709F"
        case .rec709Standard: return "709"
        case .hlg10Bit: return "HLG"
        }
    }

    var filePrefix: String {
        switch self {
        case .appleLog: return "APPLELOG"
        case .appleLog2: return "APPLELOG2"
        case .rec709Filmic: return "REC709F"
        case .rec709Standard: return "REC709"
        case .hlg10Bit: return "HLG10"
        }
    }

    var isLogCurve: Bool {
        self == .appleLog || self == .appleLog2
    }

    var next: ColorProfile {
        let all = Self.allCases
        guard let i = all.firstIndex(of: self) else { return .appleLog }
        return all[(i + 1) % all.count]
    }
}

// MARK: - Resolution & Bitrate (Tuned for iPhone 13)

enum VideoResolution: Int, CaseIterable, Identifiable {
    case uhd4K = 0
    case openGate4K = 1
    case hd1080p = 2

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .uhd4K: return "4K UHD (16:9)"
        case .openGate4K: return "4:3 Open Gate (4032×3024)"
        case .hd1080p: return "1080p HD (16:9)"
        }
    }

    var shortLabel: String {
        switch self {
        case .uhd4K: return "4K"
        case .openGate4K: return "4:3"
        case .hd1080p: return "1080p"
        }
    }
}

enum VideoBitrate: Int, CaseIterable, Identifiable {
    case standard = 0
    case high = 1
    case cinema = 2
    case master = 3

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .standard: return "Standard (35 Mbps)"
        case .high: return "High (65 Mbps · Recommended)"
        case .cinema: return "Cinema (100 Mbps)"
        case .master: return "Master (150 Mbps)"
        }
    }

    func bitsPerSecond(width: Int, fps: Int) -> Int {
        let base4K30: Double
        switch self {
        case .standard: base4K30 = 35_000_000
        case .high: base4K30 = 65_000_000
        case .cinema: base4K30 = 100_000_000
        case .master: base4K30 = 150_000_000
        }
        let resScale = (width >= 3800) ? 1.0 : 0.42
        let fpsScale = (fps >= 50) ? 1.35 : 1.0
        return Int(base4K30 * resScale * fpsScale)
    }
}

// MARK: - Lenses (iPhone 13: 0.5x Ultra Wide, 1x Wide, Front)

enum CameraLens: String, CaseIterable, Identifiable {
    case ultraWide = "0.5x"
    case wide = "1x"
    case front = "SELF"

    var id: String { rawValue }

    var device: AVCaptureDevice? {
        switch self {
        case .ultraWide: return AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
        case .wide: return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        case .front: return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        }
    }

    static var available: [CameraLens] { allCases.filter { $0.device != nil } }
}

// MARK: - Stabilization & Exposure

enum HardwareStabMode: Int, CaseIterable, Identifiable {
    case off = 0
    case standard = 1
    case cinematic = 2
    case cinematicExtended = 3
    case auto = 4

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .off: return "Off (Best for Gyroflow / Tripod)"
        case .standard: return "Standard"
        case .cinematic: return "Cinematic"
        case .cinematicExtended: return "Cinematic Extended"
        case .auto: return "Auto"
        }
    }

    var avMode: AVCaptureVideoStabilizationMode {
        switch self {
        case .off: return .off
        case .standard: return .standard
        case .cinematic: return .cinematic
        case .cinematicExtended: return .cinematicExtended
        case .auto: return .auto
        }
    }
}

enum ShutterAngle: Int, CaseIterable, Identifiable {
    case off = 0
    case deg90 = 90
    case deg180 = 180
    case deg270 = 270
    case deg360 = 360

    var id: Int { rawValue }

    var label: String {
        self == .off ? "SS" : "\(rawValue)\u{00B0}"
    }

    var next: ShutterAngle {
        let all = Self.allCases
        guard let i = all.firstIndex(of: self) else { return .off }
        return all[(i + 1) % all.count]
    }
}

enum AFRangeMode: Int, CaseIterable, Identifiable {
    case auto = 0
    case near = 1
    case far = 2

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .auto: return "Auto (Full Range)"
        case .near: return "Near (Close-ups)"
        case .far: return "Far (Landscapes)"
        }
    }

    var avValue: AVCaptureDevice.AutoFocusRangeRestriction {
        switch self {
        case .auto: return .none
        case .near: return .near
        case .far: return .far
        }
    }
}

// MARK: - Monitoring, Anamorphic & Frame Guides

enum MonitorMode: Int, CaseIterable, Identifiable {
    case off = 0
    case lut = 1
    case zebras = 2
    case falseColor = 3

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .off: return "OFF"
        case .lut: return "LUT"
        case .zebras: return "ZEBRA"
        case .falseColor: return "FALSE"
        }
    }

    var next: MonitorMode {
        let all = Self.allCases
        guard let i = all.firstIndex(of: self) else { return .off }
        return all[(i + 1) % all.count]
    }
}

enum AnamorphicFactor: Int, CaseIterable, Identifiable {
    case none = 0
    case x133 = 1
    case x155 = 2

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .none: return "1.0x (Standard)"
        case .x133: return "1.33x Anamorphic"
        case .x155: return "1.55x Anamorphic"
        }
    }

    var factor: CGFloat {
        switch self {
        case .none: return 1.0
        case .x133: return 1.33
        case .x155: return 1.55
        }
    }
}

enum FrameGuide: Int, CaseIterable, Identifiable {
    case off = 0
    case scope239 = 1
    case wide169 = 2
    case vertical916 = 3
    case classic43 = 4
    case square11 = 5

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .off: return "Off"
        case .scope239: return "2.39:1 Scope"
        case .wide169: return "16:9 Cinema"
        case .vertical916: return "9:16 Vertical (Reels/Shorts)"
        case .classic43: return "4:3 Classic"
        case .square11: return "1:1 Square"
        }
    }

    /// Portrait-oriented box width/height aspect ratio
    var targetAspect: CGFloat? {
        switch self {
        case .off: return nil
        case .scope239: return 1.0 / 2.39
        case .wide169: return 16.0 / 9.0
        case .vertical916: return 9.0 / 16.0
        case .classic43: return 3.0 / 4.0
        case .square11: return 1.0
        }
    }
}

// MARK: - Luma Stats for Histogram

struct LumaStats {
    var bins: [Float]
    var clipFraction: Float
    var shadowFraction: Float

    static let empty = LumaStats(bins: [Float](repeating: 0, count: 64), clipFraction: 0, shadowFraction: 0)
}
