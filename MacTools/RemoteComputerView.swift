import LocalAuthentication
import SwiftUI

enum RemoteConnectionMode: String {
    case shell = "Shell"
    case screen = "Bildschirm"

    var icon: String { self == .shell ? "terminal" : "display" }
}

struct RemoteLoginPrompt: Identifiable {
    enum Kind { case ssh, confirm, notice, vnc([String]) }

    enum PasswordKind: Hashable { case ssh, vnc }

    let id = UUID()
    let kind: Kind
    let message: String

    var passwordKind: PasswordKind? {
        switch kind {
        case .ssh where message.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("'s password:"):
            return .ssh
        case .vnc(let fields) where fields == ["password"]:
            return .vnc
        default:
            return nil
        }
    }
}

@MainActor final class RemoteComputerConnection: ObservableObject, Identifiable {
    let id = UUID()
    let profile: RemoteComputerProfile
    let mode: RemoteConnectionMode
    @Published private(set) var terminal: InfraTerminalSession?
    @Published private(set) var screen: RemoteScreen?
    @Published private(set) var prompt: RemoteLoginPrompt?
    @Published private(set) var status = "Verbindung wird vorbereitet …"
    @Published private(set) var active = true
    @Published private(set) var detached = false
    private(set) var credentialsRejected = false
    private var sessionWindow: RemoteSessionWindow?
    private weak var store: RemoteComputerStore?
    private var auth: RemoteSSHAuth?
    private var startup: Task<Void, Never>?
    private var pendingPrompt: RemoteLoginPrompt?
    private var authentication: LAContext?
    private var touchIDApprovedUntil: TimeInterval = 0
    private var touchIDDeclined = false
    private var automaticAttempts: Set<RemoteLoginPrompt.PasswordKind> = []

    init(profile: RemoteComputerProfile, mode: RemoteConnectionMode, store: RemoteComputerStore, manualVNC: Bool = false) {
        self.store = store
        self.profile = profile
        self.mode = mode
        if manualVNC { automaticAttempts.insert(.vnc) }
        startup = Task { [weak self] in await self?.start() }
    }

    private func start() async {
        guard active else { return }
        do {
            let auth = try RemoteSSHAuth()
            self.auth = auth
            auth.onPrompt = { [weak self] message, confirm, info in
                guard let self else { return }
                self.screen?.waitForAuthentication()
                self.handlePrompt(RemoteLoginPrompt(kind: confirm ? .confirm : info ? .notice : .ssh, message: message))
            }
            let environment = try await auth.start()
            guard active else { return }
            switch mode {
            case .shell:
                let arguments = profile.ssh.arguments(mode: [
                    "-tt", "-o", "BatchMode=no", "-o", "ConnectTimeout=15", "-o", "StrictHostKeyChecking=ask"
                ])
                let terminal = InfraTerminalSession(title: profile.name, arguments: arguments, environment: environment)
                terminal.onExit = { [weak self] in self?.finish() }
                self.terminal = terminal
            case .screen:
                guard let port = profile.vncPort else { finish(); return }
                let screen = try RemoteScreen(profile: profile, vncPort: port, controlPath: auth.controlPath, environment: environment)
                screen.onCredentials = { [weak self] types in
                    self?.handlePrompt(RemoteLoginPrompt(kind: .vnc(types), message: "Anmeldung am VNC-Dienst"))
                }
                screen.onClose = { [weak self] in self?.finish() }
                screen.isDetached = detached
                self.screen = screen
            }
        } catch {
            guard active else { return }
            status = error.localizedDescription
            finish()
        }
    }

