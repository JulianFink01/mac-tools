import Foundation

private struct RelayAddress {
    let url: URL
    let ticket: String
}

@main struct RemoteScreenRelayChecks {
    static func main() async throws {
        var descriptors: [Int32] = [-1, -1]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
        let relayStream = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        let sshStream = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        let firstServerData = DispatchSemaphore(value: 0)
        let relay = try RemoteScreenRelay(stream: relayStream, onFirstServerData: {
            firstServerData.signal()
        }) { _ in }
        defer { relay.stop() }
        let address: RelayAddress = await withCheckedContinuation { ready in
            relay.start { endpoint, ticket in ready.resume(returning: RelayAddress(url: URL(string: endpoint)!, ticket: ticket)) }
        }
        precondition(address.url.host == "127.0.0.1")

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let invalid = session.webSocketTask(with: address.url, protocols: ["invalid-ticket"])
        invalid.resume()
        do {
            _ = try await invalid.receive()
            preconditionFailure("Unauthenticated viewer received a message")
        } catch {
            invalid.cancel()
        }

        let valid = session.webSocketTask(with: address.url, protocols: [address.ticket])
        valid.resume()
        let keyEvent = Data([4, 1, 0, 0, 0, 0, 0, 97])
        let frameBytes = Data((0..<(2 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0) })
        let ssh = Task.detached {
            let sent = try sshStream.read(upToCount: keyEvent.count)
            precondition(sent == keyEvent)
            precondition(firstServerData.wait(timeout: .now()) == .timedOut)
            try sshStream.write(contentsOf: frameBytes)
        }
        try await valid.send(.data(keyEvent))
        var received = Data()
        while received.count < frameBytes.count {
            guard case .data(let chunk) = try await valid.receive() else {
                preconditionFailure("Expected a binary frame")
            }
            received.append(chunk)
        }
        try await ssh.value
        precondition(received == frameBytes)
        precondition(firstServerData.wait(timeout: .now()) == .success)
        precondition(firstServerData.wait(timeout: .now()) == .timedOut)
        valid.cancel(with: .normalClosure, reason: nil)
        print("PASS: unauthenticated WebSocket rejected, authenticated bidirectional binary data preserved; VNC negotiation starts exactly once on first server data")
    }
}
