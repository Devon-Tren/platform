import CryptoKit
import Foundation
import Network
import os

public enum RemoteChannelError: Error, LocalizedError, Equatable, Sendable {
    case closed
    case timedOut
    case frameTooLarge(Int)
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .closed: "The connection closed."
        case .timedOut: "The Mac didn't answer in time."
        case .frameTooLarge(let size): "A message of \(size) bytes is too large."
        case .failed(let reason): reason
        }
    }
}

/// Length-prefixed frames (a 4-byte big-endian length, then the bytes) over one TCP connection.
public final class RemoteFrames: @unchecked Sendable {
    public let connection: NWConnection
    private let queue = DispatchQueue(label: "dev.platform.remote.frames")
    private let pending = OSAllocatedUnfairLock(initialState: 0)

    public init(_ connection: NWConnection) {
        self.connection = connection
    }

    /// TCP with keepalives (a phone that leaves the network is noticed within about a minute) and no cellular.
    public static func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 20
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 4
        tcp.connectionTimeout = 6
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.prohibitedInterfaceTypes = [.cellular]
        return parameters
    }

    /// Starts the connection and waits until it is ready.
    public func start(timeout: Duration) async throws {
        let resumed = OSAllocatedUnfairLock(initialState: false)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                @Sendable func finish(_ result: Result<Void, Error>) {
                    guard resumed.withLock({ done in defer { done = true }; return !done }) else { return }
                    continuation.resume(with: result)
                }
                connection.stateUpdateHandler = { [connection] state in
                    switch state {
                    case .ready: finish(.success(()))
                    case .failed(let error): finish(.failure(RemoteChannelError.failed(error.localizedDescription)))
                    case .cancelled: finish(.failure(RemoteChannelError.closed))
                    case .waiting(let error):
                        // No route (the Mac isn't on this network, or Bonjour can't find it): give up instead of waiting.
                        connection.cancel()
                        finish(.failure(RemoteChannelError.failed(error.localizedDescription)))
                    default: break
                    }
                }
                connection.start(queue: queue)
                let nanoseconds = timeout.components.seconds * 1_000_000_000 + timeout.components.attoseconds / 1_000_000_000
                queue.asyncAfter(deadline: .now() + .nanoseconds(Int(nanoseconds))) { [connection] in
                    guard !resumed.withLock({ $0 }) else { return }
                    connection.cancel()
                    finish(.failure(RemoteChannelError.timedOut))
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    /// Queues one frame. Frames go out in the order they're queued; a failure closes the connection, which the
    /// reading side then sees.
    public func send(_ body: Data) {
        var frame = Data(capacity: body.count + 4)
        withUnsafeBytes(of: UInt32(body.count).bigEndian) { frame.append(contentsOf: $0) }
        frame.append(body)
        let size = frame.count
        pending.withLock { $0 += size }
        connection.send(content: frame, completion: .contentProcessed { [connection, pending] error in
            pending.withLock { $0 -= size }
            if error != nil { connection.cancel() }
        })
    }

    /// Bytes queued but not yet handed to the network: how far behind the other side is.
    public var pendingBytes: Int { pending.withLock { $0 } }

    /// The next frame. Throws when the connection closes or a frame is larger than `maxLength`.
    public func receive(maxLength: Int) async throws -> Data {
        let header = try await read(exactly: 4)
        let length = Int(header.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        guard length <= maxLength else {
            connection.cancel()
            throw RemoteChannelError.frameTooLarge(length)
        }
        return length == 0 ? Data() : try await read(exactly: length)
    }

    private func read(exactly count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, isComplete, error in
                if let data, data.count == count {
                    continuation.resume(returning: data)
                } else if let error {
                    continuation.resume(throwing: RemoteChannelError.failed(error.localizedDescription))
                } else {
                    _ = isComplete
                    continuation.resume(throwing: RemoteChannelError.closed)
                }
            }
        }
    }

    public func cancel() { connection.cancel() }
}

/// An established encrypted channel: JSON values, each sealed with the next nonce of its direction.
public final class RemoteChannel: @unchecked Sendable {
    public let frames: RemoteFrames
    private let sending: OSAllocatedUnfairLock<RemoteCipher>
    private let receiving: OSAllocatedUnfairLock<RemoteCipher>
    private let encoder = RemoteProtocol.encoder()

    public init(frames: RemoteFrames, ciphers: RemoteCiphers) {
        self.frames = frames
        sending = OSAllocatedUnfairLock(initialState: ciphers.sending)
        receiving = OSAllocatedUnfairLock(initialState: ciphers.receiving)
    }

    /// Seals and queues a value. Sealing and queueing happen together, so messages leave in nonce order whichever
    /// task sends them.
    public func send<Value: Encodable>(_ value: Value) throws {
        let body = try encoder.encode(value)
        try sending.withLock { cipher in
            frames.send(try cipher.seal(body))
        }
    }

    /// The next value. One task reads at a time.
    public func receive<Value: Decodable>(_ type: Value.Type) async throws -> Value {
        let sealed = try await frames.receive(maxLength: RemoteProtocol.maxFrame)
        let body = try receiving.withLock { try $0.open(sealed) }
        return try RemoteProtocol.decoder().decode(type, from: body)
    }

    public func close() { frames.cancel() }
}