    private func handlePrompt(_ request: RemoteLoginPrompt) {
        guard active, pendingPrompt == nil else { return }
        pendingPrompt = request
        guard let kind = request.passwordKind, !touchIDDeclined, !automaticAttempts.contains(kind),
              let saved = try? RemoteComputerPasswords.load(profile.id) else {
            prompt = request
            return
        }
        let password = kind == .ssh ? saved.ssh : saved.vnc
        guard !password.isEmpty else { prompt = request; return }
        let context = LAContext()
        let needsTouchID = ProcessInfo.processInfo.systemUptime >= touchIDApprovedUntil
        guard !needsTouchID || (context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
                               && context.biometryType == .touchID) else {
            prompt = request
            return
        }

        automaticAttempts.insert(kind)
        screen?.showAuthenticationStatus("Anmeldung mit Touch ID …")
        Task { @MainActor [weak self] in
            guard let self else { return }
            if kind == .ssh {
                let expected = await self.profile.ssh.standardPasswordPrompt()
                guard self.pendingPrompt?.id == request.id else { return }
                guard request.message.trimmingCharacters(in: .whitespacesAndNewlines) == expected else {
                    self.screen?.showAuthenticationStatus("Anmeldung erforderlich …")
                    self.prompt = request
                    return
                }
            }
            if needsTouchID {
                context.localizedFallbackTitle = ""
                self.authentication = context
                let verified = (try? await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                    localizedReason: "Gespeicherte Anmeldung für \(self.profile.name) freigeben")) == true
                guard self.pendingPrompt?.id == request.id, self.authentication === context else { return }
                self.authentication = nil
                guard verified else {
                    self.touchIDDeclined = true
                    self.screen?.showAuthenticationStatus("Anmeldung erforderlich …")
                    self.prompt = request
                    return
                }
                self.touchIDApprovedUntil = ProcessInfo.processInfo.systemUptime + 60
            }
            self.answer(request, values: ["password": password])
        }
    }

    func answer(_ prompt: RemoteLoginPrompt, values: [String: String]) {
        guard pendingPrompt?.id == prompt.id else { return }
        pendingPrompt = nil
        self.prompt = nil
        screen?.showAuthenticationStatus("Verbindung wird aufgebaut …")
        switch prompt.kind {
        case .ssh: auth?.answer(values["password"])
        case .confirm: auth?.answer("yes")
        case .notice: auth?.answer("")
        case .vnc: screen?.authenticate(values)
        }
    }

    func showSessionWindow(fullScreen: Bool = false) {
        if !detached {
            screen?.isDetached = true
            detached = true
        }
        let window = sessionWindow ?? RemoteSessionWindow(connection: self)
        sessionWindow = window
        window.showWindow(nil)
        window.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if fullScreen { window.setFullScreen(true) }
    }

    func showInMacTools() {
        store?.selectedProfile = profile.id
        store?.selectedConnection = id
        sessionWindow?.returnToMacTools()
        store?.showRemoteComputer?()
    }

    func closeFromWindow() {
        store?.close(self)
    }

    func dockSession() {
        sessionWindow = nil
        screen?.isDetached = false
        detached = false
    }

    func close() {
        startup?.cancel()
        sessionWindow?.returnToMacTools()
        terminal?.close()
        screen?.close()
        finish()
    }

    private func finish() {
        guard active else { return }
        if let screen {
            status = screen.status
            credentialsRejected = screen.credentialsRejected
            self.screen = nil
        }
        active = false
        authentication?.invalidate()
        authentication = nil
        touchIDApprovedUntil = 0
        pendingPrompt = nil
        prompt = nil
        auth?.stop()
        auth = nil
    }
}

