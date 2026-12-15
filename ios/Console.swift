import AVFoundation
import UIKit
import SwiftUI
import WebKit

private let output = TerminalOutput()
private let ptyInput = DispatchQueue(label: "ubox.pty", qos: .userInitiated)

private final class TerminalOutput {
    private let condition = NSCondition()
    private var data = Data()
    func append(_ bytes: Data) {
        condition.lock()
        while data.count > 1048576 { condition.wait() }
        data.append(bytes)
        condition.unlock()
    }
    func read() -> String? {
        condition.lock()
        defer { condition.unlock() }
        guard !data.isEmpty else { return nil }
        let block = data.prefix(32768)
        data.removeFirst(block.count)
        condition.broadcast()
        return block.base64EncodedString()
    }
}

private func sendPTY(_ data: Data) {
    ptyInput.async {
        data.withUnsafeBytes { bytes in
            guard let p = bytes.baseAddress else { return }
            var sent = 0
            while sent < bytes.count {
                let n = ub_input(p.advanced(by: sent), bytes.count - sent)
                if n > 0 { sent += Int(n) }
                else if n == -11 { usleep(5000) }
                else { return }
            }
        }
    }
}

private final class KeepAliveAudio {
    static let shared = KeepAliveAudio()
    private var player: AVAudioPlayer?
    private static func makeSilentWAV() -> Data {
        let samples = 8000
        var d = Data(capacity: 44 + samples)
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: "RIFF".utf8); u32(UInt32(36 + samples))
        d.append(contentsOf: "WAVEfmt ".utf8); u32(16); u16(1); u16(1); u32(8000); u32(8000); u16(1); u16(8)
        d.append(contentsOf: "data".utf8); u32(UInt32(samples))
        d.append(Data(repeating: 0x80, count: samples))
        return d
    }
    func setEnabled(_ enabled: Bool) {
        if enabled {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, options: [.mixWithOthers])
            try? session.setActive(true)
            if player == nil {
                player = try? AVAudioPlayer(data: Self.makeSilentWAV())
                player?.numberOfLoops = -1
                player?.volume = 0
            }
            if player?.isPlaying != true { player?.play() }
        } else {
            player?.stop()
            player = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}

final class UboxSettings: ObservableObject {
    static let shared = UboxSettings()
    private let defaults = UserDefaults.standard
    @Published var keepAlive: Bool {
        didSet { defaults.set(keepAlive, forKey: "ubox.keepAlive"); KeepAliveAudio.shared.setEnabled(keepAlive) }
    }
    @Published var keepAwake: Bool {
        didSet { defaults.set(keepAwake, forKey: "ubox.keepAwake"); UIApplication.shared.isIdleTimerDisabled = keepAwake }
    }
    @Published var cpuCores: Int {
        didSet { defaults.set(cpuCores, forKey: "ubox.cpuCores") }
    }
    @Published var memoryMB: Int {
        didSet { defaults.set(memoryMB, forKey: "ubox.memoryMB") }
    }
    @Published var defaultUser: String {
        didSet { defaults.set(defaultUser, forKey: "ubox.defaultUser") }
    }
    var hostCores: Int { min(max(ProcessInfo.processInfo.processorCount, 1), 16) }
    var hostMemoryMB: Int { min(max(Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024)), 512), 8192) }
    var effectiveCores: Int { cpuCores > 0 ? min(max(cpuCores, 1), 16) : hostCores }
    var effectiveMemoryMB: Int { memoryMB > 0 ? min(max(memoryMB, 512), 8192) : hostMemoryMB }
    private init() {
        keepAlive = defaults.bool(forKey: "ubox.keepAlive")
        keepAwake = defaults.bool(forKey: "ubox.keepAwake")
        cpuCores = defaults.integer(forKey: "ubox.cpuCores")
        memoryMB = defaults.integer(forKey: "ubox.memoryMB")
        defaultUser = defaults.string(forKey: "ubox.defaultUser") ?? "root"
    }
    func applyRuntime() {
        KeepAliveAudio.shared.setEnabled(keepAlive)
        UIApplication.shared.isIdleTimerDisabled = keepAwake
    }
}

private func rootfsURL() throws -> URL {
    let base = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    return base.appendingPathComponent("Ubuntu-26.04", isDirectory: true)
}

private func note(_ text: String) { output.append(Data((text + "\r\n").utf8)) }

