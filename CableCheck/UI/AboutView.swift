import AppKit
import SwiftUI

/// What the About window says about the app.
enum AppInfo {
    static let version = value("CFBundleShortVersionString")
    static let build = value("CFBundleVersion")
    static let copyright = value("NSHumanReadableCopyright").replacingOccurrences(of: "Copyright ", with: "")
    /// The Art-Net specification requires this credit from every product that implements the protocol.
    static let artNet = "Art-Net™ Designed by and Copyright Artistic Licence Engineering Ltd"
    static let studio = URL(string: "https://scaenalabs.com")!
    static let support = URL(string: "https://scaenalabs.com/cablecheck/")!
    static let sourceCode = URL(string: "https://github.com/StefanStr95/CableCheck")!
    static let license = URL(string: "https://github.com/StefanStr95/CableCheck/blob/main/LICENSE")!

    static var system: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(version.majorVersion).\(version.minorVersion)"
    }

    /// The half of the universal app that is running: Rosetta counts as Intel.
    static var processor: String {
        #if arch(arm64)
        return "Apple silicon"
        #else
        return "Intel"
        #endif
    }

    private static func value(_ key: String) -> String {
        Bundle.main.object(forInfoDictionaryKey: key) as? String ?? "—"
    }
}

/// The About window. A panel, so that it does not keep the app running once the main window is closed.
final class AboutPanel: NSPanel {
    private static var shared: AboutPanel?

    static func show() {
        let panel = shared ?? AboutPanel()
        if shared == nil {
            shared = panel
            panel.center()
        }
        panel.makeKeyAndOrderFront(nil)
    }

    private init() {
        super.init(contentRect: .zero, styleMask: [.titled, .closable, .fullSizeContentView],
                   backing: .buffered, defer: true)
        title = "About CableCheck"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        appearance = NSAppearance(named: .darkAqua)
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
        let content = NSHostingView(rootView: AboutView())
        // The view reaches under the title bar and leaves room for the close button itself.
        content.safeAreaRegions = []
        content.sizingOptions = []
        // Inside a plain view: as the content view itself, the hosting view makes the window
        // higher by the title bar.
        let container = NSView(frame: NSRect(origin: .zero, size: AboutView.size))
        content.frame = container.bounds
        content.autoresizingMask = [.width, .height]
        container.addSubview(content)
        contentView = container
        setFrame(NSRect(origin: .zero, size: AboutView.size), display: false)
    }

    /// Escape closes the window.
    override func cancelOperation(_ sender: Any?) { close() }
}

struct AboutView: View {
    /// Fits every design.
    static let size = NSSize(width: 440, height: 406)

    @AppStorage(Design.key) private var design = Design.instrument

    var body: some View {
        // As in RootView: the views read the design while they build.
        let _ = (Theme.design = design)
        VStack(alignment: .leading, spacing: 18) {
            header
            RatingPlate()
            VStack(alignment: .leading, spacing: 6) {
                Text("Free software, without any warranty.")
                Text(AppInfo.artNet)
            }
            .font(Theme.isModern ? Theme.mono(10) : Theme.label(Theme.isSonaCue ? 11.5 : 12))
            .foregroundStyle(Theme.dim)
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button(Theme.isSonaCue ? "ScaenaLabs" : "SCAENALABS") { NSWorkspace.shared.open(AppInfo.studio) }
                    .help(AppInfo.studio.absoluteString)
                Button(Theme.legend("SOURCE CODE")) { NSWorkspace.shared.open(AppInfo.sourceCode) }
                    .help(AppInfo.sourceCode.absoluteString)
                Button(Theme.legend("LICENSE")) { NSWorkspace.shared.open(AppInfo.license) }
                    .help("GNU General Public License, version 3")
            }
            .buttonStyle(HWButtonStyle())
        }
        .id(design)
        .padding(.horizontal, 28)
        .padding(.top, 44)
        .padding(.bottom, 26)
        .frame(width: AboutView.size.width, height: AboutView.size.height, alignment: .topLeading)
        .background(Faceplate())
    }

    private var header: some View {
        HStack(spacing: 14) {
            BrandMark()
                .frame(width: 50, height: 50)
            VStack(alignment: .leading, spacing: Theme.isInstrument ? -5 : 3) {
                Text(Theme.isSonaCue ? "CableCheck" : "CABLECHECK")
                    .font(Theme.isModern ? Theme.mono(26, .heavy) : Theme.title(44))
                    .foregroundStyle(Theme.text)
                Text(Theme.legend("SIGNAL TESTER"))
                    .font(Theme.isModern ? Theme.mono(11, .semibold) : Theme.label(14))
                    .tracking(Theme.isSonaCue ? 0 : Theme.isModern ? 2 : 1.2)
                    .foregroundStyle(Theme.dim)
            }
            .offset(y: Theme.isInstrument ? 4 : 0)
        }
    }
}

/// The rating plate from the back of an instrument: printed cells on a plate held by four screws.
private struct RatingPlate: View {
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                cell("VERSION", AppInfo.version)
                rule(vertical: true)
                cell("BUILD", AppInfo.build)
                rule(vertical: true)
                cell("LICENSE", "GNU GPL 3")
            }
            .fixedSize(horizontal: false, vertical: true)
            rule(vertical: false)
            cell("RUNNING ON", "\(AppInfo.system), \(AppInfo.processor)")
            rule(vertical: false)
            cell("COPYRIGHT", AppInfo.copyright)
        }
        .overlay(Rectangle().strokeBorder(Theme.isSonaCue ? .clear : line, lineWidth: 1))
        .padding(.vertical, Theme.isSonaCue ? 6 : 14)
        .padding(.horizontal, Theme.isInstrument ? 28 : Theme.isModern ? 14 : 4)
        .recessed(radius: 4)
        .overlay {
            if Theme.isInstrument {
                VStack {
                    HStack { Screw(angle: 24); Spacer(); Screw(angle: -38) }
                    Spacer()
                    HStack { Screw(angle: 71); Spacer(); Screw(angle: 8) }
                }
                .padding(8)
            }
        }
    }

    private var line: Color { Theme.isInstrument ? Theme.text.opacity(0.32) : Theme.edge }

    private func rule(vertical: Bool) -> some View {
        Rectangle().fill(line).frame(width: vertical ? 1 : nil, height: vertical ? nil : 1)
    }

    private func cell(_ caption: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            FieldLabel(caption)
            Text(value)
                .font(Theme.isModern ? Theme.mono(12, .semibold) : Theme.label(Theme.isSonaCue ? 13 : 15))
                .foregroundStyle(Theme.text)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }
}

/// Slotted screw head.
private struct Screw: View {
    let angle: Double

    var body: some View {
        Circle()
            .fill(LinearGradient(colors: [Color(hex: 0x7A766C), Color(hex: 0x3F3D38)], startPoint: .top, endPoint: .bottom))
            .overlay(Rectangle().fill(Color.black.opacity(0.75)).frame(height: 1.5).rotationEffect(.degrees(angle)))
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(Color.black.opacity(0.6), lineWidth: 0.75))
            .frame(width: 11, height: 11)
    }
}
