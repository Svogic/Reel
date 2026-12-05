import AVFoundation
import CoreMedia
import CoreVideo
import Photos
import SwiftUI
import UIKit
import VideoToolbox

// MARK: - Display Layer Sink for Live LUT / Zebra / False Color Preview

final class DisplaySink {
    private let lock = NSLock()
    private weak var layer: AVSampleBufferDisplayLayer?

    func attach(_ l: AVSampleBufferDisplayLayer?) {
        lock.lock(); layer = l; lock.unlock()
    }

    func enqueue(_ pb: CVPixelBuffer, pts: CMTime) {
        lock.lock(); let l = layer; lock.unlock()
        guard let l else { return }
        var desc: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &desc) == noErr,
              let fmt = desc else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil,
            imageBuffer: pb,
            formatDescription: fmt,
            sampleTiming: &timing,
            sampleBufferOut: &sb
        ) == noErr, let sample = sb else { return }

        if let arr = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }

        if l.status == .failed { l.flush() }
        if l.isReadyForMoreMediaData {
            l.enqueue(sample)
        }
    }

    func clear() {
        lock.lock(); let l = layer; lock.unlock()
        DispatchQueue.main.async { l?.flushAndRemoveImage() }
    }
}

// MARK: - Manual Camera Controller (ISO, Shutter/Angle, WB Kelvin, Focus, EV, Zoom, Torch)

final class ManualController: ObservableObject {
    @Published var autoExposure = true
    @Published var autoWB = true
    @Published var autoFocus = true

    @Published var iso: Float = 100
    @Published var minISO: Float = 50
    @Published var maxISO: Float = 3200

    @Published var shutterSec: Double = 1.0 / 60.0
    @Published var minShutterSec: Double = 1.0 / 8000.0
    @Published var maxShutterSec: Double = 1.0 / 24.0
    @Published var shutterAngle: ShutterAngle = .off

    @Published var kelvin: Float = 5600
    @Published var tint: Float = 0
    @Published var focusPos: Float = 0.85
    @Published var evBias: Float = 0
    @Published var zoom: CGFloat = 1.0
    @Published var hasTorch = false
    @Published var torchOn = false

    private weak var device: AVCaptureDevice?
    private let queue = DispatchQueue(label: "logcampro.manual", qos: .userInteractive)
    private var pinchBaseZoom: CGFloat = 1.0
    var activeFPS: Int = 30

    func bind(to dev: AVCaptureDevice, fps: Int, longExposure: Bool = false) {
        self.device = dev
        self.activeFPS = fps
        let fMinISO = dev.activeFormat.minISO
        let fMaxISO = min(dev.activeFormat.maxISO, 6400)
        let fMinDur = CMTimeGetSeconds(dev.activeFormat.minExposureDuration)
        // Video is limited by the frame rate; stills can use much longer exposures (up to 1 s).
        let durationCap = longExposure ? 1.0 : 1.0 / Double(max(fps, 24))
        let fMaxDur = min(CMTimeGetSeconds(dev.activeFormat.maxExposureDuration), durationCap)
        let torch = dev.hasTorch
        DispatchQueue.main.async {
            self.minISO = fMinISO
            self.maxISO = fMaxISO
            self.minShutterSec = max(1.0 / 16000.0, fMinDur)
            self.maxShutterSec = max(self.minShutterSec * 2, fMaxDur)
            if self.autoExposure {
                self.iso = min(max(dev.iso, fMinISO), fMaxISO)
                self.shutterSec = min(max(CMTimeGetSeconds(dev.exposureDuration), self.minShutterSec), self.maxShutterSec)
            } else {
                // Keep the person's manual values when the format changes underneath them.
                self.iso = min(max(self.iso, fMinISO), fMaxISO)
                self.shutterSec = min(max(self.shutterSec, self.minShutterSec), self.maxShutterSec)
            }
            self.hasTorch = torch
            self.torchOn = dev.torchMode == .on
            self.zoom = dev.videoZoomFactor
            self.pinchBaseZoom = dev.videoZoomFactor
            self.evBias = dev.exposureTargetBias

            // Changing the active format makes AVFoundation fall back to automatic modes.
            // Re-apply whatever the UI says is manual so the screen and the camera never disagree.
            if !self.autoExposure {
                if self.shutterAngle != .off {
                    self.applyShutterAngle()
                } else {
                    self.applyManualExposure()
                }
            }
            if !self.autoWB { self.applyManualWB() }
            if !self.autoFocus { self.applyManualFocus() }
        }
    }

    func setEV(_ val: Float) {
        evBias = val
        guard let dev = device else { return }
        queue.async {
            do {
                try dev.lockForConfiguration()
                defer { dev.unlockForConfiguration() }
                let clamped = min(max(val, dev.minExposureTargetBias), dev.maxExposureTargetBias)
                dev.setExposureTargetBias(clamped, completionHandler: nil)
            } catch {}
        }
    }

    func toggleAutoExposure() {
        autoExposure.toggle()
        if autoExposure {
            shutterAngle = .off
            guard let dev = device else { return }
            queue.async {
                do {
                    try dev.lockForConfiguration()
                    defer { dev.unlockForConfiguration() }
                    if dev.isExposureModeSupported(.continuousAutoExposure) {
                        dev.exposureMode = .continuousAutoExposure
                    }
                } catch {}
            }
        } else {
            applyManualExposure()
        }
    }

    func cycleShutterAngle() {
        shutterAngle = shutterAngle.next
        if shutterAngle != .off {
            autoExposure = false
            applyShutterAngle()
        }
    }

    func applyShutterAngle() {
        guard shutterAngle != .off else { return }
        let target = (Double(shutterAngle.rawValue) / 360.0) / Double(max(activeFPS, 24))
        shutterSec = min(max(target, minShutterSec), maxShutterSec)
        applyManualExposure()
    }

    func setISO(_ val: Float) {
        iso = val
        autoExposure = false
        applyManualExposure()
    }

    func setShutter(_ sec: Double) {
        shutterSec = sec
        shutterAngle = .off
        autoExposure = false
        applyManualExposure()
    }

    private func applyManualExposure() {
        guard let dev = device else { return }
        let targetISO = min(max(iso, dev.activeFormat.minISO), dev.activeFormat.maxISO)
        let targetDur = CMTime(seconds: shutterSec, preferredTimescale: 1_000_000_000)
        queue.async {
            do {
                try dev.lockForConfiguration()
                defer { dev.unlockForConfiguration() }
                guard dev.isExposureModeSupported(.custom) else { return }
                var d = targetDur
                if CMTimeCompare(d, dev.activeFormat.minExposureDuration) < 0 { d = dev.activeFormat.minExposureDuration }
                if CMTimeCompare(d, dev.activeFormat.maxExposureDuration) > 0 { d = dev.activeFormat.maxExposureDuration }
                dev.setExposureModeCustom(duration: d, iso: targetISO, completionHandler: nil)
            } catch {}
        }
    }

