import CoreMotion
import Foundation
import SwiftUI
import UIKit
import simd

struct GyroSample {
    let t: Double
    let x: Double
    let y: Double
    let z: Double
}

struct OrientationSample {
    let t: Double
    let q: simd_quatd
    let g: SIMD3<Double>
}

enum SoftStabMode: Int, CaseIterable, Identifiable {
    case off = 0
    case horizon = 1
    case smooth = 2
    case smoothHorizon = 3

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .off: return "Off"
        case .horizon: return "Horizon Lock"
        case .smooth: return "Gyro Smoothing"
        case .smoothHorizon: return "Smoothing + Horizon Lock"
        }
    }

    var shortLabel: String {
        switch self {
        case .off: return "OFF"
        case .horizon: return "LEVEL"
        case .smooth: return "SMOOTH"
        case .smoothHorizon: return "STAB+"
        }
    }

    var smooths: Bool { self == .smooth || self == .smoothHorizon }
    var levels: Bool { self == .horizon || self == .smoothHorizon }

    var zoom: Float {
        switch self {
        case .off: return 1.0
        case .horizon: return 1.28
        case .smooth: return 1.15
        case .smoothHorizon: return 1.30
        }
    }
}

struct WarpParams {
    var matrix: simd_float3x3
    var zoom: Float
    var focalPx: Float
}

final class MotionService: ObservableObject {
    @Published var rollDeg: Double = 0
    @Published var pitchDeg: Double = 0
    @Published var isSteady = false

    private let manager = CMMotionManager()
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "logcampro.motion"
        q.maxConcurrentOperationCount = 1
        return q
    }()
    private let lock = NSLock()
    private var logging = false
    private var samples: [GyroSample] = []
    private var track: [OrientationSample] = []
    private var qAcc = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
    private var lastTrackT: Double?
    private var tick = 0
    private var steadySince: TimeInterval?
    private var wasLevel = false
    private let haptic = UIImpactFeedbackGenerator(style: .light)

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 100.0
        manager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: queue) { [weak self] motion, _ in
            guard let self, let m = motion else { return }
            self.handle(m)
        }
    }

    func stop() {
        manager.stopDeviceMotionUpdates()
        DispatchQueue.main.async { self.isSteady = false }
    }

    func beginLogging() {
        lock.lock()
        samples.removeAll(keepingCapacity: true)
        logging = true
        lock.unlock()
    }

    func endLogging() -> [GyroSample] {
        lock.lock()
        logging = false
        let out = samples
        samples = []
        lock.unlock()
        return out
    }

    private func handle(_ m: CMDeviceMotion) {
        let r = m.rotationRate
        let g = m.gravity

        lock.lock()
        if logging {
            samples.append(GyroSample(t: m.timestamp, x: r.x, y: r.y, z: r.z))
        }
        let w = SIMD3<Double>(r.x, r.y, r.z)
        if let lt = lastTrackT {
            let dt = m.timestamp - lt
            let len = simd_length(w)
            let ang = len * dt
            if dt > 0, dt < 0.1, ang > 1e-9 {
                qAcc = simd_normalize(qAcc * simd_quatd(angle: ang, axis: w / len))
            }
        }
        lastTrackT = m.timestamp
        track.append(OrientationSample(t: m.timestamp, q: qAcc, g: SIMD3<Double>(g.x, g.y, g.z)))
        if track.count > 800 { track.removeFirst(200) }
        let mag = sqrt(r.x * r.x + r.y * r.y + r.z * r.z)
        lock.unlock()

        tick += 1
        guard tick % 4 == 0 else { return }

        let roll = atan2(g.x, -g.y) * 180.0 / .pi
        let pitch = asin(max(-1.0, min(1.0, g.z))) * 180.0 / .pi

        var steady = false
        if mag < 0.06 {
            if steadySince == nil { steadySince = m.timestamp }
            steady = (m.timestamp - (steadySince ?? m.timestamp)) >= 0.2
        } else {
            steadySince = nil
        }

        let nearest90 = (roll / 90.0).rounded() * 90.0
        let level = abs(roll - nearest90) < 1.0 && abs(pitch) < 65.0
        let enteredLevel = level && !wasLevel
        wasLevel = level

        DispatchQueue.main.async {
            self.rollDeg = roll
            self.pitchDeg = pitch
            if self.isSteady != steady { self.isSteady = steady }
            if enteredLevel { self.haptic.impactOccurred() }
        }
    }

    func orientation(at t: Double) -> OrientationSample? {
        lock.lock()
        defer { lock.unlock() }
        guard let last = track.last else { return nil }
        if t >= last.t { return last }
        var i = track.count - 1
        while i > 0, track[i - 1].t >= t { i -= 1 }
        if i == 0 { return track[0] }
        let a = track[i - 1]
        let b = track[i]
        let span = b.t - a.t
        let f = span > 0 ? (t - a.t) / span : 0
        let rawG = a.g + (b.g - a.g) * f
        let g = simd_length(rawG) > 1e-6 ? simd_normalize(rawG) : a.g
        return OrientationSample(t: t, q: simd_slerp(a.q, b.q, f), g: g)
    }

    static func gcsv(samples: [GyroSample], t0: Double) -> String {
        var out = "GYROFLOW IMU LOG\nversion,1.1\nid,Reel\norientation,XYZ\ntscale,0.001\ngscale,1.0\nascale,1.0\nt,gx,gy,gz\n"
        for s in samples where s.t >= t0 - 0.05 {
            out += String(format: "%.3f,%.6f,%.6f,%.6f\n", (s.t - t0) * 1000.0, s.x, s.y, s.z)
        }
        return out
    }
}

