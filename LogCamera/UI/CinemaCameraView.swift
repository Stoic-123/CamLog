import SwiftUI
import UIKit

private enum ManualControlTab: String, CaseIterable, Identifiable {
    case ev    = "EV"
    case iso   = "ISO"
    case wb    = "WB"
    case focus = "Focus"

    var id: String { rawValue }
}

/// Instant pointer-down press feedback per Apple HIG (`buttons.md › Best practices`)
struct AppleGlassPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.95 : 1.0)
            .opacity(configuration.isPressed ? 0.82 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct CinemaCameraView: View {
    @ObservedObject var engine: LogCameraEngine
    @ObservedObject var lutManager: CubeLUTManager

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var showLUTDrawer = false
    @State private var showCapturesSheet = false
    @State private var showManualPanel = false
    @State private var showHistogram = false
    @State private var activeManualTab: ManualControlTab = .ev

    // Focus Reticle & Direct-Manipulation EV State
    @State private var focusReticlePoint: CGPoint?
    @State private var reticleScale: CGFloat = 1.0
    @State private var reticleDimmed: Bool = false
    @State private var reticleDismissID = UUID()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // 1. Content Layer: 60fps Metal Viewfinder (unblocked across center of screen)
            MetalViewfinderView(
                processor: engine.metalProcessor,
                frameGuide: engine.frameGuide,
                isFrontCamera: engine.selectedLens == .front,
                onFocusGesture: { sensorPt, viewPt, isLongPressLock in
                    handleFocusTrigger(sensorPt: sensorPt, viewPt: viewPt, lockAEAF: isLongPressLock)
                },
                onExposureDragDelta: { deltaEV in
                    let next = min(max(engine.exposureEV + deltaEV, -3.0), 3.0)
                    engine.exposureEV = (next * 10).rounded() / 10
                    reticleDimmed = false
                    scheduleReticleFade( locked: engine.isAEAFLocked )
                }
            )
            .ignoresSafeArea()

            // 2. Non-interactive Focus Reticle + Vertical Sun EV Track
            if let pt = focusReticlePoint {
                AppleFocusReticleView(
                    isLocked: engine.isAEAFLocked,
                    isAdjusting: engine.isAdjustingFocus,
                    exposureEV: engine.exposureEV
                )
                .scaleEffect(reticleScale)
                .opacity(reticleDimmed ? 0.42 : 0.96)
                .position(pt)
                .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .top) {
            // 3. Functional Layer — Top Bar ONLY (intrinsic height; middle viewfinder is 100% unobstructed)
            VStack(spacing: 8) {
                topBar

                HStack(spacing: 8) {
                    if engine.isAEAFLocked {
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            engine.resetToContinuousAutoFocusAndExposure()
                            withAnimation(.easeOut(duration: 0.2)) {
                                focusReticlePoint = nil
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 11, weight: .semibold))
                                Text("AE/AF LOCK")
                                    .font(.system(size: 12, weight: .semibold))
                                    .tracking(0.4)
                            }
                            .foregroundStyle(.black)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 30)
                            .background(Color.white, in: Capsule())
                        }
                        .buttonStyle(AppleGlassPressStyle())
                        .accessibilityLabel("Unlock Auto Exposure and Auto Focus")
                    }

                    if showHistogram {
                        MonochromeHistogramView(bins: engine.histogramBins)
                            .frame(width: 96, height: 30)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .modifier(GlassSurfaceModifier(reduceTransparency: reduceTransparency, shape: Capsule()))
                            .allowsHitTesting(false)
                    }
                }

                if let banner = engine.statusBanner {
                    Text(banner)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .modifier(GlassSurfaceModifier(reduceTransparency: reduceTransparency, shape: Capsule()))
                        .allowsHitTesting(false)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
        .overlay(alignment: .bottom) {
            // 4. Functional Layer — Bottom Ergonomic Controls ONLY (intrinsic height)
            VStack(spacing: 14) {
                if showManualPanel {
                    manualControlDrawer
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }

                lensDialCapsule

                shutterRow
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 12)
        }
        .statusBarHidden(true)
        .preferredColorScheme(.dark)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            engine.start()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            engine.stop()
        }
        .sheet(isPresented: $showLUTDrawer) {
            LUTDrawerView(lutManager: engine.lutManager)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showCapturesSheet) {
            CapturesLibraryView()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    // MARK: - Top Functional Bar (Strictly Monochromatic + Semantic Red Tally Only)

    private var topBar: some View {
        HStack(spacing: 12) {
            // Left: Consolidated Format, FPS, Codec & Guides Menu (`>= 44pt` hit target)
            Menu {
                Section("Capture Engine") {
                    ForEach(CaptureEngineMode.allCases) { mode in
                        Button {
                            engine.setEngineMode(mode)
                        } label: {
                            HStack {
                                Text(mode.rawValue)
                                if engine.engineMode == mode {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }

                Section("Frame Rate") {
                    ForEach([24.0, 30.0, 60.0], id: \.self) { fps in
                        let unavailable = (engine.engineMode == .trueRAWOpenGate && fps > 24.0) ||
                                          (engine.engineMode == .openGate10Bit && fps > 30.0)
                        Button {
                            engine.setTargetFPS(fps)
                        } label: {
                            HStack {
                                Text("\(Int(fps)) fps")
                                if engine.targetFPS == fps {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                        .disabled(unavailable)
                    }
                }

                Section("10-bit Codec") {
                    ForEach(RecordingCodecOption.allCases) { opt in
                        Button {
                            engine.codecOption = opt
                        } label: {
                            HStack {
                                Text(opt.rawValue)
                                if engine.codecOption == opt {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }

                Section("Viewfinder Overlays") {
                    ForEach(FrameGuideOption.allCases) { guide in
                        Button {
                            engine.frameGuide = guide
                        } label: {
                            HStack {
                                Text(guide.label)
                                if engine.frameGuide == guide {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }

                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showHistogram.toggle()
                        }
                    } label: {
                        Label(
                            showHistogram ? "Hide Luma Histogram" : "Show Luma Histogram",
                            systemImage: "waveform.path.ecg"
                        )
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(compactFormatTitle)
                        .font(.system(size: 13, weight: .semibold))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .modifier(GlassSurfaceModifier(reduceTransparency: reduceTransparency, shape: Capsule()))
            }
            .buttonStyle(AppleGlassPressStyle())
            .disabled(engine.isRecording)
            .accessibilityLabel("Video Format and Frame Rate")

            Spacer(minLength: 4)

            // Center: Timecode Pill (Monochrome on standby, Apple Semantic Red while recording)
            HStack(spacing: 6) {
                if engine.isRecording {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 6, height: 6)
                }
                Text(Self.formatTimecode(engine.recordingDuration))
                    .font(.system(size: 15, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)

                if engine.isRecording && engine.recordedBytes > 0 {
                    Text("· \(CapturesLibraryView.formatBytes(engine.recordedBytes))")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.88))
                }
            }
            .padding(.horizontal, 13)
            .frame(minHeight: 36)
            .background {
                if engine.isRecording {
                    Capsule().fill(Color(red: 0.85, green: 0.20, blue: 0.19))
                } else {
                    Capsule().fill(Color.clear)
                        .modifier(GlassSurfaceModifier(reduceTransparency: reduceTransparency, shape: Capsule()))
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(engine.isRecording ? "Recording \(Self.formatTimecode(engine.recordingDuration))" : "Standby")

            Spacer(minLength: 4)

            // Right: LUT Display Transform Pill (`>= 44pt` hit target, strictly monochrome)
            Button {
                showLUTDrawer = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "cube")
                        .font(.system(size: 13, weight: .semibold))
                    Text(lutCompactLabel)
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundStyle(lutManager.mode == .flatLog ? .white.opacity(0.75) : .white)
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .modifier(
                    GlassSurfaceModifier(
                        reduceTransparency: reduceTransparency,
                        isEmphasized: lutManager.mode != .flatLog,
                        shape: Capsule()
                    )
                )
            }
            .buttonStyle(AppleGlassPressStyle())
            .accessibilityLabel("Color LUT Settings, currently \(lutCompactLabel)")
        }
    }

    private var compactFormatTitle: String {
        let modeShort: String
        switch engine.engineMode {
        case .openGate10Bit:   modeShort = "4:3 LOG"
        case .trueRAWOpenGate: modeShort = "RAW 14b"
        case .cinema4K10Bit:   modeShort = "4K LOG"
        }
        return "\(modeShort) · \(Int(engine.targetFPS))"
    }

    private var lutCompactLabel: String {
        switch lutManager.mode {
        case .flatLog:       return "Log"
        case .builtInRec709: return "709"
        case .customCube:    return "LUT"
        }
    }

    // MARK: - Single-Parameter Monochrome Manual Drawer (Progressive Disclosure)

    private var manualControlDrawer: some View {
        VStack(spacing: 12) {
            // Subtle resolution + FPS readout at top of manual sheet
            HStack {
                Text(engine.activeResolutionBadge)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.62))
                Spacer()
                Text(String(format: "%.0f fps", engine.measuredFPS))
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.62))
            }

            // Segmented Monochrome Parameter Selector
            HStack(spacing: 4) {
                ForEach(ManualControlTab.allCases) { tab in
                    let selected = (activeManualTab == tab)
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) {
                            activeManualTab = tab
                        }
                    } label: {
                        Text(tab.rawValue)
                            .font(.system(size: 13, weight: selected ? .semibold : .regular))
                            .foregroundStyle(selected ? .white : .white.opacity(0.62))
                            .frame(maxWidth: .infinity, minHeight: 36)
                            .background(
                                selected ? Color.white.opacity(0.20) : Color.clear,
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(Color.white.opacity(0.08), in: Capsule())

            // Active Single Control Row (44pt minimum touch height)
            Group {
                switch activeManualTab {
                case .ev:
                    HStack(spacing: 12) {
                        Text(String(format: "%+.1f EV", engine.exposureEV))
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white)
                            .frame(width: 68, alignment: .leading)

                        Slider(value: $engine.exposureEV, in: -3.0...3.0, step: 0.1)
                            .tint(.white)

                        Button("Reset") {
                            engine.exposureEV = 0.0
                        }
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(engine.exposureEV == 0 ? 0.35 : 0.9))
                        .frame(minWidth: 48, minHeight: 44)
                        .disabled(engine.exposureEV == 0)
                    }

                case .iso:
                    HStack(spacing: 10) {
                        Button {
                            engine.isManualExposure.toggle()
                            engine.updateExposureControls()
                        } label: {
                            Text(engine.isManualExposure ? "Manual" : "Auto")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(engine.isManualExposure ? .black : .white)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 36)
                                .background(
                                    engine.isManualExposure ? Color.white : Color.white.opacity(0.14),
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(AppleGlassPressStyle())

                        if engine.isManualExposure {
                            Text("ISO \(Int(engine.manualISO))")
                                .font(.system(size: 13, weight: .medium, design: .monospaced))
                                .foregroundStyle(.white)
                                .frame(width: 72, alignment: .leading)

                            Slider(value: $engine.manualISO, in: engine.minISO...max(engine.maxISO, engine.minISO + 1))
                                .tint(.white)
                                .onChange(of: engine.manualISO) { _, _ in
                                    engine.updateExposureControls()
                                }

                            Button {
                                engine.lock180DegreeShutter.toggle()
                                engine.updateExposureControls()
                            } label: {
                                Text(engine.lock180DegreeShutter ? "180°" : "360°")
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 10)
                                    .frame(minHeight: 36)
                                    .background(Color.white.opacity(0.16), in: Capsule())
                            }
                            .buttonStyle(AppleGlassPressStyle())
                        } else {
                            Text("Continuous Auto Exposure")
                                .font(.system(size: 13))
                                .foregroundStyle(.white.opacity(0.6))
                            Spacer()
                        }
                    }
                    .frame(minHeight: 44)

                case .wb:
                    HStack(spacing: 10) {
                        Button {
                            engine.isWhiteBalanceLocked.toggle()
                            engine.updateWhiteBalance()
                        } label: {
                            Text(engine.isWhiteBalanceLocked ? "Locked" : "Auto")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(engine.isWhiteBalanceLocked ? .black : .white)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 36)
                                .background(
                                    engine.isWhiteBalanceLocked ? Color.white : Color.white.opacity(0.14),
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(AppleGlassPressStyle())

                        if engine.isWhiteBalanceLocked {
                            Text("\(Int(engine.whiteBalanceKelvin))K")
                                .font(.system(size: 13, weight: .medium, design: .monospaced))
                                .foregroundStyle(.white)
                                .frame(width: 58, alignment: .leading)

                            Slider(value: $engine.whiteBalanceKelvin, in: 2800...8000, step: 100)
                                .tint(.white)
                                .onChange(of: engine.whiteBalanceKelvin) { _, _ in
                                    engine.updateWhiteBalance()
                                }
                        } else {
                            Text("Continuous Auto White Balance")
                                .font(.system(size: 13))
                                .foregroundStyle(.white.opacity(0.6))
                            Spacer()
                        }
                    }
                    .frame(minHeight: 44)

                case .focus:
                    HStack(spacing: 10) {
                        Button {
                            engine.isManualFocus.toggle()
                            engine.updateFocusControls()
                        } label: {
                            Text(engine.isManualFocus ? "Manual" : "Auto")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(engine.isManualFocus ? .black : .white)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 36)
                                .background(
                                    engine.isManualFocus ? Color.white : Color.white.opacity(0.14),
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(AppleGlassPressStyle())

                        if engine.isManualFocus {
                            Text(String(format: "%.2f", engine.manualLensPosition))
                                .font(.system(size: 13, weight: .medium, design: .monospaced))
                                .foregroundStyle(.white)
                                .frame(width: 44, alignment: .leading)

                            Slider(value: $engine.manualLensPosition, in: 0.0...1.0)
                                .tint(.white)
                                .onChange(of: engine.manualLensPosition) { _, _ in
                                    engine.updateFocusControls()
                                }
                        } else {
                            Text("Tap image to focus · Hold to lock")
                                .font(.system(size: 13))
                                .foregroundStyle(.white.opacity(0.6))
                            Spacer()
                        }
                    }
                    .frame(minHeight: 44)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .modifier(GlassSurfaceModifier(reduceTransparency: reduceTransparency, shape: RoundedRectangle(cornerRadius: 22, style: .continuous)))
    }

    // MARK: - Optical Lens Dial (`44x44pt` touch targets, Apple Camera proportion)

    private var lensDialCapsule: some View {
        HStack(spacing: 4) {
            ForEach(engine.availableLenses) { lens in
                let isSelected = (engine.selectedLens == lens)
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    engine.setLens(lens)
                } label: {
                    Text(lens.rawValue)
                        .font(.system(size: 13, weight: isSelected ? .bold : .medium, design: .rounded))
                        .foregroundStyle(isSelected ? .white : .white.opacity(0.65))
                        .frame(minWidth: 44, minHeight: 38)
                        .background(
                            isSelected ? Color.white.opacity(0.22) : Color.clear,
                            in: Capsule()
                        )
                }
                .buttonStyle(AppleGlassPressStyle())
                .disabled(engine.isRecording)
                .accessibilityLabel("Camera Lens \(lens.rawValue)")
            }
        }
        .padding(4)
        .modifier(GlassSurfaceModifier(reduceTransparency: reduceTransparency, shape: Capsule()))
    }

    // MARK: - Primary Shutter Row

    private var shutterRow: some View {
        HStack {
            // Left: Recorded Clips Vault (`48x48pt` monochrome glass circle)
            Button {
                showCapturesSheet = true
            } label: {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 48)
                    .modifier(GlassSurfaceModifier(reduceTransparency: reduceTransparency, shape: Circle()))
            }
            .buttonStyle(AppleGlassPressStyle())
            .disabled(engine.isRecording)
            .opacity(engine.isRecording ? 0.35 : 1.0)
            .accessibilityLabel("Recorded Video Clips")

            Spacer()

            // Center: Precision Apple Video Shutter (`76x76pt`)
            Button {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                engine.toggleRecording()
            } label: {
                ZStack {
                    Circle()
                        .strokeBorder(Color.white, lineWidth: 3.5)
                        .frame(width: 76, height: 76)

                    RoundedRectangle(cornerRadius: engine.isRecording ? 8 : 32, style: .continuous)
                        .fill(Color(red: 1.0, green: 0.23, blue: 0.24))
                        .frame(
                            width: engine.isRecording ? 28 : 62,
                            height: engine.isRecording ? 28 : 62
                        )
                        .animation(
                            reduceMotion ? .none : .spring(response: 0.24, dampingFraction: 0.8),
                            value: engine.isRecording
                        )
                }
            }
            .buttonStyle(AppleGlassPressStyle())
            .accessibilityLabel(engine.isRecording ? "Stop Recording" : "Start Recording")

            Spacer()

            // Right: Manual Cinema Controls Toggle (`48x48pt` monochrome glass circle)
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                withAnimation(reduceMotion ? .none : .spring(response: 0.28, dampingFraction: 0.86)) {
                    showManualPanel.toggle()
                }
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(showManualPanel ? .black : .white)
                    .frame(width: 48, height: 48)
                    .background {
                        if showManualPanel {
                            Circle().fill(Color.white)
                        } else {
                            Circle().fill(Color.clear)
                                .modifier(GlassSurfaceModifier(reduceTransparency: reduceTransparency, shape: Circle()))
                        }
                    }
            }
            .buttonStyle(AppleGlassPressStyle())
            .accessibilityLabel(showManualPanel ? "Hide Manual Controls" : "Show Manual Controls")
        }
    }

    // MARK: - Focus Trigger & Spring Animation

    private func handleFocusTrigger(sensorPt: CGPoint, viewPt: CGPoint, lockAEAF: Bool) {
        engine.focusAtNormalizedPoint(sensorPt, lockAEAF: lockAEAF)

        focusReticlePoint = viewPt
        reticleDimmed = false

        if !reduceMotion {
            reticleScale = 1.32
            withAnimation(.spring(response: 0.24, dampingFraction: 0.75)) {
                reticleScale = 1.0
            }
        } else {
            reticleScale = 1.0
        }

        scheduleReticleFade(locked: lockAEAF)
    }

    private func scheduleReticleFade(locked: Bool) {
        let token = UUID()
        reticleDismissID = token

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            guard reticleDismissID == token else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                reticleDimmed = true
            }
        }

        if !locked {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.4) {
                guard reticleDismissID == token, !engine.isAEAFLocked else { return }
                withAnimation(.easeOut(duration: 0.25)) {
                    focusReticlePoint = nil
                }
            }
        }
    }

    private static func formatTimecode(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let hrs = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        return String(format: "%02d:%02d:%02d", hrs, mins, secs)
    }
}

// MARK: - Liquid Glass Surface Modifier (Honors Reduce Transparency per `liquid-glass.md`)

private struct GlassSurfaceModifier<S: InsettableShape>: ViewModifier {
    let reduceTransparency: Bool
    var isEmphasized: Bool = false
    let shape: S

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(
                    shape.fill(isEmphasized ? Color(white: 0.24) : Color(white: 0.12))
                )
                .overlay(
                    shape.strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5)
                )
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .background(
                    shape.fill(isEmphasized ? Color.white.opacity(0.16) : Color.black.opacity(0.28))
                )
                .overlay(
                    shape.strokeBorder(Color.white.opacity(isEmphasized ? 0.28 : 0.14), lineWidth: 0.5)
                )
        }
    }
}

// MARK: - Monochromatic Apple Camera Focus Reticle + Vertical EV Sun Track

private struct AppleFocusReticleView: View {
    let isLocked: Bool
    let isAdjusting: Bool
    let exposureEV: Float

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Rectangle()
                    .strokeBorder(Color.white, lineWidth: isLocked ? 1.6 : 1.1)
                    .frame(width: 72, height: 72)

                // Four subtle inward tick marks matching Apple Camera reticle geometry
                VStack {
                    Rectangle().fill(Color.white).frame(width: 1.1, height: 6)
                    Spacer()
                    Rectangle().fill(Color.white).frame(width: 1.1, height: 6)
                }
                .frame(width: 72, height: 72)

                HStack {
                    Rectangle().fill(Color.white).frame(width: 6, height: 1.1)
                    Spacer()
                    Rectangle().fill(Color.white).frame(width: 6, height: 1.1)
                }
                .frame(width: 72, height: 72)
            }
            .opacity(isAdjusting ? 0.65 : 1.0)
            .animation(.easeInOut(duration: 0.18), value: isAdjusting)

            // Vertical Monochrome Exposure Indicator (-3 .. +3 EV)
            GeometryReader { geo in
                let h = geo.size.height
                let normalized = CGFloat((min(max(exposureEV, -3.0), 3.0) + 3.0) / 6.0)
                let sunY = h * (1.0 - normalized)

                ZStack {
                    Capsule()
                        .fill(Color.white.opacity(0.32))
                        .frame(width: 1.5, height: h)

                    Image(systemName: "sun.max.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(3)
                        .background(Color.black.opacity(0.45), in: Circle())
                        .position(x: geo.size.width * 0.5, y: min(max(sunY, 8), h - 8))
                }
            }
            .frame(width: 20, height: 72)
        }
    }
}

// MARK: - Monochrome Luma Histogram

private struct MonochromeHistogramView: View {
    let bins: [Float]

    var body: some View {
        Canvas { context, size in
            let count = max(bins.count, 1)
            let stepW = size.width / CGFloat(count)
            var path = Path()
            path.move(to: CGPoint(x: 0, y: size.height))
            for i in 0..<count {
                let x = CGFloat(i) * stepW
                let h = CGFloat(min(max(bins[i], 0), 1)) * size.height
                path.addLine(to: CGPoint(x: x, y: size.height - h))
            }
            path.addLine(to: CGPoint(x: size.width, y: size.height))
            path.closeSubpath()
            context.fill(path, with: .color(.white.opacity(0.82)))
        }
    }
}
