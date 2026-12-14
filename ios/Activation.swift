import UIKit
import SwiftUI
import Combine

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

struct Gate: View {
    @ObservedObject private var check = JITStatusModel.shared
    @Environment(\.scenePhase) private var phase
    @State private var message = "Waiting for CS_DEBUGGED or TrollStore JIT entitlement."
    var body: some View {
        Group {
            if check.status.ready {
                ConsoleView()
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
        .onAppear { check.refresh() }
        .onChange(of: phase) { value in
            if value == .active && !check.status.ready {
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