final class GyroStabilizer {
    var mode: SoftStabMode = .off

    private var qs: simd_quatd?
    private var lastT: Double?
    private let tau = 0.45
    private let maxOffset = 3.5 * Double.pi / 180.0
    private let maxRoll = 10.0 * Double.pi / 180.0

    func reset() {
        qs = nil
        lastT = nil
    }

    func warp(pts: Double, motion: MotionService, focalPx: Float) -> WarpParams? {
        guard mode != .off, let cur = motion.orientation(at: pts) else { return nil }

        var delta = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)

        if mode.smooths {
            var s = qs ?? cur.q
            if let lt = lastT, pts > lt {
                let a = 1.0 - exp(-(pts - lt) / tau)
                s = simd_slerp(s, cur.q, a)
            } else {
                s = cur.q
            }
            delta = simd_inverse(cur.q) * s
            let ang = 2.0 * atan2(simd_length(delta.imag), abs(delta.real))
            if ang > maxOffset {
                s = simd_slerp(cur.q, s, maxOffset / ang)
                delta = simd_inverse(cur.q) * s
            }
            qs = s
            lastT = pts
        }

        let rrv = simd_double3x3(delta)
        var total = rrv

        if mode.levels {
            let gv = rrv.transpose * simd_normalize(cur.g)
            let xyMag = hypot(gv.x, gv.y)
            let weight = min(1.0, max(0.0, (xyMag - 0.15) / 0.25))
            var a = atan2(gv.x, -gv.y) * weight
            a = max(-maxRoll, min(maxRoll, a))
            let c = cos(a)
            let sn = sin(a)
            let rz = simd_double3x3(columns: (
                SIMD3<Double>(c, sn, 0),
                SIMD3<Double>(-sn, c, 0),
                SIMD3<Double>(0, 0, 1)
            ))
            total = rrv * rz
        }

        func f3(_ v: SIMD3<Double>) -> SIMD3<Float> { SIMD3<Float>(Float(v.x), Float(v.y), Float(v.z)) }
        let m = simd_float3x3(f3(total.columns.0), f3(total.columns.1), f3(total.columns.2))
        return WarpParams(matrix: m, zoom: mode.zoom, focalPx: focalPx)
    }
}