@MainActor final class RemoteComputerStore: ObservableObject {
    static let shared = RemoteComputerStore()
    @Published private(set) var profiles: [RemoteComputerProfile] = []
    @Published private(set) var connections: [RemoteComputerConnection] = []
    @Published var selectedProfile: UUID?
    @Published var selectedConnection: UUID?
    private let defaults: UserDefaults
    private let key = "remoteComputerProfiles"
    var showRemoteComputer: (() -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: key) {
            profiles = (try? JSONDecoder().decode([RemoteComputerProfile].self, from: data)) ?? []
        } else {
            let destination = defaults.string(forKey: "infraSSHHost") ?? PrivateMCPAccess.configuration["sshDestination"] ?? ""
            let identity = defaults.string(forKey: "infraSSHIdentity") ?? PrivateMCPAccess.configuration["sshIdentityFile"] ?? ""
            let existing = RemoteComputerProfile(name: "InfraPilot", destination: destination, identityFile: identity)
            if existing.ssh.valid, let data = try? JSONEncoder().encode([existing]) {
                profiles = [existing]
                defaults.set(data, forKey: key)
            }
        }
        selectedProfile = profiles.first?.id
    }

    func save(_ profile: RemoteComputerProfile, passwords: RemoteComputerPasswords) throws {
        var updated = profiles
        if let index = updated.firstIndex(where: { $0.id == profile.id }) { updated[index] = profile }
        else { updated.append(profile) }
        let data = try JSONEncoder().encode(updated)
        try passwords.save(profile.id)
        defaults.set(data, forKey: key)
        profiles = updated
        selectedProfile = profile.id
    }

    func remove(_ profile: RemoteComputerProfile) throws {
        let updated = profiles.filter { $0.id != profile.id }
        let data = try JSONEncoder().encode(updated)
        try RemoteComputerPasswords().save(profile.id)
        defaults.set(data, forKey: key)
        profiles = updated
        if selectedProfile == profile.id { selectedProfile = profiles.first?.id }
        connections.filter { $0.profile.id == profile.id }.forEach { close($0) }
    }

    func connect(_ profile: RemoteComputerProfile, mode: RemoteConnectionMode, manualVNC: Bool = false, inWindow: Bool = false) {
        guard mode == .shell || profile.vncPort != nil else { return }
        selectedProfile = profile.id
        if mode == .screen {
            let screens = connections.filter { $0.mode == .screen && $0.profile.id == profile.id }
            if let existing = screens.first(where: {
                $0.active && $0.profile.ssh == profile.ssh && $0.profile.vncPort == profile.vncPort
            }) {
                selectedConnection = existing.id
                if inWindow || existing.detached { existing.showSessionWindow() }
                return
            }
            screens.filter { !$0.active }.forEach { close($0) }
        }
        let connection = RemoteComputerConnection(profile: profile, mode: mode, store: self, manualVNC: manualVNC)
        connections.append(connection)
        selectedConnection = connection.id
        if inWindow { connection.showSessionWindow() }
    }

    func close(_ connection: RemoteComputerConnection) {
        connection.close()
        connections.removeAll { $0.id == connection.id }
        if selectedConnection == connection.id { selectedConnection = connections.last?.id }
    }

    func stop() {
        connections.forEach { $0.close() }
        connections = []
        selectedConnection = nil
    }
}

struct RemoteComputerMenuView: View {
    @ObservedObject var store: RemoteComputerStore
    let close: () -> Void
    let manage: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Remote-Computer").font(.headline)
                Spacer()
                iconButton("slider.horizontal.3", label: "Clients verwalten") {
                    close()
                    manage()
                }
            }
            Divider()
            if store.profiles.isEmpty {
                Text("Noch keine Clients gespeichert.").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(store.profiles) { profile in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(profile.name).fontWeight(.medium)
                                    Text(profile.destination).font(.caption).foregroundStyle(.secondary)
                                }.lineLimit(1).help(profile.destination)
                                Spacer()
                                RemoteLaunchButtons(profile: profile) { mode in
                                    close()
                                    store.connect(profile, mode: mode, inWindow: true)
                                }
                                .font(.system(size: 15, weight: .medium))
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                }.frame(height: min(320, CGFloat(store.profiles.count) * 42))
            }
        }
        .padding(14)
        .frame(width: 380, alignment: .leading)
    }

    private func iconButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .frame(width: 18, height: 20)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(label)
        .help(label)
    }
}

