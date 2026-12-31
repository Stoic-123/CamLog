import SwiftUI

struct CinemaCameraView: View {
    @ObservedObject var engine: LogCameraEngine
    @ObservedObject var lutManager: CubeLUTManager

    @State private var showLUTDrawer = false
    @State private var showCapturesSheet = false
    @State private var showProSliders = false
    @State private var focusReticlePoint: CGPoint?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // 1. Real-Time 60fps Metal Apple Log + 3D LUT Viewfinder
            MetalViewfinderView(
                processor: engine.metalProcessor,
                frameGuide: engine.frameGuide,
                isFrontCamera: engine.selectedLens == .front
            ) { normPt, viewPt in
                engine.focusAtNormalizedPoint(normPt)
                withAnimation(.easeOut(duration: 0.18)) {
                    focusReticlePoint = viewPt
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) {
                    withAnimation { focusReticlePoint = nil }
                }
            }
            .ignoresSafeArea()

            // Tap-to-Focus Reticle
            if let pt = focusReticlePoint {
                RoundedRectangle(cornerRadius: 4)
                    .stroke(Color.yellow, lineWidth: 1.5)
                    .frame(width: 68, height: 68)
                    .position(pt)
                    .allowsHitTesting(false)
            }

            // Recording Red Tally Frame Border
            if engine.isRecording {
                RoundedRectangle(cornerRadius: 18)
                    .stroke(Color.red.opacity(0.85), lineWidth: 3)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }

            // 2. Cinema HUD Overlay
            VStack(spacing: 10) {
                topTelemetryBar
                modeAndCodecStrip

                if let banner = engine.statusBanner {
                    Text(banner)
                        .font(.caption)
                        .fontWeight(.medium)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .transition(.opacity)
                }

                Spacer()

                if showProSliders {
                    proManualControlsPanel
                }

                bottomDeck
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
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
        }
        .sheet(isPresented: $showCapturesSheet) {
            CapturesLibraryView()
                .presentationDetents([.medium, .large])
        }
    }

    // MARK: - Top Cinema Telemetry Bar

    private var topTelemetryBar: some View {
        HStack(spacing: 10) {
            // Timecode + REC Tally
            HStack(spacing: 6) {
                Circle()
                    .fill(engine.isRecording ? Color.red : Color.gray.opacity(0.5))
                    .frame(width: 9, height: 9)
                Text(Self.formatTimecode(engine.recordingDuration))
                    .font(.system(size: 14, weight: .bold, design: .monospaced))
                    .foregroundStyle(engine.isRecording ? .red : .white)
                if engine.isRecording {
                    Text(CapturesLibraryView.formatBytes(engine.recordedBytes))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.8))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.68), in: Capsule())

            Spacer()

            // Active Format & Apple Log Badge
            Text(engine.activeResolutionBadge)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.yellow)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.68), in: Capsule())

            Spacer()

            // Live 64-bin Apple Log Luma Histogram + FPS/Thermal
            HStack(spacing: 8) {
                MiniHistogramView(bins: engine.histogramBins)
                    .frame(width: 56, height: 22)

                VStack(alignment: .trailing, spacing: 1) {
                    Text(String(format: "%.0f FPS", engine.measuredFPS))
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                    Text(engine.thermalStateLabel)
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundStyle(thermalColor)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Color.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private var thermalColor: Color {
        switch engine.thermalStateLabel {
        case "Nominal": return .green
        case "Warm": return .yellow
        case "Hot": return .orange
        default: return .red
        }
    }

    // MARK: - Dual-Engine Mode, FPS, Codec & Guide Strip

    private var modeAndCodecStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // Dual Engine Selector Menu
                Menu {
                    ForEach(CaptureEngineMode.allCases) { mode in
                        Button {
                            engine.setEngineMode(mode)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(mode.rawValue)
                                Text(mode.subtitle)
                            }
                        }
                    }
                } label: {
                    pillLabel(title: engine.engineMode.shortBadge, icon: "sensor.tag.radiowaves.forward.fill", active: true)
                }
                .disabled(engine.isRecording)

                // FPS Picker
                ForEach([24.0, 30.0, 60.0], id: \.self) { fps in
                    let disabledInMode = (engine.engineMode == .trueRAWOpenGate && fps > 24.0) ||
                                         (engine.engineMode == .openGate10Bit && fps > 30.0)
                    Button {
                        engine.setTargetFPS(fps)
                    } label: {
                        Text("\(Int(fps))p")
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundStyle(engine.targetFPS == fps ? .black : (disabledInMode ? .gray.opacity(0.4) : .white))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(engine.targetFPS == fps ? Color.yellow : Color.black.opacity(0.62), in: Capsule())
                    }
                    .disabled(engine.isRecording || disabledInMode)
                }

                // 10-bit Codec / Bitrate Picker
                Menu {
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
                } label: {
                    pillLabel(title: engine.codecOption.shortBadge, icon: "film", active: false)
                }
                .disabled(engine.isRecording)

                // Open Gate Frame Guide Toggle
                Button {
                    let all = FrameGuideOption.allCases
                    if let idx = all.firstIndex(of: engine.frameGuide) {
                        engine.frameGuide = all[(idx + 1) % all.count]
                    }
                } label: {
                    pillLabel(
                        title: engine.frameGuide.label,
                        icon: "viewfinder.rectangular",
                        active: engine.frameGuide != .none
                    )
                }
            }
        }
    }

    // MARK: - Expandable Manual Cinema Controls Panel

    private var proManualControlsPanel: some View {
        VStack(spacing: 10) {
            // Exposure EV Trim (Linear Rec.2020 Shader Gain)
            HStack(spacing: 10) {
                Text(String(format: "EV %+.1f", engine.exposureEV))
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .frame(width: 66, alignment: .leading)
                Slider(value: $engine.exposureEV, in: -3.0...3.0, step: 0.1)
                    .tint(.yellow)
                Button("0.0") { engine.exposureEV = 0.0 }
                    .font(.caption2.bold())
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.15), in: Capsule())
            }

            // Manual ISO + 180° Shutter Rule
            HStack(spacing: 10) {
                Button {
                    engine.isManualExposure.toggle()
                    engine.updateExposureControls()
                } label: {
                    Text(engine.isManualExposure ? "M-ISO" : "A-EXP")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(engine.isManualExposure ? .black : .white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(engine.isManualExposure ? Color.yellow : Color.white.opacity(0.16), in: Capsule())
                }

                if engine.isManualExposure {
                    Text("ISO \(Int(engine.manualISO))")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .frame(width: 64, alignment: .leading)
                    Slider(value: $engine.manualISO, in: engine.minISO...max(engine.maxISO, engine.minISO + 1))
                        .tint(.yellow)
                        .onChange(of: engine.manualISO) { _, _ in
                            engine.updateExposureControls()
                        }

                    Button {
                        engine.lock180DegreeShutter.toggle()
                        engine.updateExposureControls()
                    } label: {
                        Text(engine.lock180DegreeShutter ? "180°" : "360°")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(engine.lock180DegreeShutter ? .yellow : .white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(Color.white.opacity(0.14), in: Capsule())
                    }
                } else {
                    Text("Auto Sensor Exposure + 180° Target")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }

            // White Balance Kelvin Lock & Manual Focus
            HStack(spacing: 10) {
                Button {
                    engine.isWhiteBalanceLocked.toggle()
                    engine.updateWhiteBalance()
                } label: {
                    Text(engine.isWhiteBalanceLocked ? "\(Int(engine.whiteBalanceKelvin))K" : "AWB")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(engine.isWhiteBalanceLocked ? .black : .white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(engine.isWhiteBalanceLocked ? Color.yellow : Color.white.opacity(0.16), in: Capsule())
                }

                if engine.isWhiteBalanceLocked {
                    Slider(value: $engine.whiteBalanceKelvin, in: 2800...8000, step: 100)
                        .tint(.orange)
                        .onChange(of: engine.whiteBalanceKelvin) { _, _ in
                            engine.updateWhiteBalance()
                        }
                } else {
                    Button {
                        engine.isManualFocus.toggle()
                        engine.updateFocusControls()
                    } label: {
                        Text(engine.isManualFocus ? "MF \(String(format: "%.2f", engine.manualLensPosition))" : "AF")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(engine.isManualFocus ? .black : .white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(engine.isManualFocus ? Color.yellow : Color.white.opacity(0.16), in: Capsule())
                    }

                    if engine.isManualFocus {
                        Slider(value: $engine.manualLensPosition, in: 0.0...1.0)
                            .tint(.yellow)
                            .onChange(of: engine.manualLensPosition) { _, _ in
                                engine.updateFocusControls()
                            }
                    } else {
                        Spacer()
                    }
                }
            }
        }
        .padding(12)
        .background(Color.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - Bottom Cinema Control Deck

    private var bottomDeck: some View {
        VStack(spacing: 12) {
            // Lens Switcher + Pro Controls + Quick LUT Toggle
            HStack(spacing: 10) {
                HStack(spacing: 4) {
                    ForEach(engine.availableLenses) { lens in
                        Button {
                            engine.setLens(lens)
                        } label: {
                            Text(lens.rawValue)
                                .font(.system(size: 12, weight: .bold, design: .rounded))
                                .foregroundStyle(engine.selectedLens == lens ? .yellow : .white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                                .background(
                                    engine.selectedLens == lens ? Color.white.opacity(0.18) : Color.clear,
                                    in: Capsule()
                                )
                        }
                        .disabled(engine.isRecording)
                    }
                }
                .padding(3)
                .background(Color.black.opacity(0.65), in: Capsule())

                Spacer()

                // Quick Rec.709 / Custom LUT Toggle + Drawer Launcher
                Button {
                    showLUTDrawer = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "cube.transparent.fill")
                        Text(lutManager.mode.shortLabel)
                        if lutManager.bakeIntoRecording && lutManager.mode != .flatLog {
                            Text("BAKE")
                                .font(.system(size: 9, weight: .heavy))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.orange, in: Capsule())
                        }
                    }
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(lutManager.mode == .flatLog ? .white : .black)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .background(lutManager.mode == .flatLog ? Color.black.opacity(0.68) : Color.yellow, in: Capsule())
                }
            }

            // Main Record Shutter Row
            HStack {
                // Pro Sliders Toggle
                Button {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        showProSliders.toggle()
                    }
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 18, weight: .semibold))
                        Text("PRO")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                    }
                    .foregroundStyle(showProSliders ? .yellow : .white)
                    .frame(width: 56, height: 56)
                    .background(Color.black.opacity(0.65), in: Circle())
                }

                Spacer()

                // Tactile Cinema Record Trigger
                Button {
                    engine.toggleRecording()
                } label: {
                    ZStack {
                        Circle()
                            .stroke(Color.white, lineWidth: 4)
                            .frame(width: 76, height: 76)

                        RoundedRectangle(cornerRadius: engine.isRecording ? 8 : 34)
                            .fill(Color.red)
                            .frame(
                                width: engine.isRecording ? 30 : 62,
                                height: engine.isRecording ? 30 : 62
                            )
                            .animation(.spring(response: 0.22, dampingFraction: 0.78), value: engine.isRecording)
                    }
                }

                Spacer()

                // Recorded Apple Log Clips Library
                Button {
                    showCapturesSheet = true
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: "film.stack")
                            .font(.system(size: 18, weight: .semibold))
                        Text("CLIPS")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                    }
                    .foregroundStyle(.white)
                    .frame(width: 56, height: 56)
                    .background(Color.black.opacity(0.65), in: Circle())
                }
                .disabled(engine.isRecording)
            }
        }
    }

    private func pillLabel(title: String, icon: String, active: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
            Text(title)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
        }
        .foregroundStyle(active ? .black : .white)
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(active ? Color.yellow : Color.black.opacity(0.62), in: Capsule())
    }

    private static func formatTimecode(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let hrs = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        return String(format: "%02d:%02d:%02d", hrs, mins, secs)
    }
}

struct MiniHistogramView: View {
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
            context.fill(path, with: .color(.yellow.opacity(0.75)))
        }
    }
}
