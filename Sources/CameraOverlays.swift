import AVFoundation
import SwiftUI
import UIKit

// MARK: - Camera Preview & Metal Display Layer

struct SharedCameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    var videoGravity: AVLayerVideoGravity = .resizeAspectFill
    var tapExclusionInsets: UIEdgeInsets = .zero
    var onTap: ((CGPoint, CGPoint) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(onTap: onTap, insets: tapExclusionInsets) }

    func makeUIView(context: Context) -> PreviewUIView {
        let v = PreviewUIView()
        v.backgroundColor = .black
        v.previewLayer.session = session
        v.previewLayer.videoGravity = videoGravity
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        v.addGestureRecognizer(tap)
        return v
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        if uiView.previewLayer.videoGravity != videoGravity {
            uiView.previewLayer.videoGravity = videoGravity
        }
        context.coordinator.onTap = onTap
        context.coordinator.insets = tapExclusionInsets
    }

    final class Coordinator: NSObject {
        var onTap: ((CGPoint, CGPoint) -> Void)?
        var insets: UIEdgeInsets
        init(onTap: ((CGPoint, CGPoint) -> Void)?, insets: UIEdgeInsets) {
            self.onTap = onTap; self.insets = insets
        }
        @objc func handleTap(_ g: UITapGestureRecognizer) {
            guard let v = g.view as? PreviewUIView else { return }
            let pt = g.location(in: v)
            let b = v.bounds
            if pt.y < insets.top || pt.y > b.height - insets.bottom { return }
            let devPt = v.previewLayer.captureDevicePointConverted(fromLayerPoint: pt)
            guard devPt.x >= 0, devPt.x <= 1, devPt.y >= 0, devPt.y <= 1 else { return }
            onTap?(pt, devPt)
        }
    }
}

final class PreviewUIView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}

struct DisplayLayerView: UIViewRepresentable {
    let sink: DisplaySink
    var videoGravity: AVLayerVideoGravity = .resizeAspectFill

    func makeUIView(context: Context) -> DisplayHostView {
        let v = DisplayHostView()
        v.displayLayer.videoGravity = videoGravity
        sink.attach(v.displayLayer)
        return v
    }

    func updateUIView(_ uiView: DisplayHostView, context: Context) {
        uiView.displayLayer.videoGravity = videoGravity
    }

    static func dismantleUIView(_ uiView: DisplayHostView, coordinator: ()) {
        uiView.displayLayer.flushAndRemoveImage()
    }
}

final class DisplayHostView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
}

// MARK: - Scopes & Audio Meter

struct HistogramView: View {
    let stats: LumaStats

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Canvas { ctx, size in
                let count = stats.bins.count
                guard count > 0 else { return }
                let barW = size.width / CGFloat(count)
                for i in 0..<count {
                    let h = CGFloat(stats.bins[i]) * size.height
                    let rect = CGRect(x: CGFloat(i) * barW, y: size.height - h, width: max(1, barW), height: h)
                    let col: Color = (i >= 60 && stats.clipFraction > 0.02) ? .red : .white.opacity(0.85)
                    ctx.fill(Path(rect), with: .color(col))
                }
            }
            .frame(width: 96, height: 42)
            .padding(6)
            .cuGlass(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityHidden(true)

            if stats.clipFraction > 0.03 {
                Circle().fill(Color.red).frame(width: 6, height: 6).padding(4)
            }
        }
    }
}

struct AudioMeterView: View {
    let level: Float

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "mic.fill")
                .font(.system(size: 9, weight: .bold))
                .foregroundColor(.white.opacity(0.8))
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.18))
                    Capsule()
                        .fill(level > 0.85 ? Color.red : (level > 0.65 ? Color.yellow : Color.green))
                        .frame(width: max(2, geo.size.width * CGFloat(level)))
                }
            }
            .frame(width: 58, height: 5)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .cuGlass(Capsule())
        .accessibilityLabel("Microphone level")
    }
}

// MARK: - Guides & Level HUD

struct GridOverlay: View {
    var body: some View {
        GeometryReader { g in
            Path { p in
                for i in 1...2 {
                    let x = g.size.width * CGFloat(i) / 3
                    let y = g.size.height * CGFloat(i) / 3
                    p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: g.size.height))
                    p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: g.size.width, y: y))
                }
            }
            .stroke(Color.white.opacity(0.22), lineWidth: 0.5)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

struct CrosshairOverlay: View {
    var body: some View {
        ZStack {
            Rectangle().fill(Color.white.opacity(0.55)).frame(width: 14, height: 1)
            Rectangle().fill(Color.white.opacity(0.55)).frame(width: 1, height: 14)
        }
        .allowsHitTesting(false)
    }
}

struct LevelHUD: View {
    @ObservedObject var motion: MotionService

    var body: some View {
        let nearest90 = (motion.rollDeg / 90.0).rounded() * 90.0
        let isLevel = abs(motion.rollDeg - nearest90) < 1.0
        ZStack {
            Rectangle()
                .fill(isLevel ? Color.green : Color.white.opacity(0.8))
                .frame(width: 130, height: 1.5)
                .rotationEffect(.degrees(-motion.rollDeg))
            Rectangle()
                .fill(Color.white.opacity(0.4))
                .frame(width: 46, height: 1)
                .rotationEffect(.degrees(-nearest90))
        }
        .allowsHitTesting(false)
    }
}

