import SwiftUI

struct MainCameraView: View {
    var onClose: (() -> Void)? = nil
    @StateObject private var camera = LogCameraEngine()
    @ObservedObject private var lutLib = LUTLibrary.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.cuAccent) private var accent

    @State private var focusPoint: CGPoint?
    @State private var showManual = false
    @State private var showSettings = false
    @State private var flashOpacity: Double = 0

    @AppStorage("lcp_showGrid") private var showGrid = true
    @AppStorage("lcp_showLevel") private var showLevel = true
    @AppStorage("lcp_showHistogram") private var showHistogram = true

    private var isPhoto: Bool { camera.captureMode == .photo }

    private var modeSelection: Binding<Int> {
        Binding(
            get: { camera.captureMode.rawValue },
            set: { camera.captureMode = CaptureMode(rawValue: $0) ?? .video }
        )
    }

    private var formatPillText: String {
        if isPhoto {
            let fmt = camera.photoFormat.shortLabel
            return "\(camera.activeResLabel)\u{00B7}\(fmt)"
        }
        let bit = camera.is10BitActive ? "10b" : "8b"
        let tag = (camera.bakeLUT && camera.profile.isLogCurve) ? "LUT" : camera.profile.shortLabel
        let intra = camera.allIntraCrispFrames ? "\u{00B7}ALL-I" : ""
        return "\(camera.activeResLabel)\u{00B7}\(camera.activeFPS)\u{00B7}\(bit)\u{00B7}\(tag)\(intra)"
    }

    private var tapExclusionBottom: CGFloat {
        showManual ? 340 : 280
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Live camera + optional Metal monitor (LUT / zebras / false colour)
            ZStack {
                SharedCameraPreview(
                    session: camera.session,
                    videoGravity: camera.activeIsOpenGate ? .resizeAspect : .resizeAspectFill,
                    tapExclusionInsets: UIEdgeInsets(top: 120, left: 0, bottom: tapExclusionBottom, right: 0)
                ) { layerPt, devPt in
                    if camera.isRecording && camera.blockTapAFWhileRec { return }
                    camera.manual.focus(at: devPt)
                    focusPoint = layerPt
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                        if focusPoint == layerPt { focusPoint = nil }
                    }
                }

                if camera.monitorMode != .off {
                    DisplayLayerView(
                        sink: camera.sink,
                        videoGravity: camera.activeIsOpenGate ? .resizeAspect : .resizeAspectFill
                    )
                    .allowsHitTesting(false)
                }
            }
            .scaleEffect(x: camera.anamorphic.factor, y: 1.0)
            .clipped()
            .ignoresSafeArea()
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { camera.manual.pinchChanged($0.magnification) }
                    .onEnded { _ in camera.manual.pinchEnded() }
            )

            FrameGuideOverlay(guide: camera.frameGuide)
            if showGrid { GridOverlay() }
            if camera.showCrosshair { CrosshairOverlay() }
            if showLevel { LevelHUD(motion: camera.motion) }

            // Soft scrims keep the HUD readable over bright skies
            VStack(spacing: 0) {
                LinearGradient(
                    colors: [Color.black.opacity(0.50), Color.black.opacity(0.0)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 130)
                Spacer()
                LinearGradient(
                    colors: [Color.black.opacity(0.0), Color.black.opacity(0.62)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 230)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)

            if let pt = focusPoint {
                FocusRing(accent: accent)
                    .position(pt)
                    .allowsHitTesting(false)
            }

            // Shutter flash (photo mode)
            Color.black
                .opacity(flashOpacity)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            hud

            if camera.permissionDenied {
                Color.black.opacity(0.7).ignoresSafeArea()
                CUPermissionCard()
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear { camera.start() }
        .onDisappear {
            camera.stop()
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .onChange(of: camera.isRecording) { _, rec in
            UIApplication.shared.isIdleTimerDisabled = rec
        }
        .onChange(of: camera.shutterFlashTick) { _, _ in
            flashOpacity = 0.85
            withAnimation(.easeOut(duration: 0.28)) { flashOpacity = 0 }
        }
        .onChange(of: scenePhase) { _, phase in
            // .inactive also fires for Control Center, notification banners and the Face ID prompt —
            // only a real trip to the background should end a recording.
            if phase == .background && camera.isRecording {
                camera.toggleRecording()
            }
        }
        .sheet(isPresented: $showSettings) {
            CinemaSettingsSheet(camera: camera)
        }
        .animation(.easeOut(duration: 0.2), value: camera.statusMessage)
    }

    // MARK: - HUD

    private var hud: some View {
        VStack(spacing: 6) {
            topBar
            secondRow
            Spacer()

            if let msg = camera.statusMessage {
                CUToast(message: msg)
                    .padding(.bottom, 2)
            }

            bottomDeck
        }
    }

    private var topBar: some View {
        HStack(spacing: 6) {
            if let onClose, !camera.isRecording {
                HubButton(action: onClose)
            }

            Button(action: { showSettings = true }) {
                Chip(text: formatPillText, active: !isPhoto && (camera.activeIsOpenGate || camera.profile == .appleLog2))
            }
            .buttonStyle(.plain)
            .disabled(camera.isRecording)
            .accessibilityLabel("Format: \(formatPillText). Opens settings")

            Spacer(minLength: 4)

            if let heat = camera.thermalWarning {
                Text(heat)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 9)
                    .frame(minHeight: 28)
                    .background(CU.Palette.warning, in: Capsule())
                    .accessibilityLabel("iPhone is getting warm")
            }

            if camera.isRecording {
                CURecordingBadge(seconds: camera.elapsedSeconds)
            } else if !camera.storageInfo.isEmpty {
                Text(camera.storageInfo)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.85))
                    .padding(.horizontal, 10)
                    .frame(minHeight: 30)
                    .cuGlass(Capsule())
            }

            CUIconButton(systemName: "slider.horizontal.3", label: "Settings", dimmed: camera.isRecording) {
                showSettings = true
            }
            .disabled(camera.isRecording)
        }
        .padding(.horizontal, 10)
        .padding(.top, 4)
    }

    private var secondRow: some View {
        HStack(alignment: .top, spacing: 6) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    if !isPhoto {
                        Button(action: { camera.cycleProfile() }) {
                            Chip(text: camera.profile.shortLabel, active: camera.profile.isLogCurve)
                        }
                        .buttonStyle(.plain)
                        .disabled(camera.isRecording)
                        .accessibilityLabel("Colour profile \(camera.profile.label)")
                    }

                    Button(action: { camera.cycleMonitor() }) {
                        Chip(text: "MON \(camera.monitorMode.label)", active: camera.monitorMode != .off)
                    }
                    .buttonStyle(.plain)

                    if !isPhoto && (camera.monitorMode == .lut || camera.bakeLUT) && camera.profile.isLogCurve {
                        Button(action: { camera.cycleLUT() }) {
                            Chip(text: camera.activeLUTName, active: camera.bakeLUT)
                        }
                        .buttonStyle(.plain)
                    }
                }

                if !isPhoto && camera.micOn {
                    AudioMeterView(level: camera.audioLevel)
                }
            }

            Spacer()

            if showHistogram {
                HistogramView(stats: camera.stats)
            }
        }
        .padding(.horizontal, 12)
    }

    private var bottomDeck: some View {
        VStack(spacing: 8) {
            if !camera.isRecording {
                CUModeSwitch(
                    titles: CaptureMode.allCases.map { $0.title },
                    selection: modeSelection
                )
            }

            LensBar(camera: camera, m: camera.manual)

            if showManual {
                ManualControlsPanel(m: camera.manual)
            } else {
                EVBar(m: camera.manual)
            }

            HStack {
                HStack(spacing: 6) {
                    Button(action: { withAnimation(.easeOut(duration: 0.16)) { showManual.toggle() } }) {
                        Chip(text: "MANUAL", active: showManual)
                    }
                    .buttonStyle(.plain)
                }
                .frame(width: 110, alignment: .leading)

                Spacer()

                CUShutterButton(isVideo: !isPhoto, isRecording: camera.isRecording) {
                    if isPhoto {
                        camera.capturePhoto()
                    } else {
                        camera.toggleRecording()
                    }
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 6) {
                    if isPhoto {
                        Button(action: { camera.cyclePhotoFormat() }) {
                            Chip(text: camera.photoFormat.shortLabel, active: camera.photoFormat.wantsRaw && camera.rawAvailable)
                                .opacity(camera.photoFormat.wantsRaw && !camera.rawAvailable ? 0.5 : 1)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Photo format \(camera.photoFormat.label)")
                    }

                    Button(action: { camera.manual.toggleAutoFocus() }) {
                        Chip(text: "AF LOCK", active: !camera.manual.autoFocus)
                    }
                    .buttonStyle(.plain)

                    if !isPhoto && camera.manual.hasTorch {
                        Button(action: { camera.manual.toggleTorch() }) {
                            Chip(text: "LIGHT", active: camera.manual.torchOn)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(width: 110, alignment: .trailing)
            }
            .padding(.horizontal, 18)
        }
        .contentShape(Rectangle())
        .onTapGesture {}
        .padding(.bottom, 12)
    }
}

// MARK: - Focus ring

private struct FocusRing: View {
    let accent: Color
    @State private var settled = false

    var body: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .stroke(accent, lineWidth: 1.5)
            .frame(width: 70, height: 70)
            .scaleEffect(settled ? 1.0 : 1.35)
            .opacity(settled ? 1.0 : 0.0)
            .onAppear {
                withAnimation(.easeOut(duration: 0.18)) { settled = true }
            }
    }
}

// MARK: - Lens bar

private struct LensBar: View {
    @ObservedObject var camera: LogCameraEngine
    @ObservedObject var m: ManualController
    @Environment(\.cuAccent) private var accent

    private func zoomText(_ z: CGFloat) -> String {
        let r = (z * 10).rounded() / 10
        return r == r.rounded() ? "\(Int(r))x" : String(format: "%.1fx", r)
    }

    var body: some View {
        let z = m.zoom
        let onWide = camera.lens == .wide
        HStack(spacing: 2) {
            if CameraLens.available.contains(.ultraWide) {
                lensButton("0.5x", active: camera.lens == .ultraWide) {
                    camera.selectLensOrZoom(lens: .ultraWide, zoomFactor: 1.0)
                }
            }
            lensButton(onWide && z >= 1.05 && z < 1.8 ? zoomText(z) : "1x", active: onWide && z < 1.8) {
                camera.selectLensOrZoom(lens: .wide, zoomFactor: 1.0)
            }
            lensButton(onWide && z >= 1.8 ? zoomText(z) : "2x", active: onWide && z >= 1.8) {
                camera.selectLensOrZoom(lens: .wide, zoomFactor: 2.0)
            }
            if CameraLens.available.contains(.front) {
                lensButton("SELF", active: camera.lens == .front) {
                    camera.selectLensOrZoom(lens: .front, zoomFactor: 1.0)
                }
            }
        }
        .padding(3)
        .cuGlass(Capsule())
        .disabled(camera.isRecording)
        .opacity(camera.isRecording ? 0.4 : 1.0)
    }

    private func lensButton(_ text: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button {
            CUHaptics.tap()
            action()
        } label: {
            Text(text)
                .font(.system(size: 13, weight: .semibold))
                .monospacedDigit()
                .foregroundColor(active ? .black : .white.opacity(0.9))
                .frame(minWidth: 46, minHeight: 38)
                .background(active ? accent : Color.clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Lens \(text)")
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

// MARK: - Settings

struct CinemaSettingsSheet: View {
    @ObservedObject var camera: LogCameraEngine
    @ObservedObject private var lutLib = LUTLibrary.shared
    @Environment(\.dismiss) private var dismiss

    @AppStorage("lcp_showGrid") private var showGrid = true
    @AppStorage("lcp_showLevel") private var showLevel = true
    @AppStorage("lcp_showHistogram") private var showHistogram = true

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Photo format", selection: $camera.photoFormat) {
                        ForEach(PhotoFormat.allCases) { Text($0.label).tag($0) }
                    }
                    HStack {
                        Text("RAW on this camera")
                        Spacer()
                        Text(camera.captureMode != .photo ? "Switch to Photo" : (camera.rawAvailable ? "Available" : "Not available"))
                            .foregroundColor(.secondary)
                    }
                } header: {
                    Text("Photo")
                } footer: {
                    Text("RAW saves an uncompressed DNG, about 25 MB each. The iPhone 13 has no ProRAW, so these are standard Bayer DNGs from the 0.5x and 1x cameras, always full frame (no digital zoom). If Photos can't be reached, files go to Files › Reel › RAW.")
                }

                Section {
                    Picker("Colour profile", selection: $camera.profile) {
                        ForEach(ColorProfile.allCases) { Text($0.label).tag($0) }
                    }
                    Picker("Resolution", selection: $camera.resolution) {
                        ForEach(VideoResolution.allCases) { Text($0.label).tag($0) }
                    }
                    Picker("Frame rate", selection: $camera.fps) {
                        ForEach([24, 25, 30, 60], id: \.self) { rate in
                            Text("\(rate) fps").tag(rate)
                        }
                    }
                    Picker("Bitrate", selection: $camera.bitrate) {
                        ForEach(VideoBitrate.allCases) { Text($0.label).tag($0) }
                    }
                    Toggle("All-Intra", isOn: $camera.allIntraCrispFrames)
                    Button("Apply 12MP Open Gate preset") {
                        camera.resolution = .openGate4K
                        camera.fps = 30
                        camera.bitrate = .master
                        camera.allIntraCrispFrames = true
                    }
                } header: {
                    Text("Video")
                } footer: {
                    Text("All-Intra stores every frame as a complete image. Pair it with 4:3 Open Gate (4032×3024) for the sharpest video. Files get large.")
                }

                Section {
                    Picker("Active LUT", selection: $camera.selectedLUTIndex) {
                        ForEach(Array(lutLib.luts.enumerated()), id: \.offset) { idx, item in
                            Text(item.name).tag(idx)
                        }
                    }
                    Toggle("Bake LUT into recording", isOn: $camera.bakeLUT)
                        .disabled(!camera.profile.isLogCurve)
                    VStack(alignment: .leading) {
                        HStack {
                            Text("Log exposure trim")
                            Spacer()
                            Text(String(format: "%+.1f EV", camera.exposureStops))
                                .foregroundColor(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $camera.exposureStops, in: -2.0...2.0, step: 0.25)
                    }
                    Button("Reload _LUTs folder") {
                        lutLib.ensureFolderAndReload()
                        camera.loadActiveLUT()
                    }
                } header: {
                    Text("3D LUTs (.cube)")
                } footer: {
                    Text("Put .cube files in Files › On My iPhone › Reel › _LUTs. Preview a look with MON LUT while recording flat Log, or bake it into the clip.")
                }

                Section {
                    Picker("Hardware stabilisation", selection: $camera.hardwareStab) {
                        ForEach(HardwareStabMode.allCases) { Text($0.label).tag($0) }
                    }
                    Picker("Software gyro stabilisation", selection: $camera.softStab) {
                        ForEach(SoftStabMode.allCases) { Text($0.label).tag($0) }
                    }
                    Toggle("Save Gyroflow .gcsv log", isOn: $camera.gyroLogEnabled)
                } header: {
                    Text("Stabilisation")
                } footer: {
                    Text("For Gyroflow, turn hardware stabilisation off and keep the .gcsv log on.")
                }

                Section("Monitoring") {
                    Picker("Frame guides", selection: $camera.frameGuide) {
                        ForEach(FrameGuide.allCases) { Text($0.label).tag($0) }
                    }
                    Picker("Anamorphic desqueeze", selection: $camera.anamorphic) {
                        ForEach(AnamorphicFactor.allCases) { Text($0.label).tag($0) }
                    }
                    VStack(alignment: .leading) {
                        HStack {
                            Text("Zebra clip level")
                            Spacer()
                            Text("\(Int(round(camera.zebraThreshold * 100)))% IRE")
                                .foregroundColor(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $camera.zebraThreshold, in: 0.75...1.0, step: 0.05)
                    }
                    Toggle("Rule-of-thirds grid", isOn: $showGrid)
                    Toggle("Horizon level", isOn: $showLevel)
                    Toggle("Live histogram", isOn: $showHistogram)
                    Toggle("Centre crosshair", isOn: $camera.showCrosshair)
                }

                Section("Audio and hardware") {
                    Toggle("Record audio (48 kHz stereo)", isOn: $camera.micOn)
                    Picker("Autofocus range", selection: $camera.afRange) {
                        ForEach(AFRangeMode.allCases) { Text($0.label).tag($0) }
                    }
                    Toggle("0.5x raw fisheye (no distortion crop)", isOn: $camera.bypassDistortion)
                    Toggle("Instant autofocus (no smooth ramp)", isOn: $camera.instantAF)
                    Toggle("Ignore tap-to-focus while recording", isOn: $camera.blockTapAFWhileRec)
                }

                Section("Help") {
                    NavigationLink {
                        DiagnosticsView()
                    } label: {
                        Label("Camera report and logs", systemImage: "doc.text")
                    }
                }
            }
            .cuFormStyle()
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
