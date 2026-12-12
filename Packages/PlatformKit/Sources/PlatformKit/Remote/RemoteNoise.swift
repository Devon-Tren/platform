import CryptoKit
import Foundation

/// The encrypted channel between the iPhone remote and the Mac, following the Noise Protocol Framework
/// (noiseprotocol.org, revision 34) with CryptoKit's Curve25519, ChaChaPoly and SHA-256:
///
/// - **Connecting** is `Noise_IK`: the phone already knows the Mac's public key (from pairing) and sends its own
///   encrypted; the Mac answers only a phone it has paired with. Both sides are authenticated, each connection has
///   fresh keys (forward secrecy), and a recorded message can't be replayed.
/// - **Pairing** is `Noise_IKpsk1`: the same, with the QR code's one-time 32-byte token mixed in as a pre-shared key
///   right after the first message's keys, so the Mac knows on the first message that the phone saw its screen.
///
/// The phone is the initiator, the Mac the responder. The first byte of the first message says which of the two it
/// is; it goes into the prologue, so changing it breaks the handshake.
public enum RemoteNoise {
    public enum Mode: UInt8, Sendable, Codable {
        case connect = 1
        case pair = 2

        var protocolName: String {
            switch self {
            case .connect: "Noise_IK_25519_ChaChaPoly_SHA256"
            case .pair: "Noise_IKpsk1_25519_ChaChaPoly_SHA256"
            }
        }
    }

    public enum Failure: Error, Equatable, Sendable {
        case malformed
        /// A message didn't decrypt: the wrong key or token, or it was changed on the way.
        case authentication
        case missingPreSharedKey
        case exhausted
    }

    static let keyLength = 32
    static let tagLength = 16
    static func prologue(_ mode: Mode) -> Data { Data("platform-remote/1".utf8) + [mode.rawValue] }

    /// The phone's side.
    public struct Initiator {
        private var state: SymmetricState
        private let mode: Mode
        private let localStatic: Curve25519.KeyAgreement.PrivateKey
        private let remoteStatic: Curve25519.KeyAgreement.PublicKey
        private let psk: Data?
        private var ephemeral: Curve25519.KeyAgreement.PrivateKey?

        public init(mode: Mode, localStatic: Curve25519.KeyAgreement.PrivateKey, remoteStatic: Curve25519.KeyAgreement.PublicKey,
                    preSharedKey: Data? = nil) {
            self.mode = mode
            self.localStatic = localStatic
            self.remoteStatic = remoteStatic
            psk = preSharedKey
            state = SymmetricState(protocolName: mode.protocolName)
            state.mixHash(RemoteNoise.prologue(mode))
            state.mixHash(remoteStatic.rawRepresentation)   // <- s
        }

        /// `-> e, es, s, ss` (and `psk` when pairing), then the payload.
        public mutating func writeFirst(payload: Data) throws -> Data {
            if mode == .pair, psk?.count != RemoteNoise.keyLength { throw Failure.missingPreSharedKey }
            let e = Curve25519.KeyAgreement.PrivateKey()
            ephemeral = e
            var out = Data([mode.rawValue])
            out += e.publicKey.rawRepresentation
            state.mixHash(e.publicKey.rawRepresentation)
            if mode == .pair { state.mixKey(e.publicKey.rawRepresentation) }
            state.mixKey(try RemoteNoise.dh(e, remoteStatic))
            out += try state.encryptAndHash(localStatic.publicKey.rawRepresentation)
            state.mixKey(try RemoteNoise.dh(localStatic, remoteStatic))
            if mode == .pair, let psk { state.mixKeyAndHash(psk) }
            out += try state.encryptAndHash(payload)
            return out
        }

