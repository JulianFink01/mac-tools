import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

@MainActor final class RemoteScreen: NSObject, ObservableObject, WKScriptMessageHandler, WKNavigationDelegate {
    @Published private(set) var status = "Bildschirm wird geöffnet …"
    @Published private(set) var connected = false
    @Published private(set) var clipboardStatus: String?
    private var clipboardBusy = false
    private(set) var credentialsRejected = false

    let webView: RemoteScreenWebView
    var isDetached = false
    private let clipboard: RemoteClipboard
    private let page: URL
    private let arguments: [String]
    private let environment: [String: String]
    private var process: Process?
    private var relay: RemoteScreenRelay?
    private var stderr: FileHandle?
    private var diagnostic = ""
    private var open = true
    private var timeout: Task<Void, Never>?
    private var remoteText: String?
    var onCredentials: ([String]) -> Void = { _ in }
    var onClose: () -> Void = {}

    init(profile: RemoteComputerProfile, vncPort: UInt16, controlPath: String, environment: [String: String]) throws {
        guard let page = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "RemoteScreen")
        else { throw CocoaError(.fileNoSuchFile) }
        self.page = page
        self.environment = environment
        clipboard = RemoteClipboard(settings: profile.ssh, controlPath: controlPath, environment: environment)
        arguments = profile.ssh.arguments(mode: [
            "-M", "-S", controlPath, "-x", "-T", "-W", "127.0.0.1:\(vncPort)",
            "-o", "ClearAllForwardings=yes", "-o", "ControlPersist=no", "-o", "ServerAliveInterval=10",
            "-o", "BatchMode=no", "-o", "StrictHostKeyChecking=ask",
            "-o", "PermitLocalCommand=no", "-o", "ForkAfterAuthentication=no", "-o", "StdinNull=no"
        ])
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        webView = RemoteScreenWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.screen = self
        configuration.userContentController.add(self, name: "remoteScreen")
        webView.navigationDelegate = self
        webView.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        armTimeout()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.navigationType == .other && action.targetFrame?.isMainFrame == true &&
                        action.request.url == page ? .allow : .cancel)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        close("Der VNC-Viewer wurde beendet.")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        close("Der VNC-Viewer konnte nicht geladen werden.")
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard open, message.frameInfo.isMainFrame, message.frameInfo.request.url == page,
              let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "ready":
            guard process == nil else { return }
            // A ProxyCommand can wait for an interactive browser login before SSH gets a banner.
            // Resume the VNC deadline only once the server actually sends RFB data.
            timeout?.cancel()
            do { try startTunnel() } catch { close(error.localizedDescription) }
        case "connected":
            timeout?.cancel()
            connected = true
            status = "Bildschirm verbunden"
        case "clipboard":
            if let text = body["text"] as? String, text.utf8.count <= 1_048_576 {
                remoteText = text
            }
        case "credentials":
            if let types = body["types"] as? [String] {
                guard types.allSatisfy({ ["username", "password", "target"].contains($0) }) else {
                    close("Die VNC-Anmeldemethode wird nicht unterstützt.")
                    return
                }
                waitForAuthentication()
                onCredentials(types)
            }
        case "securityFailure":
            credentialsRejected = true
            close("VNC-Anmeldung fehlgeschlagen.")
        case "failure":
            close(body["message"] as? String ?? "VNC-Verbindung fehlgeschlagen.")
        case "closed":
            close(body["clean"] as? Bool == true ? "Bildschirm getrennt" : "VNC-Verbindung unterbrochen.")
        default:
            break
        }
    }

    func waitForAuthentication() { timeout?.cancel() }

    func showAuthenticationStatus(_ message: String) {
        if open && !connected { status = message }
    }

    private func armTimeout() {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
            self?.close("Zeitüberschreitung beim Öffnen des Bildschirms.")
        }
    }

    func authenticate(_ credentials: [String: String]) {
        armTimeout()
        Task { [weak self] in
            guard let self, self.open else { return }
            do {
                _ = try await self.webView.callAsyncJavaScript("window.remoteScreen.credentials(values)",
                                                               arguments: ["values": credentials], in: nil, contentWorld: .page)
            } catch {
                self.close("VNC-Anmeldung konnte nicht gesendet werden.")
            }
        }
    }

    func pasteClipboard(terminalShortcut: Bool = false) {
        guard connected, !clipboardBusy else { return }
        let contents = RemoteClipboard.capture()
        guard !contents.isEmpty else {
            clipboardStatus = "Die Zwischenablage enthält keine übertragbaren Daten."
            return
        }
        clipboardBusy = true
        clipboardStatus = "Zwischenablage wird gesendet …"
        Task { @MainActor in
            defer { clipboardBusy = false }
            do {
                _ = try await clipboard.exchange("set", contents)
                guard connected else { return }
                clipboardStatus = "Zwischenablage an Server gesendet."
            } catch {
                guard connected else { return }
                guard let text = RemoteClipboard.text(from: contents), text.utf8.count <= 1_048_576 else {
                    clipboardStatus = "Der Server benötigt MacTools Clipboard für Medien."
                    return
                }
                await viewerCall("window.remoteScreen.clipboard(text)", ["text": text])
                clipboardStatus = "Text per VNC gesendet."
                try? await Task.sleep(nanoseconds: 180_000_000)
            }
            await clipboardShortcut("v", terminalShortcut: terminalShortcut)
        }
    }

    func copyClipboard(terminalShortcut: Bool = false) {
        guard connected, !clipboardBusy else { return }
        clipboardBusy = true
        clipboardStatus = "Zwischenablage wird geholt …"
        remoteText = nil
        let changeCount = NSPasteboard.general.changeCount
        Task { @MainActor in
            defer { clipboardBusy = false }
            await clipboardShortcut("c", terminalShortcut: terminalShortcut)
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard connected else { return }
            do {
                let contents = try await clipboard.exchange("get")
                guard connected else { return }
                guard NSPasteboard.general.changeCount == changeCount else { clipboardStatus = nil; return }
                clipboardStatus = RemoteClipboard.apply(contents) ? "Zwischenablage vom Server übernommen."
                    : "Die Server-Zwischenablage enthält keine übertragbaren Daten."
            } catch {
                if remoteText == nil { try? await Task.sleep(nanoseconds: 400_000_000) }
                guard connected else { return }
                guard NSPasteboard.general.changeCount == changeCount else { clipboardStatus = nil; return }
                if let remoteText {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(remoteText, forType: .string)
                    clipboardStatus = "VNC-Text übernommen."
                } else {
                    clipboardStatus = "Kein VNC-Text empfangen. Für Medien ist MacTools Clipboard nötig."
                }
            }
        }
    }

    private func clipboardShortcut(_ key: String, terminalShortcut: Bool) async {
        var shifted = terminalShortcut
        if !shifted, let target = try? await clipboard.exchange("target") {
            shifted = target == Data("terminal".utf8)
        }
        await viewerCall("window.remoteScreen.controlKey(key, shifted)", ["key": key, "shifted": shifted])
    }

    private func viewerCall(_ code: String, _ arguments: [String: Any] = [:]) async {
        guard connected else { return }
        _ = try? await webView.callAsyncJavaScript(code, arguments: arguments, in: nil, contentWorld: .page)
    }

    private func startTunnel() throws {
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw POSIXError(.EIO) }
        let local = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        let child = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        defer { try? child.close() }
        _ = fcntl(local.fileDescriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(child.fileDescriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(local.fileDescriptor, F_SETNOSIGPIPE, 1)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = arguments
        process.environment = environment
        process.standardInput = child
        process.standardOutput = child
        let errors = Pipe()
        process.standardError = errors
        stderr = errors.fileHandleForReading
        stderr?.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            Task { @MainActor in
                if let self, self.open, self.diagnostic.utf8.count < 8192 {
                    self.diagnostic += String(decoding: data.prefix(4096), as: UTF8.self)
                }
            }
        }
        process.terminationHandler = { [weak self] process in
            Task { @MainActor in
                guard let self, self.open else { return }
                let error = self.diagnostic.trimmingCharacters(in: .whitespacesAndNewlines)
                self.close(error.isEmpty ? "SSH-Tunnel beendet · Exit \(process.terminationStatus)" : error)
            }
        }
        let relay = try RemoteScreenRelay(stream: local, onFirstServerData: { [weak self] in
            Task { @MainActor in
                guard let self, self.open, !self.connected else { return }
                self.status = "VNC-Verbindung wird aufgebaut …"
                self.armTimeout()
            }
        }) { [weak self] message in
            Task { @MainActor in
                guard let self, self.open else { return }
                let error = self.diagnostic.trimmingCharacters(in: .whitespacesAndNewlines)
                self.close(error.isEmpty ? message : error)
            }
        }
        try process.run()
        self.relay = relay
        self.process = process
        status = "Warte auf den SSH-Tunnel und den VNC-Server. Falls sich eine Browser-Anmeldung öffnet, schließe sie dort ab."
        relay.start { [weak self] endpoint, ticket in
            Task { @MainActor in
                guard let self, self.open else { return }
                do {
                    _ = try await self.webView.callAsyncJavaScript("window.startRemoteScreen(endpoint, ticket)",
                        arguments: ["endpoint": endpoint, "ticket": ticket], in: nil, contentWorld: .page)
                } catch {
                    self.close("Der lokale Bildschirmkanal konnte nicht geöffnet werden.")
                }
            }
        }
    }

    func close(_ message: String = "Bildschirm getrennt") {
        guard open else { return }
        open = false
        connected = false
        clipboardStatus = nil
        timeout?.cancel()
        relay?.stop()
        relay = nil
        stderr?.readabilityHandler = nil
        stderr = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "remoteScreen")
        webView.removeFromSuperview()
        status = message
        onClose()
    }
}