struct FrameGuideOverlay: View {
    let guide: FrameGuide

    var body: some View {
        if let aspect = guide.targetAspect {
            GeometryReader { g in
                let w = g.size.width
                let h = g.size.height
                let boxH = min(h, w / aspect)
                let boxW = boxH * aspect
                let barV = max(0, (h - boxH) / 2)
                let barH = max(0, (w - boxW) / 2)

                ZStack {
                    if barV > 1 {
                        VStack(spacing: 0) {
                            Color.black.opacity(0.48).frame(height: barV)
                            Spacer()
                            Color.black.opacity(0.48).frame(height: barV)
                        }
                    }
                    if barH > 1 {
                        HStack(spacing: 0) {
                            Color.black.opacity(0.48).frame(width: barH)
                            Spacer()
                            Color.black.opacity(0.48).frame(width: barH)
                        }
                    }
                    Rectangle()
                        .stroke(Color.white.opacity(0.5), lineWidth: 0.8)
                        .frame(width: boxW, height: boxH)
                }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
        }
    }
}

// MARK: - EV Bar & Pro Manual Controls Panel

struct EVBar: View {
    @ObservedObject var m: ManualController
    @Environment(\.cuAccent) private var accent

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "plusminus.circle")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.white.opacity(0.7))
            Slider(
                value: Binding(get: { Double(m.evBias) }, set: { m.setEV(Float($0)) }),
                in: -2.0...2.0,
                step: 0.1
            )
            .tint(accent)
            .accessibilityLabel("Exposure compensation")
            Text(String(format: "%+.1f EV", m.evBias))
                .font(.system(size: 12, weight: .semibold))
                .monospacedDigit()
                .foregroundColor(.white.opacity(0.8))
                .frame(width: 58, alignment: .trailing)
        }
        .padding(.horizontal, 22)
    }
}

struct ManualControlsPanel: View {
    @ObservedObject var m: ManualController
    @Environment(\.cuAccent) private var accent
    @State private var selectedTab = 0 // 0=ISO, 1=Shutter, 2=WB, 3=Focus

    private var shutterUpper: Double { max(m.minShutterSec * 2, m.maxShutterSec) }
    private var isoUpper: Double { Double(max(m.minISO + 10, m.maxISO)) }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                tabButton("ISO \(Int(m.iso))", idx: 0, locked: !m.autoExposure)
                tabButton(m.shutterAngle == .off ? m.shutterLabel : m.shutterAngle.label, idx: 1, locked: !m.autoExposure)
                tabButton("\(Int(m.kelvin))K", idx: 2, locked: !m.autoWB)
                tabButton(String(format: "F %.2f", m.focusPos), idx: 3, locked: !m.autoFocus)
            }

            HStack(spacing: 10) {
                if selectedTab == 0 {
                    Button(action: { m.toggleAutoExposure() }) {
                        Chip(text: m.autoExposure ? "AUTO" : "MAN", active: !m.autoExposure)
                    }.buttonStyle(.plain)
                    // Logarithmic: every notch is a similar change in stops, like a real camera dial
                    Slider(
                        value: Binding(
                            get: { CULogScale.position(of: Double(m.iso), min: Double(m.minISO), max: isoUpper) },
                            set: { m.setISO(Float(CULogScale.value(at: $0, min: Double(m.minISO), max: isoUpper))) }
                        ),
                        in: 0...1
                    ).tint(accent)
                } else if selectedTab == 1 {
                    Button(action: { m.cycleShutterAngle() }) {
                        Chip(text: m.shutterAngle.label, active: m.shutterAngle != .off)
                    }.buttonStyle(.plain)
                    Slider(
                        value: Binding(
                            get: { CULogScale.position(of: m.shutterSec, min: m.minShutterSec, max: shutterUpper) },
                            set: { m.setShutter(CULogScale.value(at: $0, min: m.minShutterSec, max: shutterUpper)) }
                        ),
                        in: 0...1
                    ).tint(accent)
                } else if selectedTab == 2 {
                    Button(action: { m.toggleAutoWB() }) {
                        Chip(text: m.autoWB ? "AWB" : "LOCK", active: !m.autoWB)
                    }.buttonStyle(.plain)
                    Slider(
                        value: Binding(get: { Double(m.kelvin) }, set: { m.setKelvin(Float($0)) }),
                        in: 2500...9500,
                        step: 100
                    ).tint(accent)
                } else {
                    Button(action: { m.toggleAutoFocus() }) {
                        Chip(text: m.autoFocus ? "AF" : "MF", active: !m.autoFocus)
                    }.buttonStyle(.plain)
                    Slider(
                        value: Binding(get: { Double(m.focusPos) }, set: { m.setFocus(Float($0)) }),
                        in: 0.0...1.0
                    ).tint(accent)
                }
            }
            .padding(.horizontal, 10)
        }
        .padding(.vertical, 8)
        .cuGlass(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 12)
    }

    private func tabButton(_ label: String, idx: Int, locked: Bool) -> some View {
        Button(action: { CUHaptics.tap(); selectedTab = idx }) {
            Text(label)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .lineLimit(1)
                .foregroundColor(selectedTab == idx ? .black : (locked ? accent : .white.opacity(0.88)))
                .padding(.horizontal, 10)
                .frame(minHeight: 34)
                .background(selectedTab == idx ? accent : Color.white.opacity(0.10), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}