        /// `<- e, ee, se`, then the Mac's payload. Returns the transport ciphers.
        public mutating func readSecond(_ message: Data) throws -> (payload: Data, ciphers: RemoteCiphers) {
            guard let e = ephemeral, message.count >= RemoteNoise.keyLength + RemoteNoise.tagLength else { throw Failure.malformed }
            let bytes = Data(message)
            let reRaw = bytes.prefix(RemoteNoise.keyLength)
            guard let re = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: reRaw) else { throw Failure.malformed }
            state.mixHash(Data(reRaw))
            if mode == .pair { state.mixKey(Data(reRaw)) }
            state.mixKey(try RemoteNoise.dh(e, re))
            state.mixKey(try RemoteNoise.dh(localStatic, re))
            let payload = try state.decryptAndHash(Data(bytes.dropFirst(RemoteNoise.keyLength)))
            let (first, second) = state.split()
            ephemeral = nil
            return (payload, RemoteCiphers(sending: RemoteCipher(key: first), receiving: RemoteCipher(key: second)))
        }
    }

    /// The Mac's side.
    public struct Responder {
        private var state: SymmetricState?
        private let localStatic: Curve25519.KeyAgreement.PrivateKey
        private var mode: Mode?
        private var remoteEphemeral: Curve25519.KeyAgreement.PublicKey?
        private var remoteStatic: Curve25519.KeyAgreement.PublicKey?

        public init(localStatic: Curve25519.KeyAgreement.PrivateKey) {
            self.localStatic = localStatic
        }

        /// The mode a first message asks for, before reading it.
        public static func mode(of message: Data) -> Mode? { message.first.flatMap(Mode.init(rawValue:)) }

        /// Reads `-> e, es, s, ss` (and `psk` when pairing): the phone's public key and its payload. `preSharedKey` is
        /// asked for only when the phone is pairing; the payload decrypts only with the right token.
        public mutating func readFirst(_ message: Data, preSharedKey: (Mode) -> Data?) throws
            -> (mode: Mode, initiator: Curve25519.KeyAgreement.PublicKey, payload: Data) {
            let bytes = Data(message)
            let staticLength = RemoteNoise.keyLength + RemoteNoise.tagLength
            guard let mode = Self.mode(of: bytes), bytes.count >= 1 + RemoteNoise.keyLength + staticLength + RemoteNoise.tagLength else {
                throw Failure.malformed
            }
            var state = SymmetricState(protocolName: mode.protocolName)
            state.mixHash(RemoteNoise.prologue(mode))
            state.mixHash(localStatic.publicKey.rawRepresentation)
            var cursor = bytes.dropFirst()
            let reRaw = Data(cursor.prefix(RemoteNoise.keyLength))
            cursor = cursor.dropFirst(RemoteNoise.keyLength)
            guard let re = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: reRaw) else { throw Failure.malformed }
            state.mixHash(reRaw)
            if mode == .pair { state.mixKey(reRaw) }
            state.mixKey(try RemoteNoise.dh(localStatic, re))
            let rsRaw = try state.decryptAndHash(Data(cursor.prefix(staticLength)))
            cursor = cursor.dropFirst(staticLength)
            guard let rs = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: rsRaw) else { throw Failure.malformed }
            state.mixKey(try RemoteNoise.dh(localStatic, rs))
            if mode == .pair {
                guard let psk = preSharedKey(mode), psk.count == RemoteNoise.keyLength else { throw Failure.missingPreSharedKey }
                state.mixKeyAndHash(psk)
            }
            let payload = try state.decryptAndHash(Data(cursor))
            self.state = state
            self.mode = mode
            remoteEphemeral = re
            remoteStatic = rs
            return (mode, rs, payload)
        }

        /// `<- e, ee, se`, then the payload. Returns the message to send and the transport ciphers.
        public mutating func writeSecond(payload: Data) throws -> (message: Data, ciphers: RemoteCiphers) {
            guard var state, let mode, let re = remoteEphemeral, let rs = remoteStatic else { throw Failure.malformed }
            let e = Curve25519.KeyAgreement.PrivateKey()
            var out = e.publicKey.rawRepresentation
            state.mixHash(e.publicKey.rawRepresentation)
            if mode == .pair { state.mixKey(e.publicKey.rawRepresentation) }
            state.mixKey(try RemoteNoise.dh(e, re))
            state.mixKey(try RemoteNoise.dh(e, rs))
            out += try state.encryptAndHash(payload)
            let (first, second) = state.split()
            self.state = nil
            return (out, RemoteCiphers(sending: RemoteCipher(key: second), receiving: RemoteCipher(key: first)))
        }
    }

    static func dh(_ privateKey: Curve25519.KeyAgreement.PrivateKey, _ publicKey: Curve25519.KeyAgreement.PublicKey) throws -> Data {
        // CryptoKit refuses a low-order public key (an all-zero result), which Noise allows refusing.
        guard let secret = try? privateKey.sharedSecretFromKeyAgreement(with: publicKey) else { throw Failure.authentication }
        return secret.withUnsafeBytes { Data($0) }
    }

    /// Noise's HKDF: HMAC-SHA256 keyed by the chaining key.
    static func hkdf(_ chainingKey: Data, _ input: Data, outputs: Int) -> [Data] {
        let tempKey = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: chainingKey))))
        var results: [Data] = []
        var previous = Data()
        for index in 1...outputs {
            previous = Data(HMAC<SHA256>.authenticationCode(for: previous + [UInt8(index)], using: tempKey))
            results.append(previous)
        }
        return results
    }

    static func nonce(_ counter: UInt64) throws -> ChaChaPoly.Nonce {
        var bytes = Data(count: 4)
        withUnsafeBytes(of: counter.littleEndian) { bytes.append(contentsOf: $0) }
        return try ChaChaPoly.Nonce(data: bytes)
    }

    static func seal(_ key: SymmetricKey, _ counter: UInt64, ad: Data, _ plaintext: Data) throws -> Data {
        let box = try ChaChaPoly.seal(plaintext, using: key, nonce: try nonce(counter), authenticating: ad)
        // `ciphertext` is a slice of the combined box (it starts after the nonce); copy it so indices start at 0.
        var sealed = Data(box.ciphertext)
        sealed.append(box.tag)
        return sealed
    }

    static func open(_ key: SymmetricKey, _ counter: UInt64, ad: Data, _ ciphertext: Data) throws -> Data {
        let bytes = Data(ciphertext)
        guard bytes.count >= tagLength else { throw Failure.malformed }
        do {
            let box = try ChaChaPoly.SealedBox(nonce: try nonce(counter), ciphertext: bytes.prefix(bytes.count - tagLength),
                                               tag: bytes.suffix(tagLength))
            return try ChaChaPoly.open(box, using: key, authenticating: ad)
        } catch {
            throw Failure.authentication
        }
    }

    /// Noise's SymmetricState and CipherState for the handshake.
    struct SymmetricState {
        var chainingKey: Data
        var hash: Data
        var key: SymmetricKey?
        var counter: UInt64 = 0

        init(protocolName: String) {
            let name = Data(protocolName.utf8)
            hash = name.count <= 32 ? name + Data(count: 32 - name.count) : Data(SHA256.hash(data: name))
            chainingKey = hash
        }

        mutating func mixHash(_ data: Data) { hash = Data(SHA256.hash(data: hash + data)) }

        mutating func mixKey(_ input: Data) {
            let out = RemoteNoise.hkdf(chainingKey, input, outputs: 2)
            chainingKey = out[0]
            key = SymmetricKey(data: out[1])
            counter = 0
        }

        mutating func mixKeyAndHash(_ input: Data) {
            let out = RemoteNoise.hkdf(chainingKey, input, outputs: 3)
            chainingKey = out[0]
            mixHash(out[1])
            key = SymmetricKey(data: out[2])
            counter = 0
        }

        mutating func encryptAndHash(_ plaintext: Data) throws -> Data {
            guard let key else { mixHash(plaintext); return plaintext }
            let ciphertext = try RemoteNoise.seal(key, counter, ad: hash, plaintext)
            counter += 1
            mixHash(ciphertext)
            return ciphertext
        }

        mutating func decryptAndHash(_ ciphertext: Data) throws -> Data {
            guard let key else { mixHash(ciphertext); return ciphertext }
            let plaintext = try RemoteNoise.open(key, counter, ad: hash, ciphertext)
            counter += 1
            mixHash(ciphertext)
            return plaintext
        }

        func split() -> (SymmetricKey, SymmetricKey) {
            let out = RemoteNoise.hkdf(chainingKey, Data(), outputs: 2)
            return (SymmetricKey(data: out[0]), SymmetricKey(data: out[1]))
        }
    }
}

/// One direction of an established channel. Every message has the next nonce, so a message replayed, dropped or
/// reordered doesn't decrypt.
public struct RemoteCipher: Sendable {
    private let key: SymmetricKey
    private var counter: UInt64 = 0

    init(key: SymmetricKey) { self.key = key }

    public mutating func seal(_ plaintext: Data) throws -> Data {
        guard counter < UInt64.max else { throw RemoteNoise.Failure.exhausted }
        defer { counter += 1 }
        return try RemoteNoise.seal(key, counter, ad: Data(), plaintext)
    }

    public mutating func open(_ ciphertext: Data) throws -> Data {
        guard counter < UInt64.max else { throw RemoteNoise.Failure.exhausted }
        let plaintext = try RemoteNoise.open(key, counter, ad: Data(), ciphertext)
        counter += 1
        return plaintext
    }
}

public struct RemoteCiphers: Sendable {
    public var sending: RemoteCipher
    public var receiving: RemoteCipher
}
