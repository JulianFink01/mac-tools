import AppKit
import Network
import Security

struct RemoteComputerProfile: Codable, Equatable, Identifiable {
    var id = UUID()
    var name = ""
    var destination = ""
    var identityFile = ""
    var vncPort: UInt16?

    var ssh: SSHConnectionSettings {
        SSHConnectionSettings(destination: destination, identityFile: identityFile)
    }
}

struct RemoteComputerPasswords: Codable {
    var ssh = ""
    var vnc = ""

    private static func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.julianfink.MacTools.RemoteComputer",
         kSecAttrAccount as String: id.uuidString]
    }

    static func load(_ id: UUID) throws -> Self {
        var query = query(id)
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return Self() }
        guard status == errSecSuccess, let data = item as? Data else { throw RemoteKeychainError(status: status) }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    func save(_ id: UUID) throws {
        let query = Self.query(id)
        if ssh.isEmpty && vnc.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw RemoteKeychainError(status: status) }
            return
        }
        let data = try JSONEncoder().encode(self)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw RemoteKeychainError(status: added) }
        } else if status != errSecSuccess {
            throw RemoteKeychainError(status: status)
        }
    }
}

private struct RemoteKeychainError: LocalizedError {
    let status: OSStatus
    var errorDescription: String? {
        "Schlüsselbund: " + (SecCopyErrorMessageString(status, nil) as String? ?? String(status))
    }
}

/// OpenSSH calls the bundled helper for interactive authentication. The per-session
/// socket lives in a private directory and keeps the answer out of argv and env.
@MainActor final class RemoteSSHAuth {
    private let folder: URL
    private let helper: URL
    private let listener: NWListener
    private var client: NWConnection?
    private var pendingStart: CheckedContinuation<[String: String], Error>?
    private var stopped = false
    var onPrompt: (String, Bool, Bool) -> Void = { _, _, _ in }

    init() throws {
        guard let helper = Bundle.main.url(forResource: "askpass", withExtension: nil, subdirectory: "RemoteScreen"),
              FileManager.default.isExecutableFile(atPath: helper.path) else { throw CocoaError(.fileNoSuchFile) }
        self.helper = helper
        var template = Array("/tmp/mt-ssh.XXXXXX".utf8CString)
        guard let path = mkdtemp(&template) else { throw POSIXError(.EIO) }
        folder = URL(fileURLWithPath: String(cString: path), isDirectory: true)
        let options = NWParameters.tcp
        options.requiredLocalEndpoint = .unix(path: folder.appendingPathComponent("ask").path)
        do {
            listener = try NWListener(using: options)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    var controlPath: String { folder.appendingPathComponent("control").path }

    func start() async throws -> [String: String] {
        try await withCheckedThrowingContinuation { continuation in
            pendingStart = continuation
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in self?.stateChanged(state) }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in
                    guard let self, !self.stopped, self.client == nil else { connection.cancel(); return }
                    self.client = connection
                    connection.start(queue: .main)
                    self.readPrompt(connection, request: Data())
                }
            }
            listener.start(queue: .main)
        }
    }

    private func stateChanged(_ state: NWListener.State) {
        switch state {
        case .ready:
            var environment = ProcessInfo.processInfo.environment
            environment["SSH_ASKPASS"] = helper.path
            environment["SSH_ASKPASS_REQUIRE"] = "force"
            environment["MACTOOLS_ASKPASS_SOCKET"] = folder.appendingPathComponent("ask").path
            pendingStart?.resume(returning: environment)
            pendingStart = nil
        case .failed(let error):
            pendingStart?.resume(throwing: error)
            pendingStart = nil
            stop()
        default:
            break
        }
    }

    private func readPrompt(_ connection: NWConnection, request: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self, self.client === connection else { return }
                let bytes = request + (data ?? Data())
                guard bytes.count <= 8192, error == nil else { self.answer(nil); return }
                if let end = bytes.firstIndex(of: 0),
                   let prompt = String(data: bytes.prefix(upTo: end), encoding: .utf8),
                   let separator = prompt.firstIndex(of: "\n") {
                    let hint = prompt[..<separator]
                    let message = String(prompt[prompt.index(after: separator)...])
                    let question = message.trimmingCharacters(in: .whitespacesAndNewlines)
                    let hostConfirmation = question.hasSuffix("continue connecting (yes/no/[fingerprint])?")
                        || question.hasSuffix("continue connecting (yes/no)?")
                    self.onPrompt(message, hint == "confirm" || hostConfirmation, hint == "none")
                } else if complete {
                    self.answer(nil)
                } else {
                    self.readPrompt(connection, request: bytes)
                }
            }
        }
    }

    func answer(_ value: String?) {
        guard let client else { return }
        self.client = nil
        let reply = value.map { Data(("+\($0)\n").utf8) }
        client.send(content: reply, contentContext: .finalMessage, isComplete: true,
                    completion: .contentProcessed { _ in client.cancel() })
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        pendingStart?.resume(throwing: CancellationError())
        pendingStart = nil
        client?.cancel()
        client = nil
        listener.cancel()
        try? FileManager.default.removeItem(at: folder)
    }
}

extension SSHConnectionSettings {
    /// Compare the OpenSSH prompt with this profile's effective user and host, including aliases.
    /// A password requested by ProxyJump belongs to a separate host.
    func standardPasswordPrompt() async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let output = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                process.arguments = arguments(mode: ["-G", "-T"])
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                do { try process.run() } catch { continuation.resume(returning: nil); return }

                let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: deadline)
                defer { deadline.cancel() }
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { continuation.resume(returning: nil); return }
                let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
                let user = lines.first(where: { $0.hasPrefix("user ") })?.dropFirst(5)
                let host = lines.first(where: { $0.hasPrefix("hostname ") })?.dropFirst(9)
                guard let user, let host else { continuation.resume(returning: nil); return }
                continuation.resume(returning: "\(user)@\(host)'s password:")
            }
        }
    }
}