private struct RemoteLaunchButtons: View {
    let profile: RemoteComputerProfile
    let launch: (RemoteConnectionMode) -> Void

    var body: some View {
        button(.shell)
        if profile.vncPort != nil { button(.screen) }
    }

    private func button(_ mode: RemoteConnectionMode) -> some View {
        let label = (mode == .shell ? "Shell öffnen" : "VNC öffnen") + " · " + profile.name
        return Button { launch(mode) } label: {
            Label(label, systemImage: mode.icon)
                .labelStyle(.iconOnly)
                .frame(minWidth: 18, minHeight: 20)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(label)
        .help(label)
    }
}

struct QuickPanelRemoteShortcuts: View {
    @ObservedObject var store: RemoteComputerStore
    let close: () -> Void

    var body: some View {
        if !store.profiles.isEmpty {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    ForEach(store.profiles) { profile in
                        HStack(spacing: 3) {
                            Text(profile.name)
                            buttons(for: profile)
                        }
                    }
                }
                .fixedSize()
                Menu {
                    ForEach(store.profiles) { profile in
                        Section(profile.name) {
                            Button("Shell öffnen") { launch(.shell, for: profile) }
                            if profile.vncPort != nil {
                                Button("VNC öffnen") { launch(.screen, for: profile) }
                            }
                        }
                    }
                } label: {
                    Label("Remote-Computer", systemImage: "desktopcomputer")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func buttons(for profile: RemoteComputerProfile) -> some View {
        RemoteLaunchButtons(profile: profile) { launch($0, for: profile) }
            .buttonStyle(.plain)
    }

    private func launch(_ mode: RemoteConnectionMode, for profile: RemoteComputerProfile) {
        close()
        store.connect(profile, mode: mode, inWindow: true)
    }
}

struct RemoteComputerView: View {
    @ObservedObject var store: RemoteComputerStore = .shared
    @State private var editor: RemoteComputerProfile?
    @State private var removing: RemoteComputerProfile?
    @State private var disconnecting: RemoteComputerConnection?
    @State private var error: String?

    private var profile: RemoteComputerProfile? { store.profiles.first { $0.id == store.selectedProfile } }
    private var selectedConnection: RemoteComputerConnection? { store.connections.first { $0.id == store.selectedConnection } }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ToolPageHeader(title: "Remote-Computer", description: "SSH-Shell und Bildschirmzugriff", icon: "desktopcomputer")
            Divider()
            HStack(alignment: .top, spacing: 18) {
                profiles
                Divider()
                connectionPanel
            }
        }
        .padding(26)
        .sheet(item: $editor) { profile in
            RemoteProfileEditor(profile: profile, isNew: !store.profiles.contains { $0.id == profile.id }) { profile, passwords in try store.save(profile, passwords: passwords) }
        }
        .confirmationDialog("Client löschen?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { profile in
            Button("Client löschen", role: .destructive) {
                do { try store.remove(profile) } catch { self.error = error.localizedDescription }
                removing = nil
            }
        } message: { profile in
            Text("\(profile.name) und gespeicherte Passwörter werden gelöscht. Offene Sitzungen dieses Clients werden getrennt.")
        }
        .confirmationDialog("Shell trennen?", isPresented: Binding(
            get: { disconnecting != nil }, set: { if !$0 { disconnecting = nil } }
        ), presenting: disconnecting) { connection in
            Button("Shell trennen", role: .destructive) { store.close(connection); disconnecting = nil }
        } message: { _ in
            Text("Laufende Programme der SSH-Sitzung können beendet werden.")
        }
        .alert("Client konnte nicht gelöscht werden", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) { Button("OK") {} } message: { Text(error ?? "") }
    }

