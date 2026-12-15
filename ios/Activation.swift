import UIKit
import SwiftUI
import Combine
import Network

enum JITActivation {
    static var modern: Bool { ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 }
    static func openStikDebug(_ callback: @escaping (Bool) -> Void) {
        guard let bundle = Bundle.main.bundleIdentifier else { callback(false); return }
        var url = URLComponents()
        url.scheme = "stikdebug"
        url.host = "enable-jit"
        url.queryItems = [URLQueryItem(name: "bundle-id", value: bundle), URLQueryItem(name: "pid", value: String(getpid()))]
        if modern { url.queryItems?.append(URLQueryItem(name: "script-name", value: "universal.js")) }
        guard let target = url.url else { callback(false); return }
        UIApplication.shared.open(target, options: [:], completionHandler: callback)
    }
}

final class JITStatusModel: ObservableObject {
    static let shared = JITStatusModel()
    @Published private(set) var status = JITStatus()
    @Published var problem: String?
    private let queue = DispatchQueue(label: "ubox.jit")
    private var checking = false
    private var callbacks: [(JITStatus) -> Void] = []
    func refresh(completion: ((JITStatus) -> Void)? = nil) {
        if status.ready { completion?(status); return }
        if let completion { callbacks.append(completion) }
        guard !checking else { return }
        checking = true
        let modern = JITActivation.modern
        var armed = false
        if #available(iOS 26, *) {
            let setup = JITSetupModel.shared
            armed = setup.busy && !setup.pairing && setup.permitsReadinessProbe
        }
        let requested = armed
        queue.async {
            let attached = KDJITDebuggerConnected()
            let attempt = modern ? requested && attached : ub_debugged() || ub_permanent()
            var detail = [CChar](repeating: 0, count: 512)
            let success = attempt && ub_acquire(modern, &detail, 512) == 0
            let result = JITStatus(checked: true, ready: success, debuggerConnected: attached)
            let error = attempt && !success ? String(cString: detail) : nil
            DispatchQueue.main.async {
                self.problem = error
                self.status = result
                self.checking = false
                let waiting = self.callbacks
                self.callbacks.removeAll()
                for block in waiting { block(result) }
            }
        }
    }
}

@available(iOS 26, *)
struct ModernJIT: View {
    @ObservedObject var setup = JITSetupModel.shared
    @State private var importing = false
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Method", selection: $setup.method) {
                ForEach(setup.availableMethods) { method in Text(method.title).tag(method) }
            }.pickerStyle(.segmented).disabled(setup.busy)
            if setup.method == .builtIn {
                Text(setup.paired ? "Pairing file ready" : "Device pairing required").bold()
                if #available(iOS 27, *) {
                    Button("Pair on this iPhone") { setup.startPairing() }.disabled(setup.busy)
                }
                Button("Import pairing file") { importing = true }.disabled(setup.busy)
                if let pin = setup.pin { Text(pin).font(.largeTitle.monospaced()) }
                Button("Open LocalDevVPN") { setup.openVPN() }.disabled(setup.busy)
            } else {
                Text("Use universal.js for the Ubox process. Do not attach another debugger while enabling JIT.")
            }
            Text(setup.message).font(.callout).foregroundColor(.secondary)
            if let error = setup.error { Text(error).foregroundColor(.orange) }
            if setup.busy {
                HStack {
                    ProgressView()
                    Button("Cancel") { if setup.pairing { setup.cancelPairing() } else { setup.cancelHelper() } }
                }
            } else {
                Button("Enable JIT") { setup.activate() }.buttonStyle(.borderedProminent)
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.propertyList,.data]) { result in
            if let url = try? result.get() { setup.importPairing(url) }
        }
        .onOpenURL { url in _ = setup.handleURL(url) }
    }
}