    func toggleAutoWB() {
        autoWB.toggle()
        guard let dev = device else { return }
        if autoWB {
            queue.async {
                do {
                    try dev.lockForConfiguration()
                    defer { dev.unlockForConfiguration() }
                    if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                        dev.whiteBalanceMode = .continuousAutoWhiteBalance
                    }
                } catch {}
            }
        } else {
            applyManualWB()
        }
    }

    func setKelvin(_ k: Float) {
        kelvin = k
        autoWB = false
        applyManualWB()
    }

    private func applyManualWB() {
        guard let dev = device else { return }
        let k = kelvin
        let t = tint
        queue.async {
            do {
                try dev.lockForConfiguration()
                defer { dev.unlockForConfiguration() }
                guard dev.isWhiteBalanceModeSupported(.locked) else { return }
                let tt = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: k, tint: t)
                let raw = dev.deviceWhiteBalanceGains(for: tt)
                let maxG = max(1.0, dev.maxWhiteBalanceGain)
                let clamped = AVCaptureDevice.WhiteBalanceGains(
                    redGain: min(max(raw.redGain, 1.0), maxG),
                    greenGain: min(max(raw.greenGain, 1.0), maxG),
                    blueGain: min(max(raw.blueGain, 1.0), maxG)
                )
                dev.setWhiteBalanceModeLocked(with: clamped, completionHandler: nil)
            } catch {}
        }
    }

    func toggleAutoFocus() {
        autoFocus.toggle()
        guard let dev = device else { return }
        if autoFocus {
            queue.async {
                do {
                    try dev.lockForConfiguration()
                    defer { dev.unlockForConfiguration() }
                    if dev.isFocusModeSupported(.continuousAutoFocus) {
                        dev.focusMode = .continuousAutoFocus
                    }
                } catch {}
            }
        } else {
            let cur = dev.lensPosition
            focusPos = (cur > 0.01 && cur <= 1.0) ? cur : 0.85
            applyManualFocus()
        }
    }

    func setFocus(_ pos: Float) {
        focusPos = pos
        autoFocus = false
        applyManualFocus()
    }

    private func applyManualFocus() {
        guard let dev = device else { return }
        let p = min(max(focusPos, 0.0), 1.0)
        queue.async {
            do {
                try dev.lockForConfiguration()
                defer { dev.unlockForConfiguration() }
                guard dev.isFocusModeSupported(.locked) else { return }
                dev.setFocusModeLocked(lensPosition: p, completionHandler: nil)
            } catch {}
        }
    }

    func focus(at devicePoint: CGPoint) {
        guard let dev = device else { return }
        queue.async {
            do {
                try dev.lockForConfiguration()
                defer { dev.unlockForConfiguration() }
                if dev.isFocusPointOfInterestSupported && dev.isFocusModeSupported(.autoFocus) {
                    dev.focusPointOfInterest = devicePoint
                    dev.focusMode = .autoFocus
                }
                if self.autoExposure && dev.isExposurePointOfInterestSupported && dev.isExposureModeSupported(.continuousAutoExposure) {
                    dev.exposurePointOfInterest = devicePoint
                    dev.exposureMode = .continuousAutoExposure
                }
            } catch {}
        }
    }

    func setZoom(_ factor: CGFloat) {
        guard let dev = device else { return }
        let maxZ = min(dev.activeFormat.videoMaxZoomFactor, 6.0)
        let clamped = min(max(factor, 1.0), maxZ)
        DispatchQueue.main.async {
            self.zoom = clamped
            self.pinchBaseZoom = clamped   // otherwise the next pinch jumps back to a stale zoom
        }
        queue.async {
            do {
                try dev.lockForConfiguration()
                defer { dev.unlockForConfiguration() }
                dev.videoZoomFactor = clamped
            } catch {}
        }
    }

    func pinchChanged(_ scale: CGFloat) {
        guard let dev = device else { return }
        let maxZ = min(dev.activeFormat.videoMaxZoomFactor, 6.0)
        let clamped = min(max(pinchBaseZoom * scale, 1.0), maxZ)
        zoom = clamped
        queue.async {
            do {
                try dev.lockForConfiguration()
                defer { dev.unlockForConfiguration() }
                dev.videoZoomFactor = clamped
            } catch {}
        }
    }

    func pinchEnded() {
        pinchBaseZoom = zoom
    }

    func toggleTorch() {
        guard let dev = device, dev.hasTorch else { return }
        let next = !torchOn
        queue.async {
            do {
                try dev.lockForConfiguration()
                defer { dev.unlockForConfiguration() }
                dev.torchMode = next ? .on : .off
                DispatchQueue.main.async { self.torchOn = next }
            } catch {}
        }
    }

    var shutterLabel: String {
        guard shutterSec > 0 else { return "—" }
        let denom = Int(round(1.0 / shutterSec))
        return "1/\(max(1, denom))"
    }
}

// MARK: - Main Cinema Engine

final class LogCameraEngine: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, AVCapturePhotoCaptureDelegate {
    let session = AVCaptureSession()
    let manual = ManualController()
    let motion = MotionService()
    let sink = DisplaySink()

    @Published var lens: CameraLens = .wide
    @Published var isRecording = false
    @Published var elapsedSeconds = 0
    @Published var statusMessage: String?
    @Published var thermalWarning: String?
    @Published var storageInfo = ""
    @Published var activeResLabel = "4K"
    @Published var activeFPS = 30
    @Published var activeIsOpenGate = false
    @Published var is10BitActive = true
    @Published var stats: LumaStats = .empty
    @Published var waveformImage: UIImage?
    @Published var audioLevel: Float = 0
    @Published var permissionDenied = false
    @Published var rawAvailable = false
    @Published var shutterFlashTick = 0

    @Published var captureMode: CaptureMode = .video {
        didSet {
            Defaults.set(captureMode.rawValue, "lcp_captureMode")
            reconfigureFormat()
            refreshStorageInfo()
        }
    }
    @Published var photoFormat: PhotoFormat = (PhotoFormat(rawValue: Defaults.int("lcp_photoFormat", 0)) ?? .heif) {
        didSet {
            Defaults.set(photoFormat.rawValue, "lcp_photoFormat")
            refreshStorageInfo()
        }
    }