    private var profiles: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Clients").font(.headline)
                Spacer()
                Button { editor = RemoteComputerProfile() } label: { Image(systemName: "plus") }
                    .help("Neuer Client").accessibilityLabel("Neuer Client")
            }
            List(selection: $store.selectedProfile) {
                ForEach(store.profiles) { profile in
                    HStack(spacing: 6) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(profile.name).fontWeight(.medium)
                            Text(profile.destination).font(.caption).foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        openButton(.shell, for: profile)
                        if profile.vncPort != nil { openButton(.screen, for: profile) }
                    }
                    .tag(profile.id)
                    .contextMenu {
                        Button("Shell öffnen") { store.connect(profile, mode: .shell) }
                        if profile.vncPort != nil { Button("Bildschirm öffnen") { store.connect(profile, mode: .screen) } }
                        Divider()
                        Button("Bearbeiten …") { editor = profile }
                        Button("Löschen …", role: .destructive) { removing = profile }
                    }
                    .padding(.vertical, 4)
                }
            }.listStyle(.inset)
            if let profile {
                HStack {
                    Button("Bearbeiten …") { editor = profile }
                    Spacer()
                    Button { removing = profile } label: { Image(systemName: "trash") }
                        .help("Client löschen").accessibilityLabel("Client löschen")
                }
            }
        }.frame(width: 210)
    }

    private func openButton(_ mode: RemoteConnectionMode, for profile: RemoteComputerProfile) -> some View {
        let title = "\(mode.rawValue) öffnen"
        return Button {
            store.connect(profile, mode: mode)
        } label: {
            Image(systemName: mode.icon).frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(title)
        .accessibilityLabel("\(title) · \(profile.name)")
    }

    private var connectionPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            if store.connections.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "desktopcomputer").font(.system(size: 38)).foregroundStyle(.mint)
                    if let profile {
                        Text(profile.vncPort == nil ? "Öffne eine SSH-Shell." : "Öffne eine Shell oder den Bildschirm.")
                            .foregroundStyle(.secondary)
                    } else {
                        Button("Client hinzufügen") { editor = RemoteComputerProfile() }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(store.connections) { connection in
                            HStack(spacing: 8) {
                                Button { store.selectedConnection = connection.id } label: {
                                    Label("\(connection.profile.name) · \(connection.mode.rawValue)", systemImage: connection.mode.icon)
                                }.buttonStyle(.plain)
                                Button {
                                    if connection.mode == .shell && connection.terminal?.running == true { disconnecting = connection }
                                    else { store.close(connection) }
                                } label: { Image(systemName: "xmark").font(.caption) }
                                .buttonStyle(.plain)
                                .help("Verbindung schließen")
                                .accessibilityLabel("\(connection.profile.name) \(connection.mode.rawValue) schließen")
                            }.padding(8)
                             .background(store.selectedConnection == connection.id ? Color.mint.opacity(0.16) : Color.primary.opacity(0.06),
                                         in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
                if let connection = selectedConnection, connection.mode == .screen {
                    HStack {
                        Button { connection.showSessionWindow() } label: { Label("Separates Fenster", systemImage: "macwindow") }
                        Button { connection.showSessionWindow(fullScreen: true) } label: { Label("Vollbild", systemImage: "arrow.up.left.and.arrow.down.right") }
                        if !connection.active {
                            Button("Erneut verbinden") {
                                let profile = store.profiles.first { $0.id == connection.profile.id } ?? connection.profile
                                store.close(connection)
                                store.connect(profile, mode: .screen, manualVNC: connection.credentialsRejected)
                            }
                        }
                    }
                }
                ZStack {
                    ForEach(store.connections) { connection in
                        let selected = store.selectedConnection == connection.id
                        RemoteConnectionPane(connection: connection, selected: selected, inWindow: false, cancel: { store.close(connection) })
                            .opacity(selected ? 1 : 0).allowsHitTesting(selected).accessibilityHidden(!selected)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct RemoteConnectionPane: View {
    @ObservedObject var connection: RemoteComputerConnection
    let selected: Bool
    let inWindow: Bool
    let cancel: (() -> Void)?

    var body: some View {
        if connection.detached == inWindow { content }
        else {
            Button(connection.mode == .shell ? "Shell-Fenster anzeigen" : "Bildschirmfenster anzeigen") { connection.showSessionWindow() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var content: some View {
        ZStack {
            Group {
                if let terminal = connection.terminal { RemoteShellPane(terminal: terminal, selected: selected && connection.prompt == nil) }
                else if let screen = connection.screen { RemoteScreenPane(screen: screen, detached: inWindow) }
                else { Text(connection.status).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
            .allowsHitTesting(connection.prompt == nil)
            .accessibilityHidden(connection.prompt != nil)
            if let prompt = connection.prompt, selected {
                Color.black.opacity(0.45)
                RemotePromptView(profile: connection.profile, prompt: prompt, cancel: cancel ?? { connection.close() }) {
                    connection.answer(prompt, values: $0)
                }.id(prompt.id)
            }
        }
    }
}

private final class RemoteSessionNSWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor final class RemoteSessionWindow: NSWindowController, NSWindowDelegate {
    private weak var connection: RemoteComputerConnection?
    private var windowedFrame: NSRect?
    private var returningToMacTools = false
    private static let windowedStyle: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]

    init(connection: RemoteComputerConnection) {
        self.connection = connection
        let window = RemoteSessionNSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 680),
                                           styleMask: Self.windowedStyle, backing: .buffered, defer: false)
        super.init(window: window)
        window.title = connection.profile.name + " · " + connection.mode.rawValue
        window.minSize = NSSize(width: 560, height: 380)
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        window.isReleasedWhenClosed = false
        window.delegate = self
        let content = NSHostingView(rootView: VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button { connection.showInMacTools() } label: { Label("In MacTools anzeigen", systemImage: "arrow.down.right.and.arrow.up.left") }
                Button { [weak self] in
                    if let self { self.setFullScreen(self.windowedFrame == nil) }
                } label: { Label("Vollbild umschalten", systemImage: "arrow.up.left.and.arrow.down.right") }
                .keyboardShortcut("f", modifiers: [.control, .command])
                Spacer()
            }
            RemoteConnectionPane(connection: connection, selected: true, inWindow: true, cancel: nil)
        }.padding(10))
        content.sizingOptions = []
        window.contentView = content
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func setFullScreen(_ enabled: Bool) {
        guard let window, enabled == (windowedFrame == nil) else { return }
        if enabled {
            guard let screen = window.screen ?? NSScreen.main else { return }
            windowedFrame = window.frame
            // Keep the WKWebView in the same window and Space during the resize.
            window.styleMask = .borderless
            window.isMovable = false
            window.hidesOnDeactivate = true
            window.level = .popUpMenu
            window.setFrame(screen.frame, display: true)
        } else if let frame = windowedFrame {
            windowedFrame = nil
            window.styleMask = Self.windowedStyle
            window.isMovable = true
            window.hidesOnDeactivate = false
            window.level = .normal
            window.setFrame(frame, display: true)
        }
        window.makeKeyAndOrderFront(nil)
    }

    func returnToMacTools() {
        returningToMacTools = true
        window?.close()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard connection?.terminal?.running == true else { return true }
        let alert = NSAlert()
        alert.messageText = "Shell trennen?"
        alert.informativeText = "Laufende Programme der SSH-Sitzung können beendet werden."
        alert.addButton(withTitle: "Abbrechen")
        alert.addButton(withTitle: "Shell trennen")
        return alert.runModal() == .alertSecondButtonReturn
    }

    func windowWillClose(_ notification: Notification) {
        window?.contentView = nil
        connection?.dockSession()
        if !returningToMacTools { connection?.closeFromWindow() }
    }
}

private struct RemoteShellPane: View {
    @ObservedObject var terminal: InfraTerminalSession
    let selected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TerminalSurface(session: terminal, selected: selected).clipShape(RoundedRectangle(cornerRadius: 9))
            HStack {
                Text(terminal.status).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { terminal.scrollHistory(-1) } label: { Image(systemName: "chevron.up") }
                    .accessibilityLabel("Im Shell-Verlauf zurückblättern")
                Button { terminal.scrollHistory(1) } label: { Image(systemName: "chevron.down") }
                    .accessibilityLabel("Im Shell-Verlauf vorblättern")
                Button { terminal.scrollHistory(0) } label: { Image(systemName: "arrow.down.to.line") }
                    .accessibilityLabel("Zum Ende des Shell-Verlaufs")
            }.buttonStyle(.borderless)
        }
    }
}

private struct RemoteScreenPane: View {
    @ObservedObject var screen: RemoteScreen
    let detached: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let surface = RemoteScreenSurface(screen: screen, detached: detached)
            if detached { surface }
            else { surface.clipShape(RoundedRectangle(cornerRadius: 9)) }
            Text(screen.clipboardStatus ?? screen.status).font(.caption).foregroundStyle(.secondary).lineLimit(3)
        }
    }
}

private struct RemoteProfileEditor: View {
    @State var profile: RemoteComputerProfile
    let isNew: Bool
    let save: (RemoteComputerProfile, RemoteComputerPasswords) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var passwords = RemoteComputerPasswords()
    @State private var rememberSSH = false
    @State private var rememberVNC = false
    @State private var screenEnabled = false
    @State private var port = "5900"
    @State private var error: String?
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(isNew ? "Neuer Client" : "Client bearbeiten").font(.title2.bold())
            Form {
                TextField("Name", text: $profile.name)
                TextField("SSH-Ziel", text: $profile.destination, prompt: Text("SSH-Alias oder benutzer@server"))
                TextField("SSH-Schlüsselpfad", text: $profile.identityFile, prompt: Text("Optional"))
                Toggle("SSH-Passwort im Schlüsselbund speichern", isOn: $rememberSSH)
                if rememberSSH { SecureField("SSH-Passwort", text: $passwords.ssh) }
                Toggle("Bildschirmzugriff über VNC", isOn: $screenEnabled)
                if screenEnabled {
                    TextField("VNC-Port auf dem SSH-Server", text: $port)
                    Toggle("VNC-Passwort im Schlüsselbund speichern", isOn: $rememberVNC)
                    if rememberVNC { SecureField("VNC-Passwort", text: $passwords.vnc) }
                }
            }
            if screenEnabled {
                Text("Der VNC-Dienst wird über SSH auf 127.0.0.1 des Servers erreicht.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Abbrechen") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Speichern", action: submit).keyboardShortcut(.defaultAction)
                    .disabled(!loaded || normalized.name.isEmpty || !normalized.ssh.valid
                              || (screenEnabled && (normalized.vncPort ?? 0) == 0)
                              || (rememberSSH && passwords.ssh.isEmpty)
                              || (screenEnabled && rememberVNC && passwords.vnc.isEmpty))
            }
        }.padding(24).frame(width: 495)
         .onAppear {
             guard !loaded else { return }
             screenEnabled = profile.vncPort != nil
             port = String(profile.vncPort ?? 5900)
             do {
                 passwords = try RemoteComputerPasswords.load(profile.id)
                 rememberSSH = !passwords.ssh.isEmpty
                 rememberVNC = !passwords.vnc.isEmpty
                 loaded = true
             } catch { self.error = error.localizedDescription }
         }
    }

    private var normalized: RemoteComputerProfile {
        var value = profile
        value.name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
        value.destination = value.destination.trimmingCharacters(in: .whitespacesAndNewlines)
        value.identityFile = value.identityFile.trimmingCharacters(in: .whitespacesAndNewlines)
        value.vncPort = screenEnabled ? UInt16(port) : nil
        return value
    }

    private func submit() {
        do {
            try save(normalized, RemoteComputerPasswords(ssh: rememberSSH ? passwords.ssh : "", vnc: screenEnabled && rememberVNC ? passwords.vnc : ""))
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

private struct RemotePromptView: View {
    let profile: RemoteComputerProfile
    let prompt: RemoteLoginPrompt
    let cancel: () -> Void
    let submit: ([String: String]) -> Void
    @State private var username = ""
    @State private var password = ""
    @State private var target = ""
    @State private var error: String?
    @State private var touchIDAvailable = false
    @State private var authentication: LAContext?
    @FocusState private var passwordFocused: Bool

    private var fields: [String] {
        switch prompt.kind {
        case .ssh: return ["password"]
        case .vnc(let fields): return fields
        default: return []
        }
    }

    private var title: String {
        switch prompt.kind {
        case .ssh: return "SSH-Anmeldung"
        case .vnc: return "VNC-Anmeldung"
        case .confirm: return "SSH-Hostschlüssel prüfen"
        case .notice: return "SSH-Hinweis"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            ScrollView { Text(prompt.message).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                .frame(height: prompt.message.count > 150 ? 122 : 48)
            if fields.contains("username") { TextField("Benutzername", text: $username) }
            if fields.contains("target") { TextField("VNC-Ziel", text: $target) }
            if fields.contains("password") {
                SecureField("Passwort / Antwort", text: $password).focused($passwordFocused)
                if touchIDAvailable && canUseStoredPassword {
                    Button(action: signInWithTouchID) {
                        Label("Mit Touch ID anmelden", systemImage: "touchid")
                    }.disabled(authentication != nil || !credentialFieldsComplete)
                } else if canUseStoredPassword {
                    Button("Passwort aus dem Schlüsselbund einsetzen") {
                        do { password = try savedPassword(); error = nil }
                        catch { self.error = error.localizedDescription }
                    }.buttonStyle(.link)
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Abbrechen", action: cancel).keyboardShortcut(.cancelAction)
                Button(confirmLabel) { submit(["username": username, "password": password, "target": target]) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(authentication != nil)
            }
        }
        .padding(20).frame(width: 415)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .shadow(radius: 15)
        .onAppear {
            passwordFocused = fields == ["password"]
            let context = LAContext()
            touchIDAvailable = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
                && context.biometryType == .touchID
        }
        .onDisappear {
            authentication?.invalidate()
            authentication = nil
        }
    }

    private var canUseStoredPassword: Bool {
        if case .vnc = prompt.kind { return fields.contains("password") }
        return prompt.passwordKind == .ssh
    }

    private var credentialFieldsComplete: Bool {
        (!fields.contains("username") || !username.isEmpty) && (!fields.contains("target") || !target.isEmpty)
    }

    private func savedPassword() throws -> String {
        let saved = try RemoteComputerPasswords.load(profile.id)
        let value: String
        if case .vnc = prompt.kind { value = saved.vnc } else { value = saved.ssh }
        guard !value.isEmpty else { throw MissingRemotePassword() }
        return value
    }

    private func signInWithTouchID() {
        let context = LAContext()
        context.localizedFallbackTitle = ""
        authentication = context
        error = nil
        Task { @MainActor in
            defer { if authentication === context { authentication = nil } }
            do {
                let verified = try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                    localizedReason: "Gespeichertes Passwort für \(profile.name) verwenden")
                guard verified, authentication === context else { return }
                submit(["username": username, "password": try savedPassword(), "target": target])
            } catch let failure as LAError where [.userCancel, .appCancel, .systemCancel].contains(failure.code) {
                return
            } catch {
                if authentication === context { self.error = error.localizedDescription }
            }
        }
    }

    private var confirmLabel: String {
        if case .confirm = prompt.kind { return "Hostschlüssel akzeptieren" }
        return "Weiter"
    }
}

private struct MissingRemotePassword: LocalizedError {
    var errorDescription: String? {
        "Speichere das Passwort für diesen Client zuerst im Schlüsselbund."
    }
}