private func start(_ cols: Int32, _ rows: Int32) throws {
    let manager = FileManager.default
    let base = try manager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    let root = base.appendingPathComponent("Ubuntu-26.04", isDirectory: true)
    if !manager.fileExists(atPath: root.path) {
        let support = try manager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        let legacy = support.appendingPathComponent("Ubuntu-26.04", isDirectory: true)
        if manager.fileExists(atPath: legacy.path) {
            try manager.moveItem(at: legacy, to: root)
        } else {
            note("Installing Ubuntu 26.04.1 ARM64…")
            let temp = base.appendingPathComponent("Ubuntu.installing", isDirectory: true)
            if manager.fileExists(atPath: temp.path) { try manager.removeItem(at: temp) }
            try manager.createDirectory(at: temp, withIntermediateDirectories: false)
            guard let file = Bundle.main.path(forResource: "ubuntu", ofType: "ubz") else { throw CocoaError(.fileNoSuchFile) }
            let code = ub_install(file, temp.path)
            if code != 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
            try manager.moveItem(at: temp, to: root)
        }
    }
    let settings = UboxSettings.shared
    setenv("LINUXRUNNER_CPU_CORES", String(settings.effectiveCores), 1)
    setenv("LINUXRUNNER_MEMORY_MB", String(settings.effectiveMemoryMB), 1)
    let user = settings.defaultUser.trimmingCharacters(in: .whitespacesAndNewlines)
    setenv("UBOX_USER", user.isEmpty ? "root" : user, 1)
    let data = root.appendingPathComponent("data", isDirectory: true)
    let err = ub_start(data.path, cols, rows, { buf, n in
        if let buf { output.append(Data(bytes: buf, count: n)) }
    }, { code in note("\r\nShell exited (\(code)). Reopen Ubox to start a new session.") })
    if err != 0 { throw NSError(domain: "Ubuntu", code: Int(err)) }
}

private func directorySize(at url: URL) -> Int64 {
    let fm = FileManager.default
    guard let e = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .fileAllocatedSizeKey, .fileSizeKey], options: []) else { return 0 }
    var total: Int64 = 0
    for case let item as URL in e {
        if let vals = try? item.resourceValues(forKeys: [.isRegularFileKey, .fileAllocatedSizeKey, .fileSizeKey]), vals.isRegularFile == true {
            total += Int64(vals.fileAllocatedSize ?? vals.fileSize ?? 0)
        }
    }
    return total
}

struct SettingsSheet: View {
    @ObservedObject private var settings = UboxSettings.shared
    @Binding var isPresented: Bool
    @State private var storageText = "Calculating…"
    @State private var confirmReset = false
    @State private var resetNotice: String?

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("Session"), footer: Text("Background Keep-Alive uses a silent audio session (mixed with other audio) so Ubox stays active when switching apps. Swiping Ubox away in the App Switcher still terminates the process.")) {
                    Toggle("Background Keep-Alive", isOn: $settings.keepAlive)
                    Toggle("Keep Screen Awake", isOn: $settings.keepAwake)
                    Button("Restart Shell") {
                        isPresented = false
                        sendPTY(Data("\u{03}\r exit\r".utf8))
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            sendPTY(Data("\r".utf8))
                        }
                    }
                }
                Section(header: Text("Hardware & Login (Next Launch)")) {
                    Picker("CPU Cores", selection: $settings.cpuCores) {
                        Text("Auto (\(settings.hostCores))").tag(0)
                        ForEach([2, 4, 6, 8], id: \.self) { n in Text("\(n) cores").tag(n) }
                    }
                    Picker("Memory Limit", selection: $settings.memoryMB) {
                        Text("Auto (\(settings.hostMemoryMB) MB)").tag(0)
                        Text("1 GB").tag(1024)
                        Text("2 GB").tag(2048)
                        Text("4 GB").tag(4096)
                        Text("6 GB").tag(6144)
                        Text("8 GB").tag(8192)
                    }
                    HStack {
                        Text("Default User")
                        Spacer()
                        TextField("root", text: $settings.defaultUser)
                            .multilineTextAlignment(.trailing)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                            .foregroundColor(.secondary)
                    }
                }
                Section(header: Text("Storage")) {
                    HStack {
                        Text("Ubuntu 26.04 RootFS")
                        Spacer()
                        Text(storageText).foregroundColor(.secondary)
                    }
                    Button("Reset RootFS…", role: .destructive) { confirmReset = true }
                    if let resetNotice { Text(resetNotice).font(.footnote).foregroundColor(.orange) }
                }
            }
            .navigationTitle("Ubox Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { isPresented = false }
                }
            }
            .onAppear { measureStorage() }
            .alert("Reset Ubuntu RootFS?", isPresented: $confirmReset) {
                Button("Cancel", role: .cancel) {}
                Button("Reset", role: .destructive) { resetRootFS() }
            } message: {
                Text("This permanently deletes Documents/Ubuntu-26.04 and all files inside it. Reopen Ubox afterward to reinstall a fresh Ubuntu 26.04 environment.")
            }
        }
        .preferredColorScheme(.dark)
        .tint(.mint)
    }

    private func measureStorage() {
        DispatchQueue.global(qos: .utility).async {
            let text: String
            if let url = try? rootfsURL(), FileManager.default.fileExists(atPath: url.path) {
                let bytes = directorySize(at: url)
                text = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            } else {
                text = "Not installed"
            }
            DispatchQueue.main.async { storageText = text }
        }
    }

    private func resetRootFS() {
        ub_flush()
        do {
            let url = try rootfsURL()
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            storageText = "Removed"
            resetNotice = "RootFS deleted. Reopen Ubox to reinstall Ubuntu 26.04."
        } catch {
            resetNotice = "Failed to remove RootFS: \(error.localizedDescription)"
        }
    }
}