    // Persisted Pro Settings
    @Published var profile: ColorProfile = (ColorProfile(rawValue: Defaults.int("lcp_profile", 0)) ?? .appleLog) {
        didSet {
            Defaults.set(profile.rawValue, "lcp_profile")
            captureQueue.async { self.metal?.profile = self.profile }
        }
    }
    @Published var resolution: VideoResolution = (VideoResolution(rawValue: Defaults.int("lcp_res", 0)) ?? .uhd4K) {
        didSet { Defaults.set(resolution.rawValue, "lcp_res"); reconfigureFormat(); refreshStorageInfo() }
    }
    @Published var fps: Int = min(60, max(24, Defaults.int("lcp_fps", 30))) {
        didSet { Defaults.set(fps, "lcp_fps"); reconfigureFormat(); refreshStorageInfo() }
    }
    @Published var bitrate: VideoBitrate = (VideoBitrate(rawValue: Defaults.int("lcp_bitrate", 1)) ?? .high) {
        didSet { Defaults.set(bitrate.rawValue, "lcp_bitrate"); refreshStorageInfo() }
    }
    @Published var hardwareStab: HardwareStabMode = (HardwareStabMode(rawValue: Defaults.int("lcp_hwStab", 1)) ?? .standard) {
        didSet { Defaults.set(hardwareStab.rawValue, "lcp_hwStab"); reconfigureFormat() }
    }
    @Published var softStab: SoftStabMode = (SoftStabMode(rawValue: Defaults.int("lcp_softStab", 0)) ?? .off) {
        didSet {
            Defaults.set(softStab.rawValue, "lcp_softStab")
            captureQueue.async { self.gyroStab.mode = self.softStab }
        }
    }
    @Published var monitorMode: MonitorMode = (MonitorMode(rawValue: Defaults.int("lcp_mon", 0)) ?? .off) {
        didSet {
            Defaults.set(monitorMode.rawValue, "lcp_mon")
            stateLock.lock(); monitorMirror = monitorMode; stateLock.unlock()
            if monitorMode == .off { sink.clear() }
        }
    }
    @Published var bakeLUT: Bool = Defaults.bool("lcp_bakeLUT", false) {
        didSet {
            Defaults.set(bakeLUT, "lcp_bakeLUT")
            captureQueue.async { self.metal?.bakeLUT = self.bakeLUT }
        }
    }
    @Published var selectedLUTIndex: Int = Defaults.int("lcp_lutIdx", 0) {
        didSet { Defaults.set(selectedLUTIndex, "lcp_lutIdx"); loadActiveLUT() }
    }
    @Published var exposureStops: Float = Float(Defaults.double("lcp_expStops", 0.0)) {
        didSet {
            Defaults.set(Double(exposureStops), "lcp_expStops")
            captureQueue.async { self.metal?.exposureStops = self.exposureStops }
        }
    }
    @Published var zebraThreshold: Float = Float(Defaults.double("lcp_zebra", 0.95)) {
        didSet {
            Defaults.set(Double(zebraThreshold), "lcp_zebra")
            captureQueue.async { self.metal?.zebraThreshold = self.zebraThreshold }
        }
    }
    @Published var anamorphic: AnamorphicFactor = (AnamorphicFactor(rawValue: Defaults.int("lcp_anamorphic", 0)) ?? .none) {
        didSet { Defaults.set(anamorphic.rawValue, "lcp_anamorphic") }
    }
    @Published var frameGuide: FrameGuide = (FrameGuide(rawValue: Defaults.int("lcp_guide", 0)) ?? .off) {
        didSet { Defaults.set(frameGuide.rawValue, "lcp_guide") }
    }
    @Published var afRange: AFRangeMode = (AFRangeMode(rawValue: Defaults.int("lcp_afRange", 0)) ?? .auto) {
        didSet { Defaults.set(afRange.rawValue, "lcp_afRange"); reconfigureFormat() }
    }
    @Published var micOn: Bool = Defaults.bool("lcp_mic", true) {
        didSet { Defaults.set(micOn, "lcp_mic") }
    }
    @Published var gyroLogEnabled: Bool = Defaults.bool("lcp_gyroLog", true) {
        didSet { Defaults.set(gyroLogEnabled, "lcp_gyroLog") }
    }
    @Published var bypassDistortion: Bool = Defaults.bool("lcp_rawFisheye", false) {
        didSet { Defaults.set(bypassDistortion, "lcp_rawFisheye"); reconfigureFormat() }
    }
    @Published var instantAF: Bool = Defaults.bool("lcp_instantAF", false) {
        didSet { Defaults.set(instantAF, "lcp_instantAF"); reconfigureFormat() }
    }
    @Published var blockTapAFWhileRec: Bool = Defaults.bool("lcp_blockTapAF", true) {
        didSet { Defaults.set(blockTapAFWhileRec, "lcp_blockTapAF") }
    }
    @Published var allIntraCrispFrames: Bool = Defaults.bool("lcp_allIntra", false) {
        didSet { Defaults.set(allIntraCrispFrames, "lcp_allIntra"); refreshStorageInfo() }
    }
    @Published var showCrosshair: Bool = Defaults.bool("lcp_crosshair", false) {
        didSet { Defaults.set(showCrosshair, "lcp_crosshair") }
    }

    var activeLUTName: String {
        let list = LUTLibrary.shared.luts
        guard !list.isEmpty else { return "LUT" }
        return list[min(selectedLUTIndex, list.count - 1)].name
    }

    // Internal queues & pipeline
    private let sessionQueue = DispatchQueue(label: "logcampro.session", qos: .userInitiated)
    private let captureQueue = DispatchQueue(label: "logcampro.capture", qos: .userInteractive)
    private let stateLock = NSLock()
    private var monitorMirror: MonitorMode = .off
    private var isConfigured = false
    private var isActive = false

    private var videoDevice: AVCaptureDevice?
    private var videoInput: AVCaptureDeviceInput?
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private let photoOutput = AVCapturePhotoOutput()
    private let photoCollector = PhotoResultCollector()
    private var sessionObservers: [NSObjectProtocol] = []
    private let metal = LogMetalEngine()
    private let gyroStab = GyroStabilizer()

    // Writer state (captureQueue only)
    private var writer: AVAssetWriter?
    private var videoWriterInput: AVAssetWriterInput?
    private var audioWriterInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var writerURL: URL?
    private var writerStarted = false
    private var writerStartPTS = CMTime.invalid
    private var writerLastPTS = CMTime.invalid
    private var recordingProfile: ColorProfile = .appleLog
    private var recordingBakedLUT = false
    private var recordingFileBase = ""
    private var recordingGyroT0: Double?
    private var isWritingFlag = false

    private var monitorPool: CVPixelBufferPool?
    private var monitorPoolSize: (Int, Int) = (0, 0)
    private var scopeTick = 0
    private var timer: Timer?
    private var recStartTime: Date?
    private var thermalObserver: NSObjectProtocol?
    private var lastToggle = Date.distantPast
    private var countdownTimer: Timer?

    /// Seconds to wait before a recording starts (0 = immediately). Handy for tripod and gimbal shots.
    @Published var startDelay: Int = Defaults.int("lcp_startDelay", 0) {
        didSet { Defaults.set(startDelay, "lcp_startDelay") }
    }
    @Published var countdown: Int?
    private let haptic = UIImpactFeedbackGenerator(style: .medium)