final class RemoteScreenWebView: WKWebView {
    weak var screen: RemoteScreen?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
        guard modifiers == .command || modifiers == [.command, .shift],
              let focused = window?.firstResponder as? NSView, focused === self || focused.isDescendant(of: self),
              let screen, screen.connected else { return super.performKeyEquivalent(with: event) }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "c": screen.copyClipboard(terminalShortcut: modifiers.contains(.shift))
        case "v": screen.pasteClipboard(terminalShortcut: modifiers.contains(.shift))
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }
}

struct RemoteScreenSurface: NSViewRepresentable {
    let screen: RemoteScreen
    let detached: Bool

    func makeNSView(context: Context) -> Host { Host(screen: screen, detached: detached) }

    func updateNSView(_ view: Host, context: Context) { view.mount() }

    final class Host: NSView {
        weak var screen: RemoteScreen?
        let detached: Bool
        private var resizeTimer: Timer?
        private var lastFit: TimeInterval = 0

        init(screen: RemoteScreen, detached: Bool) {
            self.screen = screen
            self.detached = detached
            super.init(frame: .zero)
            if detached {
                wantsLayer = true
                layer?.masksToBounds = true
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { cancelResize() }
            mount()
        }

        override func resizeSubviews(withOldSize oldSize: NSSize) {
            guard detached else {
                super.resizeSubviews(withOldSize: oldSize)
                return
            }
            guard resizeTimer == nil else { return }
            let delay = lastFit + 1.0 / 12 - ProcessInfo.processInfo.systemUptime
            guard delay > 0 else {
                fitViewer()
                return
            }
            // Each WebKit viewport change also triggers noVNC layout. Use the
            // latest bounds per tick, including while AppKit tracks the drag.
            let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.resizeTimer = nil
                    self?.fitViewer()
                }
            }
            resizeTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }

        override func viewDidEndLiveResize() {
            super.viewDidEndLiveResize()
            cancelResize()
            fitViewer()
        }

        private func cancelResize() {
            resizeTimer?.invalidate()
            resizeTimer = nil
        }

        private func fitViewer() {
            guard let viewer = screen?.webView, viewer.superview === self, viewer.frame != bounds else { return }
            viewer.frame = bounds
            lastFit = ProcessInfo.processInfo.systemUptime
        }

        func mount() {
            guard window != nil, let screen, screen.isDetached == detached else { return }
            let viewer = screen.webView
            guard viewer.superview !== self else { return }
            viewer.removeFromSuperview()
            viewer.frame = bounds
            viewer.autoresizingMask = detached ? [] : [.width, .height]
            addSubview(viewer)
        }
    }
}

private struct RemoteClipboard {
    static let textType = "text/plain;charset=utf-8"
    static let limit = 16 * 1024 * 1024
    static let maxWireBytes = 23 * 1024 * 1024

    let settings: SSHConnectionSettings
    let controlPath: String
    let environment: [String: String]

    @MainActor static func capture() -> Data {
        guard let item = NSPasteboard.general.pasteboardItems?.first else { return Data() }
        var representations: [String: Data] = [:]
        if let text = item.string(forType: .string) { representations[textType] = Data(text.utf8) }
        for type in item.types where type != .string && type != .fileURL {
            guard let mime = UTType(type.rawValue)?.preferredMIMEType, transferable(mime),
                  let data = item.data(forType: type), data.count <= limit else { continue }
            representations[mime] = data
        }
        if representations["image/png"] == nil, let tiff = representations["image/tiff"],
           let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            representations["image/png"] = png
        }
        var output = Data()
        var used = 0
        let preferred = [textType, "image/png"]
        let ordered = preferred + representations.keys.filter { !preferred.contains($0) }.sorted()
        for mime in ordered.prefix(32) {
            guard let data = representations[mime], data.count <= limit - used else { continue }
            output.append(contentsOf: (mime + "\t" + data.base64EncodedString() + "\n").utf8)
            used += data.count
        }
        return output
    }

    static func text(from wire: Data) -> String? {
        let first = wire.prefix(while: { $0 != 10 })
        let header = Data((textType + "\t").utf8)
        guard first.starts(with: header),
              let bytes = Data(base64Encoded: Data(first.dropFirst(header.count))) else { return nil }
        return String(data: bytes, encoding: .utf8)
    }

    @MainActor static func apply(_ wire: Data) -> Bool {
        let item = NSPasteboardItem()
        for line in String(decoding: wire, as: UTF8.self).split(separator: "\n").prefix(32) {
            let fields = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2, transferable(String(fields[0])),
                  let data = Data(base64Encoded: String(fields[1])) else { continue }
            let mime = String(fields[0])
            if mime == textType || mime == "text/plain", let text = String(data: data, encoding: .utf8) {
                item.setString(text, forType: .string)
            } else {
                let identifier = UTType(mimeType: mime)?.identifier ?? mime
                item.setData(data, forType: NSPasteboard.PasteboardType(identifier))
            }
        }
        guard !item.types.isEmpty else { return false }
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.writeObjects([item])
    }

    private static func transferable(_ mime: String) -> Bool {
        mime.contains("/") && mime.utf8.count <= 160 && mime != "text/uri-list"
            && mime != "x-special/gnome-copied-files"
            && mime.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value < 127 }
    }

    func exchange(_ action: String, _ data: Data = Data()) async throws -> Data {
        try await withCheckedThrowingContinuation { result in
            DispatchQueue.global(qos: .userInitiated).async {
                result.resume(with: Result { try run(action, data) })
            }
        }
    }

    private func run(_ action: String, _ data: Data) throws -> Data {
        let command: String
        switch action {
        case "target":
            // Xfce Terminal reserves Ctrl+C for interrupting the foreground process.
            command = #"""
            export DISPLAY="${DISPLAY:-:0}"
            active=$(xprop -root _NET_ACTIVE_WINDOW 2>/dev/null) || exit 0
            active=${active%%,*}
            case "$(xprop -id "${active##* }" WM_CLASS 2>/dev/null)" in
                *'"xfce4-terminal"'*|*'"Xfce4-terminal"'*) printf terminal ;;
            esac
            """#
        case "set", "get":
            command = "/usr/local/bin/mactools-clipboard " + action
        default:
            throw POSIXError(.EINVAL)
        }
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw POSIXError(.EIO) }
        let local = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        let child = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        defer { try? child.close() }
        _ = fcntl(local.fileDescriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(child.fileDescriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(local.fileDescriptor, F_SETNOSIGPIPE, 1)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = settings.arguments(mode: [
            "-S", controlPath, "-x", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5",
            "-o", "SessionType=default", "-o", "ControlMaster=no", "-o", "ControlPersist=no",
            "-o", "PermitLocalCommand=no", "-o", "ClearAllForwardings=yes", "-o", "StrictHostKeyChecking=yes",
            "-o", "ForkAfterAuthentication=no", "-o", "StdinNull=no"
        ]) + [command]
        process.environment = environment
        process.standardInput = child
        process.standardOutput = child
        process.standardError = FileHandle.nullDevice
        try process.run()
        try child.close()
        let timeout = DispatchWorkItem {
            if process.isRunning { process.terminate() }
            shutdown(local.fileDescriptor, SHUT_RDWR)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: timeout)
        defer {
            timeout.cancel()
            if process.isRunning { process.terminate() }
        }
        if !data.isEmpty { try local.write(contentsOf: data) }
        shutdown(local.fileDescriptor, SHUT_WR)
        var output = Data()
        var chunk = [UInt8](repeating: 0, count: 32768)
        while true {
            let count = recv(local.fileDescriptor, &chunk, chunk.count, 0)
            if count == 0 { break }
            if count < 0 && errno == EINTR { continue }
            guard count > 0, output.count + count <= Self.maxWireBytes else { throw POSIXError(.EIO) }
            output.append(contentsOf: chunk.prefix(count))
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw POSIXError(.EIO) }
        return output
    }
}