struct TerminalContainer: View {
    @State private var showSettings = false
    var body: some View {
        ConsoleView(showSettings: $showSettings)
            .onAppear { UboxSettings.shared.applyRuntime() }
            .sheet(isPresented: $showSettings) {
                SettingsSheet(isPresented: $showSettings)
            }
    }
}

struct ConsoleView: UIViewRepresentable {
    @Binding var showSettings: Bool
    func makeCoordinator() -> Bridge { Bridge(openSettings: { showSettings = true }) }
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator, name: "pty")
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.isOpaque = false
        view.backgroundColor = .black
        view.scrollView.isScrollEnabled = false
        view.scrollView.contentInsetAdjustmentBehavior = .never
        context.coordinator.web = view
        if let url = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Web") {
            view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.openSettings = { showSettings = true }
    }
    static func dismantleUIView(_ view: WKWebView, coordinator: Bridge) {
        coordinator.timer?.invalidate()
        view.configuration.userContentController.removeScriptMessageHandler(forName: "pty")
    }
    final class Bridge: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        weak var web: WKWebView?
        var timer: Timer?
        var openSettings: () -> Void
        private var writing = false
        private var launched = false
        init(openSettings: @escaping () -> Void) { self.openSettings = openSettings }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(action.request.url?.isFileURL == true && action.targetFrame?.isMainFrame == true ? .allow : .cancel)
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { writing = false; webView.reload() }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any] else { return }
            if let cols = body["cols"] as? Int32, let rows = body["rows"] as? Int32, (1...4096).contains(cols), (1...4096).contains(rows) {
                if !launched {
                    launched = true
                    timer = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] _ in self?.drain() }
                    ptyInput.async {
                        do { try start(cols, rows) } catch { note("Could not start Ubuntu. \(error.localizedDescription)") }
                    }
                } else { ptyInput.async { ub_resize(cols, rows) } }
            } else if let encoded = body["input"] as? String, let data = Data(base64Encoded: encoded), data.count <= 1048576 {
                sendPTY(data)
            } else if body["ack"] != nil {
                writing = false
            } else if let text = body["copy"] as? String {
                DispatchQueue.main.async { UIPasteboard.general.string = text }
            } else if body["paste"] != nil {
                DispatchQueue.main.async { [weak self] in
                    let text = UIPasteboard.general.string ?? ""
                    guard !text.isEmpty, let view = self?.web else { return }
                    let encoded = Data(text.utf8).base64EncodedString()
                    view.evaluateJavaScript("window.receivePaste('\(encoded)')", completionHandler: nil)
                }
            } else if let style = body["haptic"] as? String {
                DispatchQueue.main.async {
                    let generator = UIImpactFeedbackGenerator(style: style == "medium" ? .medium : .light)
                    generator.impactOccurred()
                }
            } else if let raw = body["openURL"] as? String, let url = URL(string: raw),
                      let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                DispatchQueue.main.async { UIApplication.shared.open(url, options: [:], completionHandler: nil) }
            } else if body["settings"] != nil {
                DispatchQueue.main.async { [weak self] in self?.openSettings() }
            }
        }
        private func drain() {
            guard !writing, let view = web, let encoded = output.read() else { return }
            writing = true
            view.evaluateJavaScript("receive('\(encoded)')") { [weak self] _, error in if error != nil { self?.writing = false } }
        }
    }
}