    override init() {
        super.init()
        monitorMirror = monitorMode
        metal?.profile = profile
        metal?.bakeLUT = bakeLUT
        metal?.exposureStops = exposureStops
        metal?.zebraThreshold = zebraThreshold
        gyroStab.mode = softStab
        loadActiveLUT()
        refreshStorageInfo()
        updateThermalState()
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.updateThermalState()
        }
        installSessionObservers()
    }

    deinit {
        if let obs = thermalObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        sessionObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    /// Phone calls, FaceTime, Siri and "media services were reset" all interrupt the camera.
    /// Without this the preview froze until the app was restarted.
    private func installSessionObservers() {
        let nc = NotificationCenter.default

        sessionObservers.append(nc.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: .main
        ) { [weak self] note in
            guard let self else { return }
            let err = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            DebugLog.log("Session runtime error: \(err?.localizedDescription ?? "unknown")")
            if self.isRecording { self.stopRecording() }
            self.sessionQueue.async {
                if self.isActive, !self.session.isRunning {
                    self.session.startRunning()
                }
            }
        })

        sessionObservers.append(nc.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            DebugLog.log("Session interrupted")
            if self.isRecording {
                self.stopRecording()
                self.showStatus("Recording saved — camera was interrupted")
            }
        })

        sessionObservers.append(nc.addObserver(
            forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: .main
        ) { [weak self] _ in
            DebugLog.log("Session interruption ended")
            self?.statusMessage = nil
        })
    }

    // MARK: - Lifecycle

    func start() {
        motion.start()
        sessionQueue.async { self.isActive = true }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { _ in }
        AVCaptureDevice.requestAccess(for: .audio) { _ in
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async { self.permissionDenied = !granted }
                guard granted else {
                    return
                }
                self.sessionQueue.async {
                    guard self.isActive else { return }
                    if !self.isConfigured {
                        self.configureSessionOnQueue()
                    }
                    if !self.session.isRunning {
                        self.session.startRunning()
                    }
                }
            }
        }
    }

    func stop() {
        motion.stop()
        cancelCountdown()
        if isRecording { stopRecording() }
        sessionQueue.async {
            self.isActive = false
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    func selectLensOrZoom(lens targetLens: CameraLens, zoomFactor: CGFloat) {
        guard !isRecording else { return }
        if targetLens == lens {
            manual.setZoom(zoomFactor)
            return
        }
        lens = targetLens
        sessionQueue.async {
            self.switchDeviceOnQueue(to: targetLens, initialZoom: zoomFactor)
        }
    }

    func cycleProfile() {
        guard !isRecording else { return }
        profile = profile.next
        haptic.impactOccurred()
        showStatus(profile.label)
    }

    func cycleMonitor() {
        monitorMode = monitorMode.next
        haptic.impactOccurred()
    }

    func cycleLUT() {
        let count = LUTLibrary.shared.luts.count
        guard count > 0 else { return }
        selectedLUTIndex = (selectedLUTIndex + 1) % count
        haptic.impactOccurred()
        showStatus("LUT: \(activeLUTName)")
    }

    func loadActiveLUT() {
        guard let m = metal else { return }
        let list = LUTLibrary.shared.luts
        guard !list.isEmpty else { return }
        let entry = list[min(selectedLUTIndex, list.count - 1)]
        captureQueue.async {
            if let loaded = LUTLibrary.shared.makeTexture(for: entry, device: m.device) {
                m.lutTexture = loaded.texture
                m.lutSize = loaded.size
            }
        }
    }

    // MARK: - Session Configuration (Tuned for iPhone 13)

    private func configureSessionOnQueue() {
        session.beginConfiguration()
        session.sessionPreset = .inputPriority
        session.automaticallyConfiguresCaptureDeviceForWideColor = false

        guard let dev = lens.device ?? CameraLens.wide.device,
              let input = try? AVCaptureDeviceInput(device: dev),
              session.canAddInput(input) else {
            session.commitConfiguration()
            showStatus("Camera unavailable")
            return
        }
        session.addInput(input)
        videoDevice = dev
        videoInput = input

        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
           let mic = AVCaptureDevice.default(for: .audio),
           let micIn = try? AVCaptureDeviceInput(device: mic),
           session.canAddInput(micIn) {
            session.addInput(micIn)
            audioOutput.setSampleBufferDelegate(self, queue: captureQueue)
            if session.canAddOutput(audioOutput) { session.addOutput(audioOutput) }
        }

        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: captureQueue)
        if session.canAddOutput(videoOutput) {
            session.addOutput(videoOutput)
        }

        applyBestFormatOnQueue()
        session.commitConfiguration()
        isConfigured = true
        refreshRawAvailabilityOnQueue()
    }

    private func switchDeviceOnQueue(to newLens: CameraLens, initialZoom: CGFloat) {
        guard let dev = newLens.device, let newIn = try? AVCaptureDeviceInput(device: dev) else {
            showStatus("\(newLens.rawValue) unavailable")
            let current = videoDevice
            let revert: CameraLens
            if current?.position == .front {
                revert = .front
            } else if current?.deviceType == .builtInUltraWideCamera {
                revert = .ultraWide
            } else {
                revert = .wide
            }
            DispatchQueue.main.async { self.lens = revert }
            return
        }
        session.beginConfiguration()
        let oldInput = videoInput
        if let oldInput { session.removeInput(oldInput) }
        if session.canAddInput(newIn) {
            session.addInput(newIn)
            videoInput = newIn
            videoDevice = dev
        } else if let oldInput, session.canAddInput(oldInput) {
            // Never leave the session without a camera input if the switch is refused.
            session.addInput(oldInput)
            let oldDevice = oldInput.device
            let fallbackLens: CameraLens
            if oldDevice.position == .front {
                fallbackLens = .front
            } else if oldDevice.deviceType == .builtInUltraWideCamera {
                fallbackLens = .ultraWide
            } else {
                fallbackLens = .wide
            }
            DispatchQueue.main.async { self.lens = fallbackLens }
            showStatus("\(newLens.rawValue) unavailable")
        }
        applyBestFormatOnQueue()
        session.commitConfiguration()
        sink.clear()
        manual.setZoom(initialZoom)
        refreshRawAvailabilityOnQueue()
    }

    private func reconfigureFormat() {
        guard !isRecording else { return }
        sessionQueue.async {
            guard self.isConfigured else { return }
            self.session.beginConfiguration()
            self.applyBestFormatOnQueue()
            self.session.commitConfiguration()
            self.refreshRawAvailabilityOnQueue()
        }
    }

    private func applyBestFormatOnQueue() {
        guard let dev = videoDevice else { return }

        // Photo mode uses the system photo format (12MP, RAW-capable); video mode keeps the custom formats below.
        syncPhotoOutputOnQueue(attach: captureMode == .photo)
        if captureMode == .photo {
            applyPhotoFormatOnQueue(dev)
            return
        }
        if session.sessionPreset != .inputPriority {
            session.sessionPreset = .inputPriority
        }

        let wantFPS = Double(fps)
        let stab = hardwareStab.avMode

        func dimsOf(_ f: AVCaptureDevice.Format) -> (Int32, Int32) {
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return (d.width, d.height)
        }
        func supportsFPS(_ f: AVCaptureDevice.Format, _ rate: Double) -> Bool {
            f.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= rate && rate <= $0.maxFrameRate }
        }
        func prefer(_ list: [AVCaptureDevice.Format]) -> AVCaptureDevice.Format? {
            list.sorted { a, b in
                let aHLG = a.supportedColorSpaces.contains(.HLG_BT2020)
                let bHLG = b.supportedColorSpaces.contains(.HLG_BT2020)
                if aHLG != bHLG { return aHLG }
                let aStab = stab == .off || a.isVideoStabilizationModeSupported(stab)
                let bStab = stab == .off || b.isVideoStabilizationModeSupported(stab)
                if aStab != bStab { return aStab }
                return !a.isVideoBinned && b.isVideoBinned
            }.first
        }

        let targets: [(Int32, Int32, Double, String, Bool)]
        switch resolution {
        case .uhd4K:
            targets = [
                (3840, 2160, wantFPS, "4K", false),
                (3840, 2160, 30, "4K", false),
                (1920, 1080, wantFPS, "1080p", false)
            ]
        case .openGate4K:
            targets = [
                (4032, 3024, wantFPS, "4:3 4K", true),
                (3840, 2880, wantFPS, "4:3 4K", true),
                (1920, 1440, wantFPS, "4:3 HD", true),
                (4032, 3024, 30, "4:3 4K", true),
                (1920, 1440, 30, "4:3 HD", true),
                (3840, 2160, wantFPS, "4K", false)
            ]
        case .hd1080p:
            targets = [
                (1920, 1080, wantFPS, "1080p", false),
                (1920, 1080, 30, "1080p", false)
            ]
        }

        var chosen: AVCaptureDevice.Format?
        var effFPS = fps
        var resTag = resolution.shortLabel
        var openGate = false

        for t in targets {
            let matches = dev.formats.filter { f in
                let d = dimsOf(f)
                return d.0 == t.0 && d.1 == t.1 && supportsFPS(f, t.2)
            }
            if let f = prefer(matches) {
                chosen = f
                effFPS = Int(t.2)
                resTag = t.3
                openGate = t.4
                break
            }
        }

        guard let format = chosen else {
            showStatus("Format unavailable on \(lens.rawValue)")
            return
        }

        let wantHLG = format.supportedColorSpaces.contains(.HLG_BT2020)
        do {
            try dev.lockForConfiguration()
            defer { dev.unlockForConfiguration() }

            dev.activeVideoMinFrameDuration = .invalid
            dev.activeVideoMaxFrameDuration = .invalid
            if dev.activeFormat.supportedColorSpaces.contains(.sRGB) {
                dev.activeColorSpace = .sRGB
            }
            dev.activeFormat = format

            let rate = Double(effFPS)
            if let range = format.videoSupportedFrameRateRanges.first(where: { $0.minFrameRate <= rate && rate <= $0.maxFrameRate }) {
                var dur = CMTime(value: 1, timescale: CMTimeScale(effFPS))
                if CMTimeCompare(dur, range.minFrameDuration) < 0 { dur = range.minFrameDuration }
                if CMTimeCompare(dur, range.maxFrameDuration) > 0 { dur = range.maxFrameDuration }
                dev.activeVideoMinFrameDuration = dur
                dev.activeVideoMaxFrameDuration = dur
            }

            if wantHLG {
                dev.activeColorSpace = .HLG_BT2020
            } else if format.supportedColorSpaces.contains(.sRGB) {
                dev.activeColorSpace = .sRGB
            }

            if dev.isGeometricDistortionCorrectionSupported {
                dev.isGeometricDistortionCorrectionEnabled = !bypassDistortion
            }
            if dev.isSmoothAutoFocusSupported {
                dev.isSmoothAutoFocusEnabled = !instantAF
            }
            if dev.isAutoFocusRangeRestrictionSupported {
                dev.autoFocusRangeRestriction = afRange.avValue
            }

            let pixFmt: OSType = wantHLG ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pixFmt]

            if let conn = videoOutput.connection(with: .video) {
                if conn.isVideoRotationAngleSupported(90) { conn.videoRotationAngle = 90 }
                if conn.isVideoMirroringSupported { conn.isVideoMirrored = (lens == .front) }
                if conn.isVideoStabilizationSupported {
                    conn.preferredVideoStabilizationMode = format.isVideoStabilizationModeSupported(stab) ? stab : .off
                }
            }

            manual.bind(to: dev, fps: effFPS)
            DispatchQueue.main.async {
                self.is10BitActive = wantHLG
                self.activeResLabel = resTag
                self.activeFPS = effFPS
                self.activeIsOpenGate = openGate
            }
            if effFPS != fps {
                showStatus("\(lens.rawValue) max is \(resTag) \(effFPS)fps")
            }
        } catch {
            DebugLog.log("Format lock error: \(error.localizedDescription)")
        }
    }

    // MARK: - Photo mode (12MP HEIF / RAW DNG)

    /// The photo output is only attached in Photo mode so the proven 4K60 video pipeline stays untouched.
    private func syncPhotoOutputOnQueue(attach: Bool) {
        let attached = session.outputs.contains(photoOutput)
        if attach && !attached {
            if session.canAddOutput(photoOutput) {
                session.addOutput(photoOutput)
                photoOutput.maxPhotoQualityPrioritization = .quality
            } else {
                DebugLog.log("Could not attach photo output")
            }
        } else if !attach && attached {
            session.removeOutput(photoOutput)
        }
    }

    private func applyPhotoFormatOnQueue(_ dev: AVCaptureDevice) {
        if session.canSetSessionPreset(.photo) {
            session.sessionPreset = .photo
        }

        do {
            try dev.lockForConfiguration()
            defer { dev.unlockForConfiguration() }

            dev.activeVideoMinFrameDuration = .invalid
            dev.activeVideoMaxFrameDuration = .invalid
            if dev.activeFormat.supportedColorSpaces.contains(.sRGB) {
                dev.activeColorSpace = .sRGB
            }
            if dev.isGeometricDistortionCorrectionSupported {
                dev.isGeometricDistortionCorrectionEnabled = !bypassDistortion
            }
            if dev.isSmoothAutoFocusSupported {
                dev.isSmoothAutoFocusEnabled = !instantAF
            }
            if dev.isAutoFocusRangeRestrictionSupported {
                dev.autoFocusRangeRestriction = afRange.avValue
            }
        } catch {
            DebugLog.log("Photo format lock error: \(error.localizedDescription)")
        }

        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ]
        if let conn = videoOutput.connection(with: .video) {
            if conn.isVideoRotationAngleSupported(90) { conn.videoRotationAngle = 90 }
            if conn.isVideoMirroringSupported { conn.isVideoMirrored = (lens == .front) }
            if conn.isVideoStabilizationSupported { conn.preferredVideoStabilizationMode = .off }
        }
        if let pConn = photoOutput.connection(with: .video) {
            if pConn.isVideoRotationAngleSupported(90) { pConn.videoRotationAngle = 90 }
            if pConn.isVideoMirroringSupported { pConn.isVideoMirrored = (lens == .front) }
        }

        manual.bind(to: dev, fps: 30, longExposure: true)
        DispatchQueue.main.async {
            self.is10BitActive = false
            self.activeResLabel = "12MP"
            self.activeFPS = 30
            self.activeIsOpenGate = true   // 4:3 preview, shown fully (no crop)
        }
    }

    /// RAW availability depends on the active camera and only becomes accurate after the session commits.
    private func refreshRawAvailabilityOnQueue() {
        let available = captureMode == .photo
            && lens != .front
            && session.outputs.contains(photoOutput)
            && PhotoSettingsFactory.bayerRawType(for: photoOutput) != nil
        DispatchQueue.main.async { self.rawAvailable = available }
    }

    func cyclePhotoFormat() {
        guard captureMode == .photo else { return }
        photoFormat = photoFormat.next
        CUHaptics.tap()
        if photoFormat.wantsRaw && !rawAvailable {
            showStatus(lens == .front ? "RAW isn't available on the selfie camera" : "RAW isn't available on this camera")
        } else {
            showStatus(photoFormat.label)
        }
    }

    func capturePhoto() {
        guard captureMode == .photo, !isRecording else { return }
        if let free = StorageGuard.freeBytes(), free < 80_000_000 {
            showStatus("Not enough free storage")
            CUHaptics.warning()
            return
        }

        CUHaptics.press()
        let format = photoFormat
        let isFront = (lens == .front)
        let zoomed = manual.zoom > 1.05

        sessionQueue.async {
            guard self.session.isRunning, self.session.outputs.contains(self.photoOutput) else {
                self.showStatus("Camera isn't ready yet")
                return
            }
            if let conn = self.photoOutput.connection(with: .video) {
                if conn.isVideoRotationAngleSupported(90) { conn.videoRotationAngle = 90 }
                if conn.isVideoMirroringSupported { conn.isVideoMirrored = isFront }
            }

            let plan = PhotoSettingsFactory.make(for: self.photoOutput, format: format)
            if format.wantsRaw && !plan.includesRaw {
                self.showStatus(isFront ? "No RAW on the selfie camera — shooting HEIF" : "RAW isn't available here — shooting HEIF")
            } else if plan.includesRaw && zoomed {
                self.showStatus("RAW saves the full frame (no digital zoom)")
            }
            self.photoOutput.capturePhoto(with: plan.settings, delegate: self)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        DispatchQueue.main.async { self.shutterFlashTick += 1 }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error {
            DebugLog.log("Photo processing error: \(error.localizedDescription)")
            return
        }
        photoCollector.add(photo: photo, id: photo.resolvedSettings.uniqueID)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        let result = photoCollector.take(id: resolvedSettings.uniqueID)
        guard result.raw != nil || result.processed != nil else {
            if let error { DebugLog.log("Photo capture error: \(error.localizedDescription)") }
            showStatus("Couldn't take that photo — try again")
            return
        }

        let hasRaw = result.raw != nil
        let hasProcessed = result.processed != nil
        PhotoSaver.save(raw: result.raw, processed: result.processed, baseName: PhotoSaver.makeBaseName()) { outcome in
            self.refreshStorageInfo()
            switch outcome {
            case .photos:
                CUHaptics.success()
                if hasRaw && hasProcessed { self.showStatus("Saved RAW + HEIF") }
                else if hasRaw { self.showStatus("Saved RAW (DNG)") }
                else { self.showStatus("Photo saved") }
            case .files:
                self.showStatus("Saved to Files › Reel › RAW")
            case .failed:
                self.showStatus("Couldn't save the photo")
            }
        }
    }

    // MARK: - Recording (10-bit HEVC Main10)

    func toggleRecording() {
        // Ignore a double tap so two writers never start at once.
        let now = Date()
        guard now.timeIntervalSince(lastToggle) > 0.6 else { return }
        lastToggle = now
        haptic.impactOccurred()
        if isRecording {
            stopRecording()
        } else if countdown != nil {
            cancelCountdown()
        } else if startDelay > 0 {
            beginCountdown()
        } else {
            startRecording()
        }
    }

    private func beginCountdown() {
        countdown = startDelay
        countdownTimer?.invalidate()
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            let next = (self.countdown ?? 1) - 1
            if next <= 0 {
                t.invalidate()
                self.countdownTimer = nil
                self.countdown = nil
                CUHaptics.press()
                self.startRecording()
            } else {
                self.countdown = next
                CUHaptics.tap()
            }
        }
    }

    private func cancelCountdown() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        countdown = nil
    }

    private func startRecording() {
        guard captureMode == .video, let dev = videoDevice else { return }
        if let free = StorageGuard.freeBytes(), free < 300_000_000 {
            showStatus("Not enough free storage to record")
            CUHaptics.warning()
            return
        }
        let dims = CMVideoFormatDescriptionGetDimensions(dev.activeFormat.formatDescription)
        // Portrait rotated output: width = sensor height, height = sensor width
        let outW = Int(dims.height)
        let outH = Int(dims.width)
        let use10Bit = is10BitActive
        let curProfile = profile
        let curBaked = bakeLUT && curProfile.isLogCurve
        let curFPS = activeFPS
        let allIntra = allIntraCrispFrames
        let rawBps = bitrate.bitsPerSecond(width: max(outW, outH), fps: curFPS)
        let bps = allIntra ? min(200_000_000, Int(Double(rawBps) * 1.45)) : rawBps
        let wantMic = micOn && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let wantGyro = gyroLogEnabled

        let base = "\(curProfile.filePrefix)_\(Int(Date().timeIntervalSince1970))"
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(base).mov")
        try? FileManager.default.removeItem(at: fileURL)

        captureQueue.async {
            guard let w = try? AVAssetWriter(outputURL: fileURL, fileType: .mov) else {
                self.showStatus("Writer init failed")
                return
            }

            var compProps: [String: Any] = [
                AVVideoAverageBitRateKey: bps,
                AVVideoExpectedSourceFrameRateKey: curFPS
            ]
            if allIntra {
                // Encode every single frame as an independent full keyframe (like photo-burst / ProRes All-Intra)
                compProps[AVVideoMaxKeyFrameIntervalKey] = 1
                compProps[AVVideoAllowFrameReorderingKey] = false
            }
            if use10Bit {
                compProps[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String
            }

            let colorProps: [String: Any]
            if curProfile == .hlg10Bit && use10Bit {
                colorProps = [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
                ]
            } else if curProfile.isLogCurve && !curBaked && use10Bit {
                colorProps = [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
                ]
            } else {
                colorProps = [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
                ]
            }

            let vSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: outW,
                AVVideoHeightKey: outH,
                AVVideoColorPropertiesKey: colorProps,
                AVVideoCompressionPropertiesKey: compProps
            ]
            let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: vSettings)
            vIn.expectsMediaDataInRealTime = true

            let pixFmt: OSType = use10Bit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: vIn,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: pixFmt,
                    kCVPixelBufferWidthKey as String: outW,
                    kCVPixelBufferHeightKey as String: outH,
                    kCVPixelBufferMetalCompatibilityKey as String: true
                ]
            )
            guard w.canAdd(vIn) else { self.showStatus("Video writer failed"); return }
            w.add(vIn)

            var aIn: AVAssetWriterInput?
            if wantMic {
                let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVNumberOfChannelsKey: 2,
                    AVSampleRateKey: 48000,
                    AVEncoderBitRateKey: 192000
                ])
                ai.expectsMediaDataInRealTime = true
                if w.canAdd(ai) { w.add(ai); aIn = ai }
            }

            guard w.startWriting() else {
                DebugLog.log("startWriting failed: \(w.error?.localizedDescription ?? "?")")
                self.showStatus("Start recording failed")
                return
            }

            self.gyroStab.reset()
            if wantGyro { self.motion.beginLogging() }

            self.writer = w
            self.videoWriterInput = vIn
            self.audioWriterInput = aIn
            self.pixelBufferAdaptor = adaptor
            self.writerURL = fileURL
            self.writerStarted = false
            self.writerStartPTS = .invalid
            self.writerLastPTS = .invalid
            self.recordingProfile = curProfile
            self.recordingBakedLUT = curBaked
            self.recordingFileBase = base
            self.recordingGyroT0 = nil
            self.isWritingFlag = true

            DispatchQueue.main.async {
                self.isRecording = true
                self.elapsedSeconds = 0
                self.recStartTime = Date()
                self.timer?.invalidate()
                self.timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                    guard let self, let start = self.recStartTime else { return }
                    self.elapsedSeconds = Int(Date().timeIntervalSince(start))
                    // Stop cleanly before the disk fills up and corrupts the clip.
                    if self.elapsedSeconds % 2 == 0, let free = StorageGuard.freeBytes(), free < 150_000_000 {
                        CUHaptics.warning()
                        self.showStatus("Stopped: storage almost full")
                        self.stopRecording()
                    }
                }
            }
        }
    }

    private func stopRecording() {
        let saveGyro = gyroLogEnabled
        DispatchQueue.main.async {
            self.timer?.invalidate()
            self.timer = nil
            self.isRecording = false
        }

        captureQueue.async {
            self.isWritingFlag = false
            guard let w = self.writer, let vIn = self.videoWriterInput, let url = self.writerURL else { return }
            let aIn = self.audioWriterInput
            let didStart = self.writerStarted
            let lastPTS = self.writerLastPTS
            let usedProfile = self.recordingProfile
            let baked = self.recordingBakedLUT
            let base = self.recordingFileBase
            let t0 = self.recordingGyroT0
            let gyroSamples = saveGyro ? self.motion.endLogging() : []

            self.writer = nil
            self.videoWriterInput = nil
            self.audioWriterInput = nil
            self.pixelBufferAdaptor = nil
            self.writerURL = nil
            self.writerStarted = false

            guard didStart, lastPTS.isValid else {
                w.cancelWriting()
                try? FileManager.default.removeItem(at: url)
                return
            }

            vIn.markAsFinished()
            aIn?.markAsFinished()
            w.endSession(atSourceTime: lastPTS)
            w.finishWriting {
                guard w.status == .completed else {
                    DebugLog.log("finishWriting failed: \(w.error?.localizedDescription ?? "?")")
                    try? FileManager.default.removeItem(at: url)
                    self.showStatus("Save failed")
                    return
                }

                var gyroSaved = false
                if saveGyro, let t0, !gyroSamples.isEmpty {
                    gyroSaved = self.saveGyroLog(gyroSamples, t0: t0, name: base)
                }

                PHPhotoLibrary.shared().performChanges({
                    PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
                }, completionHandler: { ok, err in
                    self.refreshStorageInfo()
                    if ok {
                        try? FileManager.default.removeItem(at: url)
                        let tag = baked ? "LUT" : usedProfile.shortLabel
                        self.showStatus(gyroSaved ? "Saved 10-bit \(tag) + gyro" : "Saved 10-bit \(tag)")
                    } else {
                        DebugLog.log("Photos save error: \(err?.localizedDescription ?? "?")")
                        if self.saveToFilesFallback(from: url, filename: "\(base).mov") {
                            self.showStatus("Saved to Files/SavedVideos")
                        } else {
                            try? FileManager.default.removeItem(at: url)
                            self.showStatus("Photo Library error")
                        }
                    }
                })
            }
        }
    }

    // MARK: - Sample Buffer Delegate

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === audioOutput {
            updateAudioMeter(sampleBuffer)
            if isWritingFlag, writerStarted, let aIn = audioWriterInput, aIn.isReadyForMoreMediaData,
               let w = writer, w.status == .writing {
                let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                if CMTimeCompare(pts, writerStartPTS) >= 0 {
                    aIn.append(sampleBuffer)
                }
            }
            return
        }

        guard let srcPB = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        // 1. Live Monitor Preview (LUT / Zebras / False Color)
        stateLock.lock(); let mon = monitorMirror; stateLock.unlock()
        if mon != .off, let m = metal, let dstBGRA = dequeueMonitorBuffer(for: srcPB) {
            if m.renderMonitorFrame(src: srcPB, dstBGRA: dstBGRA, mode: mon) {
                sink.enqueue(dstBGRA, pts: pts)
            }
        }

        // 2. Scopes (throttle slightly while recording to maximize 4K60 All-Intra headroom on iPhone 13)
        scopeTick += 1
        let scopeStride = isWritingFlag ? 8 : 4
        if scopeTick % scopeStride == 0 {
            computeScopes(from: srcPB)
        }

        // 3. Video Recording
        guard isWritingFlag, let w = writer, w.status == .writing,
              let vIn = videoWriterInput, let adaptor = pixelBufferAdaptor else { return }

        if !writerStarted {
            w.startSession(atSourceTime: pts)
            writerStarted = true
            writerStartPTS = pts
            recordingGyroT0 = CMTimeGetSeconds(pts)
        }
        if writerLastPTS.isValid, CMTimeCompare(pts, writerLastPTS) <= 0 { return }
        guard vIn.isReadyForMoreMediaData else { return }

        let focal = Float(CVPixelBufferGetWidthOfPlane(srcPB, 0)) * 0.9
        let warp = gyroStab.warp(pts: CMTimeGetSeconds(pts), motion: motion, focalPx: focal)
        let needsShader = (recordingProfile != .hlg10Bit) || (warp != nil)

        if needsShader, let m = metal, let pool = adaptor.pixelBufferPool {
            var dstOpt: CVPixelBuffer?
            if CVPixelBufferPoolCreatePixelBuffer(nil, pool, &dstOpt) == kCVReturnSuccess, let dst = dstOpt {
                if m.process10BitFrame(src: srcPB, dst: dst, warp: warp) {
                    if adaptor.append(dst, withPresentationTime: pts) {
                        writerLastPTS = pts
                    }
                }
            }
        } else {
            if adaptor.append(srcPB, withPresentationTime: pts) {
                writerLastPTS = pts
            }
        }
    }

    // MARK: - Helpers (Monitor Pool, Scopes, Audio, Files, Storage, Thermal)

    private func dequeueMonitorBuffer(for src: CVPixelBuffer) -> CVPixelBuffer? {
        let srcW = CVPixelBufferGetWidth(src)
        let srcH = CVPixelBufferGetHeight(src)
        // Downscale monitor buffer to ~720p width for 60fps zero-heat preview on iPhone 13
        let scale = min(1.0, 720.0 / Double(max(1, min(srcW, srcH))))
        let w = max(64, (Int(Double(srcW) * scale) / 2) * 2)
        let h = max(64, (Int(Double(srcH) * scale) / 2) * 2)

        if monitorPool == nil || monitorPoolSize != (w, h) {
            var pool: CVPixelBufferPool?
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
            monitorPool = pool
            monitorPoolSize = (w, h)
        }
        guard let p = monitorPool else { return nil }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, p, &pb)
        return pb
    }

    private func computeScopes(from pb: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return }

        let w = CVPixelBufferGetWidthOfPlane(pb, 0)
        let h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        let is10Bit = (fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)

        var bins = [Float](repeating: 0, count: 64)
        var total: Float = 0
        var clip: Float = 0
        var shadow: Float = 0

        let stepY = max(1, h / 48)
        let stepX = max(1, w / 64)

        for y in stride(from: 0, to: h, by: stepY) {
            let row = base.advanced(by: y * bpr)
            for x in stride(from: 0, to: w, by: stepX) {
                let norm: Float
                if is10Bit {
                    let raw = row.assumingMemoryBound(to: UInt16.self)[x]
                    norm = max(0, min(1, (Float(raw) / 65535.0 - 0.0625) * 1.164))
                } else {
                    let raw = row.assumingMemoryBound(to: UInt8.self)[x]
                    norm = max(0, min(1, (Float(raw) / 255.0 - 0.0625) * 1.164))
                }
                let bi = min(63, max(0, Int(norm * 63.0)))
                bins[bi] += 1
                total += 1
                if norm > 0.96 { clip += 1 }
                if norm < 0.04 { shadow += 1 }
            }
        }

        if total > 0 {
            let maxBin = max(1, bins.max() ?? 1)
            for i in 0..<64 { bins[i] /= maxBin }
            let newStats = LumaStats(bins: bins, clipFraction: clip / total, shadowFraction: shadow / total)
            DispatchQueue.main.async { self.stats = newStats }
        }
    }

    private func updateAudioMeter(_ sb: CMSampleBuffer) {
        if let fmt = CMSampleBufferGetFormatDescription(sb),
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee {
            guard asbd.mFormatID == kAudioFormatLinearPCM,
                  asbd.mBitsPerChannel == 16,
                  (asbd.mFormatFlags & kAudioFormatFlagIsFloat) == 0 else { return }
        }
        guard let block = CMSampleBufferGetDataBuffer(sb) else { return }
        var length = 0
        var ptr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &ptr) == kCMBlockBufferNoErr,
              let p = ptr, length >= 2 else { return }
        let count = length / 2
        let samples = p.withMemoryRebound(to: Int16.self, capacity: count) { $0 }
        var sumSq: Double = 0
        let strideStep = max(1, count / 128)
        var n = 0
        for i in stride(from: 0, to: count, by: strideStep) {
            let v = Double(samples[i]) / 32768.0
            sumSq += v * v
            n += 1
        }
        let rms = sqrt(sumSq / Double(max(1, n)))
        let db = 20.0 * log10(max(rms, 1e-5))
        let level = Float(max(0, min(1, (db + 50.0) / 50.0)))
        DispatchQueue.main.async { self.audioLevel = level }
    }

    private func saveGyroLog(_ samples: [GyroSample], t0: Double, name: String) -> Bool {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return false }
        let url = docs.appendingPathComponent("\(name).gcsv")
        let text = MotionService.gcsv(samples: samples, t0: t0)
        return (try? text.write(to: url, atomically: true, encoding: .utf8)) != nil
    }

    private func saveToFilesFallback(from sourceURL: URL, filename: String) -> Bool {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return false }
        let dir = docs.appendingPathComponent("SavedVideos", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent(filename)
            if FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.removeItem(at: dest) }
            try FileManager.default.moveItem(at: sourceURL, to: dest)
            return true
        } catch {
            DebugLog.log("SavedVideos fallback failed: \(error.localizedDescription)")
            return false
        }
    }

    func refreshStorageInfo() {
        guard let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
              let vals = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let bytes = vals.volumeAvailableCapacityForImportantUsage else { return }
        let gb = Double(bytes) / 1_073_741_824.0
        let text: String
        if captureMode == .photo {
            let shots = Int(Double(bytes) / photoFormat.approxBytes)
            text = String(format: "%.0fGB · %d shots", gb, shots)
        } else {
            let w = (resolution == .hd1080p) ? 1920 : 3840
            let bps = Double(bitrate.bitsPerSecond(width: w, fps: fps)) / 8.0
            let mins = Int(Double(bytes) / max(1, bps) / 60.0)
            text = mins >= 60 ? String(format: "%.0fGB · %dh", gb, mins / 60) : String(format: "%.1fGB · %dm", gb, mins)
        }
        DispatchQueue.main.async { self.storageInfo = text }
    }

    private func updateThermalState() {
        switch ProcessInfo.processInfo.thermalState {
        case .serious: thermalWarning = "WARM"
        case .critical:
            thermalWarning = "HOT"
            if isRecording {
                // 4K60 All-Intra is demanding on an iPhone 13: save what we have instead of losing the clip.
                showStatus("Stopped to protect your iPhone — it's too hot")
                stopRecording()
            }
        default: thermalWarning = nil
        }
    }

    func showStatus(_ msg: String) {
        DispatchQueue.main.async {
            self.statusMessage = msg
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
                if self.statusMessage == msg { self.statusMessage = nil }
            }
        }
    }
}
