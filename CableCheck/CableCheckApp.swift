import SwiftUI

@main
struct CableCheckApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel()
    @AppStorage(Design.key) private var design = Design.instrument

    var body: some Scene {
        Window("CableCheck", id: "main") {
            RootView()
                .environmentObject(model)
                .environmentObject(model.log)
                .environmentObject(model.activity)
                .environmentObject(model.audio)
                .environmentObject(model.timecode)
                .environmentObject(model.midi)
                .environmentObject(model.osc)
                .environmentObject(model.dmx)
                .environmentObject(model.net)
                .environmentObject(model.ptp)
                .frame(minWidth: 1200, minHeight: 720)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 880)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About CableCheck") { AboutPanel.show() }
            }
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .help) {
                Button("CableCheck Support") { NSWorkspace.shared.open(AppInfo.support) }
                Button("ScaenaLabs Website") { NSWorkspace.shared.open(AppInfo.studio) }
            }
            // View menu.
            CommandGroup(before: .toolbar) {
                Picker("Design", selection: $design) {
                    ForEach(Design.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.inline)
                Divider()
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Every design is dark. Set before the first window: preferredColorScheme comes later, and on a
    /// Mac in light mode the pop-up buttons drawn until then can stay black on black.
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

/// Owns the engines and the display timer that feeds the UI.
@MainActor
final class AppModel: ObservableObject {
    static let tickInterval = 1.0 / 30.0

    let log = LogStore()
    let activity = ActivityStore()
    let audio: AudioEngine
    let midi: MIDIEngine
    let timecode: TimecodeEngine
    let osc: OSCEngine
    let dmx: DMXEngine
    let net: RawEngine
    let ptp: PTPEngine

    private var timer: Timer?

    init() {
        let transport = TimecodeTransport()
        let receiver = MTCReceiver()
        audio = AudioEngine(log: log, activity: activity, transport: transport)
        midi = MIDIEngine(log: log, activity: activity, mtc: receiver)
        let artReceiver = ArtTimecodeReceiver(activity: activity)
        dmx = DMXEngine(log: log, activity: activity, timecode: artReceiver)
        timecode = TimecodeEngine(log: log, activity: activity, transport: transport,
                                  audio: audio, midi: midi, receiver: receiver,
                                  artReceiver: artReceiver, artnet: dmx.artnetSocket, artnetPort: dmx.artnetPort)
        osc = OSCEngine(log: log, activity: activity)
        net = RawEngine(log: log, activity: activity)
        ptp = PTPEngine(log: log, activity: activity)
        midi.onPortsChanged = { [weak timecode] in timecode?.refreshSender() }

        log.log(.system, source: "CableCheck", "Ready")
        audio.start()

        let timer = Timer(timeInterval: AppModel.tickInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        audio.tick(interval: AppModel.tickInterval)
        timecode.tick()
        midi.tick()
        osc.tick()
        dmx.tick()
        net.tick()
        ptp.tick()
        activity.tick()
        log.flush()
    }
}
