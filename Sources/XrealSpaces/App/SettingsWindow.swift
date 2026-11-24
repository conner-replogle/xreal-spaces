import AppKit
import ApplicationServices
import SwiftUI
import XrealSpacesCore

/// What the settings window can read and change. Implemented by AppController.
@MainActor
protocol SettingsActions: AnyObject {
    var currentSettings: Settings { get }
    var currentLayout: SpaceLayoutPreset { get }
    var calibrationStatus: String { get }
    var glassesStatus: String { get }
    func apply(_ change: (inout Settings) -> Void)
    func chooseLayout(_ p: SpaceLayoutPreset)
    func saveLayout(named: String)
    func deleteLayout(named: String)
    func setGlassesBrightness(_ level: Int)
    func showVirtualGlasses()
    func openLog()
    func setLevel(pitch: Double, roll: Double)
    func levelFromCurrentPose()
    func resetCurrentLayout()
    func recalibrateGyro()
}

@MainActor
final class SettingsModel: ObservableObject {
    weak var actions: SettingsActions?
    @Published var s: Settings
    @Published var layoutName: String
    @Published var calibration = ""
    @Published var glasses = ""
    @Published var screenRecording = false
    @Published var accessibility = false
    @Published var brightness = 6.0
    @Published var newLayoutName = "My Layout"
    private var timer: Timer?

    init(actions: SettingsActions) {
        self.actions = actions
        s = actions.currentSettings
        layoutName = actions.currentLayout.name
        refresh()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func refresh() {
        guard let a = actions else { return }
        s = a.currentSettings
        layoutName = a.currentLayout.name
        calibration = a.calibrationStatus
        glasses = a.glassesStatus
        screenRecording = CGPreflightScreenCaptureAccess()
        accessibility = AXIsProcessTrusted()
    }

    func set(_ change: @escaping (inout Settings) -> Void) {
        actions?.apply(change)
        refresh()
    }

    var layouts: [SpaceLayoutPreset] { SpaceLayoutPreset.builtIn + s.savedLayouts }
}

struct SettingsView: View {
    @ObservedObject var m: SettingsModel

    var body: some View {
        TabView {
            displayTab.tabItem { Label("Display", systemImage: "rectangle.3.group") }
            trackingTab.tabItem { Label("Tracking", systemImage: "gyroscope") }
            interactionTab.tabItem { Label("Interaction", systemImage: "cursorarrow.motionlines") }
            glassesTab.tabItem { Label("Glasses", systemImage: "eyeglasses") }
            permissionsTab.tabItem { Label("Permissions", systemImage: "lock.shield") }
        }
        .formStyle(.grouped)
        .padding(8)
        .frame(width: 600, height: 470)
    }

    private var displayTab: some View {
        Form {
            Picker("Mode", selection: Binding(get: { m.s.outputMode }, set: { v in m.set { $0.outputMode = v } })) {
                Text("Mac-tracked 3D — screens anywhere around you").tag(OutputMode.macTracked)
                Text("Glasses-anchored — the glasses hold one wide canvas").tag(OutputMode.glassesAnchored)
            }
            Picker("Layout", selection: Binding(get: { m.layoutName }, set: { name in
                if let p = m.layouts.first(where: { $0.name == name }) { m.actions?.chooseLayout(p); m.refresh() }
            })) {
                ForEach(m.layouts, id: \.name) { p in Text("\(p.name)  (\(p.screens.count) screens)").tag(p.name) }
            }
            HStack {
                Button("Reset Layout") { m.actions?.resetCurrentLayout(); m.refresh() }
                Text("puts every screen back to the layout's default position, size and distance").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                TextField("Save current layout as", text: $m.newLayoutName).frame(maxWidth: 220)
                Button("Save") { m.actions?.saveLayout(named: m.newLayoutName); m.refresh() }
                if m.s.savedLayouts.contains(where: { $0.name == m.layoutName }) {
                    Button("Delete \(m.layoutName)") { m.actions?.deleteLayout(named: m.layoutName); m.refresh() }
                }
            }
            Text("Arrange screens by hand in the glasses (push the pointer past a screen edge) or in Virtual Glasses: drag the bar above a screen to move it, its edges to resize, scroll over it to change distance.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Open Virtual Glasses…") { m.actions?.showVirtualGlasses() }
        }
    }