@available(iOS 26, *)
struct AutoBuiltInJITOverlay: View {
    @ObservedObject var setup = JITSetupModel.shared
    @ObservedObject var check = JITStatusModel.shared
    @Binding var active: Bool
    @State private var started = false
    @State private var activating = false
    @State private var probe: NWConnection?
    @State private var deadline: DispatchWorkItem?
    var body: some View {
        Color.black.ignoresSafeArea()
            .onAppear { begin() }
            .onDisappear { cancelProbe() }
            .onChange(of: check.status.ready) { ready in
                if ready { cancelProbe(); active = false }
            }
            .onChange(of: setup.error) { err in
                if err != nil { cancelProbe(); active = false }
            }
            .onChange(of: setup.busy) { busy in
                if activating && !busy && !check.status.ready {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        if !check.status.ready && !setup.busy { active = false }
                    }
                }
            }
    }
    private func begin() {
        guard !started else { return }
        started = true
        check.refresh { status in
            if status.ready { active = false; return }
            setup.refreshPairing()
            guard setup.method == .builtIn, setup.paired else { active = false; return }
            probeLocalDevVPN()
        }
    }
    private func probeLocalDevVPN() {
        let conn = NWConnection(host: "10.7.0.1", port: 49152, using: .tcp)
        probe = conn
        var settled = false
        let finish: (Bool) -> Void = { connected in
            guard !settled else { return }
            settled = true
            cancelProbe()
            if connected {
                activating = true
                setup.activate()
            } else {
                active = false
            }
        }
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready: finish(true)
            case .failed: finish(false)
            default: break
            }
        }
        let work = DispatchWorkItem { finish(false) }
        deadline = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
        conn.start(queue: .main)
    }
    private func cancelProbe() {
        deadline?.cancel(); deadline = nil
        probe?.stateUpdateHandler = nil
        probe?.cancel(); probe = nil
    }
}

struct Gate: View {
    @ObservedObject private var check = JITStatusModel.shared
    @Environment(\.scenePhase) private var phase
    @State private var message = "Waiting for CS_DEBUGGED or TrollStore JIT entitlement."
    @State private var autoScreen: Bool
    init() {
        var shouldAuto = false
        if #available(iOS 26, *) {
            let setup = JITSetupModel.shared
            shouldAuto = setup.method == .builtIn && setup.paired && !JITStatusModel.shared.status.ready
        }
        _autoScreen = State(initialValue: shouldAuto)
    }
    var body: some View {
        Group {
            if check.status.ready {
                TerminalContainer()
            } else if autoScreen {
                if #available(iOS 26, *) {
                    AutoBuiltInJITOverlay(active: $autoScreen)
                } else {
                    Color.black.ignoresSafeArea().onAppear { autoScreen = false }
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading,spacing: 20) {
                        Text(">_  Ubox").font(.system(size: 32,weight: .bold,design: .monospaced)).foregroundColor(.mint)
                        Text("Ubuntu 26.04  /  ARM64 + x86_64").font(.system(.subheadline,design: .monospaced))
                        Divider()
                        Text("JIT is required to open the terminal").font(.headline)
                        if #available(iOS 26, *) { ModernJIT() } else {
                            Text(message).foregroundColor(.secondary)
                            Button("Enable via StikDebug") {
                                JITActivation.openStikDebug { if !$0 { message = "Could not open StikDebug." } }
                            }.buttonStyle(.borderedProminent)
                            Button("Check JIT again") { check.refresh() }
                        }
                        if let problem = check.problem { Text(problem).foregroundColor(.orange) }
                    }.padding(24).frame(maxWidth: 540, alignment: .leading)
                }
            }
        }.tint(.mint).preferredColorScheme(.dark)
        .onAppear { if !autoScreen { check.refresh() } }
        .onChange(of: phase) { value in
            if value == .active && !check.status.ready && !autoScreen {
                if #available(iOS 26, *) { JITSetupModel.shared.applicationBecameActive() }
                else { check.refresh() }
            } else if value == .background && check.status.ready { ub_flush() }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey:Any]? = nil) -> Bool {
        if #available(iOS 27, *) { JITSetupModel.shared.registerBackgroundPairing() }
        return true
    }
}

@main struct Ubox: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene { WindowGroup { Gate() } }
}
