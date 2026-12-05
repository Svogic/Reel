import AVFoundation
import Photos
import UIKit

// MARK: - Capture mode & photo format

enum CaptureMode: Int, CaseIterable, Identifiable {
    case video = 0
    case photo = 1

    var id: Int { rawValue }
    var title: String { self == .video ? "VIDEO" : "PHOTO" }
}

enum PhotoFormat: Int, CaseIterable, Identifiable {
    case heif = 0
    case raw = 1
    case rawPlusHeif = 2

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .heif: return "HEIF (ready to share)"
        case .raw: return "RAW (DNG)"
        case .rawPlusHeif: return "RAW + HEIF"
        }
    }

    var shortLabel: String {
        switch self {
        case .heif: return "HEIF"
        case .raw: return "RAW"
        case .rawPlusHeif: return "RAW+"
        }
    }

    var wantsRaw: Bool { self != .heif }
    var wantsProcessed: Bool { self != .raw }

    var next: PhotoFormat {
        let all = Self.allCases
        guard let i = all.firstIndex(of: self) else { return .heif }
        return all[(i + 1) % all.count]
    }

    /// Rough size of one 12MP shot, used for the "shots left" estimate.
    var approxBytes: Double {
        switch self {
        case .heif: return 3_000_000
        case .raw: return 26_000_000
        case .rawPlusHeif: return 29_000_000
        }
    }
}

// MARK: - Settings factory

struct PhotoSettingsPlan {
    let settings: AVCapturePhotoSettings
    let includesRaw: Bool
    let includesProcessed: Bool
}

enum PhotoSettingsFactory {
    /// iPhone 13 has Bayer RAW (standard DNG). ProRAW is a Pro-model feature, so it is never requested here.
    static func bayerRawType(for output: AVCapturePhotoOutput) -> OSType? {
        output.availableRawPhotoPixelFormatTypes.first { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }
    }

    static func processedFormat(for output: AVCapturePhotoOutput) -> [String: Any] {
        if output.availablePhotoCodecTypes.contains(.hevc) {
            return [AVVideoCodecKey: AVVideoCodecType.hevc]
        }
        return [AVVideoCodecKey: AVVideoCodecType.jpeg]
    }

    static func make(for output: AVCapturePhotoOutput, format: PhotoFormat) -> PhotoSettingsPlan {
        let processed = processedFormat(for: output)

        if format.wantsRaw, let rawType = bayerRawType(for: output) {
            let settings: AVCapturePhotoSettings
            if format.wantsProcessed {
                settings = AVCapturePhotoSettings(rawPixelFormatType: rawType, processedFormat: processed)
            } else {
                settings = AVCapturePhotoSettings(rawPixelFormatType: rawType)
            }
            // RAW capture only supports the fastest pipeline.
            settings.photoQualityPrioritization = .speed
            return PhotoSettingsPlan(settings: settings, includesRaw: true, includesProcessed: format.wantsProcessed)
        }

        let settings = AVCapturePhotoSettings(format: processed)
        if output.maxPhotoQualityPrioritization.rawValue >= AVCapturePhotoOutput.QualityPrioritization.balanced.rawValue {
            settings.photoQualityPrioritization = .balanced
        }
        return PhotoSettingsPlan(settings: settings, includesRaw: false, includesProcessed: true)
    }
}

// MARK: - Collects the RAW and processed halves of one capture

final class PhotoResultCollector {
    private let lock = NSLock()
    private var raw: [Int64: Data] = [:]
    private var processed: [Int64: Data] = [:]

    func add(photo: AVCapturePhoto, id: Int64) {
        guard let data = photo.fileDataRepresentation() else { return }
        lock.lock()
        defer { lock.unlock() }
        if photo.isRawPhoto {
            raw[id] = data
        } else {
            processed[id] = data
        }
    }

    func take(id: Int64) -> (raw: Data?, processed: Data?) {
        lock.lock()
        defer { lock.unlock() }
        let result = (raw: raw[id], processed: processed[id])
        raw[id] = nil
        processed[id] = nil
        return result
    }
}

// MARK: - Saving (Photos first, Files as a safety net)

enum PhotoSaver {
    enum Outcome {
        case photos
        case files
        case failed
    }

    static func makeBaseName() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss_SSS"
        return "CU_" + f.string(from: Date())
    }

    private static func isJPEG(_ data: Data) -> Bool {
        data.count > 2 && data[data.startIndex] == 0xFF && data[data.startIndex + 1] == 0xD8
    }

    static func save(raw: Data?, processed: Data?, baseName: String, completion: @escaping (Outcome) -> Void) {
        guard raw != nil || processed != nil else {
            completion(.failed)
            return
        }

        let processedExt = (processed.map { isJPEG($0) } ?? false) ? "jpg" : "heic"

        PHPhotoLibrary.shared().performChanges({
            let request = PHAssetCreationRequest.forAsset()

            if let processed {
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = "\(baseName).\(processedExt)"
                request.addResource(with: .photo, data: processed, options: options)

                if let raw {
                    let rawOptions = PHAssetResourceCreationOptions()
                    rawOptions.uniformTypeIdentifier = AVFileType.dng.rawValue
                    rawOptions.originalFilename = "\(baseName).dng"
                    request.addResource(with: .alternatePhoto, data: raw, options: rawOptions)
                }
            } else if let raw {
                let rawOptions = PHAssetResourceCreationOptions()
                rawOptions.uniformTypeIdentifier = AVFileType.dng.rawValue
                rawOptions.originalFilename = "\(baseName).dng"
                request.addResource(with: .photo, data: raw, options: rawOptions)
            }
        }, completionHandler: { ok, error in
            if ok {
                completion(.photos)
                return
            }
            DebugLog.log("Photos save failed: \(error?.localizedDescription ?? "unknown") — trying Files")
            completion(saveToFiles(raw: raw, processed: processed, baseName: baseName, processedExt: processedExt) ? .files : .failed)
        })
    }

    /// Files > On My iPhone > Reel > RAW  (UIFileSharingEnabled is on)
    private static func saveToFiles(raw: Data?, processed: Data?, baseName: String, processedExt: String) -> Bool {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return false }
        let dir = docs.appendingPathComponent("RAW", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let raw {
                try raw.write(to: dir.appendingPathComponent("\(baseName).dng"), options: .atomic)
            }
            if let processed {
                try processed.write(to: dir.appendingPathComponent("\(baseName).\(processedExt)"), options: .atomic)
            }
            return true
        } catch {
            DebugLog.log("Files photo fallback failed: \(error.localizedDescription)")
            return false
        }
    }
}

// MARK: - Free space guard

enum StorageGuard {
    static func freeBytes() -> Int64? {
        guard let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
              let vals = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let bytes = vals.volumeAvailableCapacityForImportantUsage else { return nil }
        return bytes
    }
}
