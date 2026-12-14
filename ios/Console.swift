import UIKit
import SwiftUI
import WebKit

private let output = TerminalOutput()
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
private func note(_ text: String) { output.append(Data((text + "\r\n").utf8)) }
private func start(_ cols: Int32, _ rows: Int32) throws {
    let manager = FileManager.default
    let base = try manager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    let root = base.appendingPathComponent("Ubuntu-26.04",isDirectory:true)
    if !manager.fileExists(atPath: root.path) {
        let support = try manager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        let legacy = support.appendingPathComponent("Ubuntu-26.04",isDirectory:true)
        if manager.fileExists(atPath: legacy.path) {
            try manager.moveItem(at: legacy, to: root)
        } else {
            note("Installing Ubuntu 26.04.1 ARM64…")
            let temp = base.appendingPathComponent("Ubuntu.installing",isDirectory:true)
            if manager.fileExists(atPath: temp.path) { try manager.removeItem(at:temp) }
            try manager.createDirectory(at:temp,withIntermediateDirectories:false)
            guard let file = Bundle.main.path(forResource:"ubuntu",ofType:"ubz") else { throw CocoaError(.fileNoSuchFile) }
            let code = ub_install(file,temp.path)
            if code != 0 { throw NSError(domain:NSPOSIXErrorDomain,code:Int(code)) }
            try manager.moveItem(at:temp,to:root)
        }
    }
    let cores = min(max(ProcessInfo.processInfo.processorCount, 1), 16)
    let memoryMB = min(max(Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024)), 512), 8192)
    setenv("LINUXRUNNER_CPU_CORES", String(cores), 1)
    setenv("LINUXRUNNER_MEMORY_MB", String(memoryMB), 1)
    let data = root.appendingPathComponent("data",isDirectory:true)
    let err = ub_start(data.path,cols,rows,{ buf,n in
        if let buf { output.append(Data(bytes:buf,count:n)) }
    },{ code in note("\r\nBash exited (\(code)). Reopen Ubox to start a new session.") })
    if err != 0 { throw NSError(domain:"Ubuntu",code:Int(err)) }
}

struct ConsoleView: UIViewRepresentable {
    func makeCoordinator() -> Bridge { Bridge() }
    func makeUIView(context:Context) -> WKWebView {
        let config=WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator,name:"pty")
        let view=WKWebView(frame:.zero,configuration:config)
        view.navigationDelegate=context.coordinator
        view.isOpaque=false
        view.backgroundColor = .black
        view.scrollView.isScrollEnabled=false
        view.scrollView.contentInsetAdjustmentBehavior = .never
        context.coordinator.web=view
        if let url=Bundle.main.url(forResource:"index",withExtension:"html",subdirectory:"Web") {
            view.loadFileURL(url,allowingReadAccessTo:url.deletingLastPathComponent())
        }
        return view
    }
    func updateUIView(_ view: WKWebView,context:Context) {}
    static func dismantleUIView(_ view: WKWebView,coordinator:Bridge) {
        coordinator.timer?.invalidate()
        view.configuration.userContentController.removeScriptMessageHandler(forName:"pty")
    }
    final class Bridge: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        weak var web: WKWebView?
        var timer:Timer?
        private let input = DispatchQueue(label:"ubox.pty",qos:.userInitiated)
        private var writing = false
        private var launched = false
        func webView(_ webView:WKWebView,decidePolicyFor action:WKNavigationAction,decisionHandler:@escaping (WKNavigationActionPolicy)->Void) {
            decisionHandler(action.request.url?.isFileURL == true && action.targetFrame?.isMainFrame == true ? .allow : .cancel)
        }
        func webViewWebContentProcessDidTerminate(_ webView:WKWebView) { writing=false; webView.reload() }
        func userContentController(_ controller:WKUserContentController,didReceive message:WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let body=message.body as? [String:Any] else { return }
            if let cols=body["cols"] as? Int32,let rows=body["rows"] as? Int32,(1...4096).contains(cols),(1...4096).contains(rows) {
                if !launched {
                    launched=true
                    timer=Timer.scheduledTimer(withTimeInterval:1/60,repeats:true) { [weak self] _ in self?.drain() }
                    input.async {
                        do { try start(cols,rows) } catch { note("Could not start Ubuntu. \(error.localizedDescription)") }
                    }
                } else { input.async { ub_resize(cols,rows) } }
            } else if let encoded=body["input"] as? String,let data=Data(base64Encoded:encoded),data.count<=1048576 {
                input.async {
                    data.withUnsafeBytes { bytes in
                        guard let p=bytes.baseAddress else { return }
                        var sent=0
                        while sent<bytes.count {
                            let n=ub_input(p.advanced(by:sent),bytes.count-sent)
                            if n > 0 { sent+=Int(n) }
                            else if n == -11 { usleep(5000) }
                            else { return }
                        }
                    }
                }
            } else if let address=body["openURL"] as? String {
                guard let url=URL(string:address), let scheme=url.scheme?.lowercased(),
                      scheme == "https" || scheme == "http", url.host?.isEmpty == false else { return }
                DispatchQueue.main.async { UIApplication.shared.open(url) }
            } else if body["ack"] != nil { writing=false }
            else if let text=body["copy"] as? String {
                DispatchQueue.main.async { UIPasteboard.general.string=text }
            } else if body["paste"] != nil {
                DispatchQueue.main.async { [weak self] in
                    let text=UIPasteboard.general.string ?? ""
                    guard !text.isEmpty, let view=self?.web else { return }
                    let encoded=Data(text.utf8).base64EncodedString()
                    view.evaluateJavaScript("window.receivePaste('\(encoded)')",completionHandler:nil)
                }
            }
        }
        private func drain() {
            guard !writing, let view=web,let encoded=output.read() else { return }
            writing=true
            view.evaluateJavaScript("receive('\(encoded)')") { [weak self] _,error in if error != nil { self?.writing=false } }
        }
    }
}
