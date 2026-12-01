import Foundation
import Network

/// Moves RFB bytes between the SSH process and the bundled WebKit viewer.
/// Network state is confined to queue. Each direction has one transfer in flight.
final class RemoteScreenRelay: @unchecked Sendable {
    private let queue = DispatchQueue(label: "MacTools.RemoteScreen.relay", qos: .userInitiated)
    private let readQueue = DispatchQueue(label: "MacTools.RemoteScreen.read", qos: .userInitiated)
    private let writeQueue = DispatchQueue(label: "MacTools.RemoteScreen.write", qos: .userInitiated)
    private let stream: FileHandle
    private let listener: NWListener
    private let ticket = "mactools-" + UUID().uuidString
    private let onFirstServerData: @Sendable () -> Void
    private let onFailure: @Sendable (String) -> Void
    private var candidates: [ObjectIdentifier: NWConnection] = [:]
    private var viewer: NWConnection?
    private var stopped = false

    init(stream: FileHandle, onFirstServerData: @escaping @Sendable () -> Void = {}, onFailure: @escaping @Sendable (String) -> Void) throws {
        self.stream = stream
        self.onFirstServerData = onFirstServerData
        self.onFailure = onFailure
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)

        let webSocket = NWProtocolWebSocket.Options()
        webSocket.autoReplyPing = true
        webSocket.maximumMessageSize = 1_048_576
        let ticket = self.ticket
        webSocket.setClientRequestHandler(queue) { protocols, _ in
            guard protocols == [ticket] else { return .init(status: .reject, subprotocol: nil) }
            return .init(status: .accept, subprotocol: ticket)
        }
        parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at: 0)
        listener = try NWListener(using: parameters)
    }

    func start(onReady: @escaping @Sendable (String, String) -> Void) {
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, !self.stopped else { return }
            switch state {
            case .ready:
                guard let port = self.listener.port else { self.finish("Lokaler Bildschirmkanal fehlt."); return }
                onReady("ws://127.0.0.1:\(port.rawValue)/rfb", self.ticket)
            case .failed(let error):
                self.finish("Lokaler Bildschirmkanal: \(error.localizedDescription)")
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.accept(connection)
        }
        listener.start(queue: queue)
    }

    private func accept(_ connection: NWConnection) {
        guard !stopped, viewer == nil, candidates.count < 8 else { connection.cancel(); return }
        let key = ObjectIdentifier(connection)
        candidates[key] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, !self.stopped else { return }
            switch state {
            case .ready:
                self.candidates.removeValue(forKey: key)
                let handshake = connection.metadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                guard self.viewer == nil, handshake?.selectedSubprotocol == self.ticket else {
                    connection.cancel()
                    return
                }
                self.viewer = connection
                self.listener.cancel()
                for candidate in self.candidates.values { candidate.cancel() }
                self.candidates.removeAll()
                self.readSSH(for: connection, firstRead: true)
                self.readViewer(connection)
            case .failed, .cancelled:
                self.candidates.removeValue(forKey: key)
                if self.viewer === connection { self.finish("Lokaler Bildschirmkanal unterbrochen.") }
                else { connection.cancel() }
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.candidates.removeValue(forKey: key)?.cancel()
        }
    }

    private func readSSH(for connection: NWConnection, firstRead: Bool = false) {
        readQueue.async { [weak self] in
            guard let self else { return }
            var bytes = Data(count: 128 * 1024)
            let count = bytes.withUnsafeMutableBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return 0 }
                var total: Int
                repeat { total = recv(self.stream.fileDescriptor, base, buffer.count, 0) } while total < 0 && errno == EINTR
                while total > 0 && total < buffer.count {
                    let more = recv(self.stream.fileDescriptor, base.advanced(by: total), buffer.count - total, MSG_DONTWAIT)
                    if more < 0 && errno == EINTR { continue }
                    guard more > 0 else { break }
                    total += more
                }
                return total
            }
            guard count > 0 else {
                self.queue.async { self.finish("Der SSH-Bildkanal wurde geschlossen.") }
                return
            }
            if firstRead { self.onFirstServerData() }
            bytes.count = count
            let context = NWConnection.ContentContext(identifier: "rfb", metadata: [
                NWProtocolWebSocket.Metadata(opcode: .binary)
            ])
            connection.send(content: bytes, contentContext: context, isComplete: true,
                            completion: .contentProcessed { [weak self] error in
                guard let self, !self.stopped else { return }
                if error == nil { self.readSSH(for: connection) }
                else { self.finish("Bilddaten konnten nicht übertragen werden.") }
            })
        }
    }

    private func readViewer(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] data, context, complete, error in
            guard let self, !self.stopped else { return }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if error == nil, complete, let data, metadata?.opcode == .binary {
                self.writeQueue.async {
                    let written = (try? self.stream.write(contentsOf: data)) != nil
                    self.queue.async {
                        guard !self.stopped else { return }
                        if written { self.readViewer(connection) }
                        else { self.finish("Eingaben konnten nicht an den SSH-Tunnel gesendet werden.") }
                    }
                }
            } else {
                self.finish("Lokaler Bildschirmkanal geschlossen.")
            }
        }
    }

    func stop() {
        queue.async { self.finish(nil) }
    }

    private func finish(_ error: String?) {
        guard !stopped else { return }
        stopped = true
        listener.cancel()
        viewer?.cancel()
        viewer = nil
        for candidate in candidates.values { candidate.cancel() }
        candidates.removeAll()
        shutdown(stream.fileDescriptor, SHUT_RDWR)
        if let error { onFailure(error) }
    }
}