    private var trackingTab: some View {
        Form {
            LabeledContent("Latency compensation") {
                HStack {
                    Slider(value: Binding(get: { m.s.extraPrediction * 1000 }, set: { v in m.set { $0.extraPrediction = (v / 2).rounded() * 2 / 1000 } }), in: 0...50)
                    Text("\(Int(m.s.extraPrediction * 1000)) ms").monospacedDigit().frame(width: 52)
                }
            }
            Text("Shake your head gently and adjust until the screens hold still (also ⌃⌥← / ⌃⌥→ while wearing the glasses).")
                .font(.caption).foregroundStyle(.secondary)
            Picker("Tracking filter", selection: Binding(get: { m.s.classicFilter }, set: { v in m.set { $0.classicFilter = v } })) {
                Text("Kalman (new)").tag(false)
                Text("Classic").tag(true)
            }
            .pickerStyle(.segmented)
            Toggle("Car mode — cancel car turns and bumps with the MacBook's motion sensors",
                   isOn: Binding(get: { m.s.motionMode == .vehicle }, set: { v in m.set { $0.motionMode = v ? .vehicle : .world } }))
            if m.s.motionMode == .vehicle {
                LabeledContent("Car turn strength") {
                    HStack {
                        Slider(value: Binding(get: { m.s.carCompensationStrength * 100 }, set: { v in m.set { $0.carCompensationStrength = (v / 5).rounded() * 5 / 100 } }), in: 70...130)
                        Text("\(Int(m.s.carCompensationStrength * 100))%").monospacedDigit().frame(width: 52)
                    }
                }
                Text("Keep the MacBook on a seat or console, not on your lap.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Level") {
                LabeledContent("Pitch") {
                    HStack {
                        Slider(value: Binding(get: { m.s.levelPitch }, set: { v in m.actions?.setLevel(pitch: (v * 2).rounded() / 2, roll: m.s.levelRoll); m.refresh() }), in: -15...15)
                        Text(String(format: "%+.1f°", m.s.levelPitch)).monospacedDigit().frame(width: 52)
                    }
                }
                LabeledContent("Roll") {
                    HStack {
                        Slider(value: Binding(get: { m.s.levelRoll }, set: { v in m.actions?.setLevel(pitch: m.s.levelPitch, roll: (v * 2).rounded() / 2); m.refresh() }), in: -10...10)
                        Text(String(format: "%+.1f°", m.s.levelRoll)).monospacedDigit().frame(width: 52)
                    }
                }
                HStack {
                    Button("Level Now") { m.actions?.levelFromCurrentPose(); m.refresh() }
                    Button("Reset") { m.actions?.setLevel(pitch: 0, roll: 0); m.refresh() }
                }
                Text("Screens look tilted? Hold your head level, look straight ahead and press Level Now (or ⌃⌥L while wearing the glasses). Fine-tune with the sliders.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            LabeledContent("Gyro calibration") {
                HStack {
                    Text(m.calibration)
                    Button("Recalibrate") { m.actions?.recalibrateGyro(); m.refresh() }
                }
            }
            Text("Calibration happens automatically whenever the glasses rest still for 3 seconds; it is saved and reused.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Steady screens (extra smoothing; adds a little lag)",
                   isOn: Binding(get: { m.s.smoothingMinCutoff != nil }, set: { v in m.set { $0.smoothingMinCutoff = v ? 1.2 : nil } }))
        }
    }

    private var interactionTab: some View {
        Form {
            Toggle("Look to focus — the pointer moves to the screen you look at", isOn: Binding(get: { m.s.lookToFocus }, set: { v in m.set { $0.lookToFocus = v } }))
            Toggle("See-through when looking down at the keyboard or phone", isOn: Binding(get: { m.s.seeThrough }, set: { v in m.set { $0.seeThrough = v } }))
            Toggle("Curved screens", isOn: Binding(get: { (m.actions?.currentLayout.screens.first?.curvature ?? 1) > 0 }, set: { v in
                m.actions?.chooseLayout({ var l = m.actions!.currentLayout; for i in l.screens.indices { l.screens[i].curvature = v ? 1 : 0 }; return l }())
                m.refresh()
            }))
            Section("Shortcuts") {
                LabeledContent("Recenter", value: "⌃⌥R")
                LabeledContent("Level screens", value: "⌃⌥L")
                LabeledContent("Latency −/+", value: "⌃⌥← / ⌃⌥→")
                LabeledContent("Emergency stop", value: "⌃⌥X")
                LabeledContent("Leave the space pointer", value: "Esc")
            }
        }
    }

    private var glassesTab: some View {
        Form {
            LabeledContent("Glasses", value: m.glasses)
            LabeledContent("Brightness") {
                HStack {
                    Slider(value: $m.brightness, in: 0...9, step: 1) { editing in
                        if !editing { m.actions?.setGlassesBrightness(Int(m.brightness)) }
                    }
                    Text("\(Int(m.brightness))").monospacedDigit().frame(width: 24)
                }
            }
            if m.s.outputMode == .glassesAnchored {
                LabeledContent("Canvas scale") {
                    HStack {
                        Slider(value: Binding(get: { m.s.canvasPixelsPerDegree }, set: { v in m.set { $0.canvasPixelsPerDegree = (v * 2).rounded() / 2 } }), in: 32...52)
                        Text(String(format: "%.1f px/°", m.s.canvasPixelsPerDegree)).monospacedDigit().frame(width: 70)
                    }
                }
                Text("If screens jump slightly each time the glasses re-centre, adjust until the jumps disappear (takes effect the next time the glasses view starts).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Toggle("Set the glasses' own modes automatically (Follow / Anchor, stabilizer)",
                   isOn: Binding(get: { m.s.configureGlassesOnStart }, set: { v in m.set { $0.configureGlassesOnStart = v } }))
            Toggle("Start showing screens when the glasses are plugged in",
                   isOn: Binding(get: { m.s.autoStartOnPlug }, set: { v in m.set { $0.autoStartOnPlug = v } }))
        }
    }

    private var permissionsTab: some View {
        Form {
            permissionRow("Screen Recording", ok: m.screenRecording, why: "to show your screens in the glasses",
                          url: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
            permissionRow("Accessibility", ok: m.accessibility, why: "to rescue hidden windows and focus the screen you look at",
                          url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
            permissionRow("Local Network", ok: nil, why: "to read the glasses' head tracking (asked on first connect)",
                          url: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")
            Button("Open Log") { m.actions?.openLog() }
        }
    }

    private func permissionRow(_ name: String, ok: Bool?, why: String, url: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: ok == nil ? "questionmark.circle" : (ok! ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"))
                .foregroundStyle(ok == nil ? Color.secondary : (ok! ? Color.green : Color.orange))
            VStack(alignment: .leading) {
                Text(name)
                Text(why).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Open Settings") { NSWorkspace.shared.open(URL(string: url)!) }
        }
    }
}

@MainActor
final class SettingsWindowController {
    private var window: NSWindow?
    private var model: SettingsModel?

    func show(actions: SettingsActions) {
        if window == nil {
            let model = SettingsModel(actions: actions)
            self.model = model
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(m: model)))
            w.title = "XREAL Spaces Settings"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            window = w
        }
        model?.refresh()
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}
