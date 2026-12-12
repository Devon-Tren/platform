import CryptoKit
import Foundation
import Testing
@testable import PlatformKit

/// The remote's handshake and channel (RemoteNoise), the pairing code, and the phone's board.
@Suite struct RemoteNoiseTests {
    let mac = Curve25519.KeyAgreement.PrivateKey()
    let phone = Curve25519.KeyAgreement.PrivateKey()
    let token = Data((0..<32).map { _ in UInt8.random(in: 0...255) })

    /// Runs both handshake messages; returns the phone's and the Mac's ciphers.
    func handshake(mode: RemoteNoise.Mode = .connect, phoneToken: Data? = nil, macToken: Data? = nil,
                   macKeyAtPhone: Curve25519.KeyAgreement.PublicKey? = nil) throws
        -> (phone: RemoteCiphers, mac: RemoteCiphers, seenKey: Data, hello: Data, welcome: Data) {
        var initiator = RemoteNoise.Initiator(mode: mode, localStatic: phone, remoteStatic: macKeyAtPhone ?? mac.publicKey,
                                              preSharedKey: phoneToken)
        let first = try initiator.writeFirst(payload: Data("hello".utf8))
        var responder = RemoteNoise.Responder(localStatic: mac)
        let read = try responder.readFirst(first) { _ in macToken }
        let (second, macCiphers) = try responder.writeSecond(payload: Data("welcome".utf8))
        let (welcome, phoneCiphers) = try initiator.readSecond(second)
        return (phoneCiphers, macCiphers, read.initiator.rawRepresentation, read.payload, welcome)
    }

    @Test func connectingAuthenticatesBothSidesAndEncryptsBothWays() throws {
        var (phoneSide, macSide, seenKey, hello, welcome) = try handshake()
        #expect(seenKey == phone.publicKey.rawRepresentation, "the Mac learns which phone it is")
        #expect(hello == Data("hello".utf8) && welcome == Data("welcome".utf8))
        for n in 0..<3 {
            let up = try phoneSide.sending.seal(Data("command \(n)".utf8))
            #expect(try macSide.receiving.open(up) == Data("command \(n)".utf8))
            let down = try macSide.sending.seal(Data("event \(n)".utf8))
            #expect(try phoneSide.receiving.open(down) == Data("event \(n)".utf8))
        }
    }

    @Test func aPhoneTalkingToAnotherMacGetsNowhere() {
        let impostor = Curve25519.KeyAgreement.PrivateKey()
        // The phone encrypts to the Mac it paired with; a different Mac can't read its first message.
        var initiator = RemoteNoise.Initiator(mode: .connect, localStatic: phone, remoteStatic: mac.publicKey)
        let first = try! initiator.writeFirst(payload: Data("hello".utf8))
        var responder = RemoteNoise.Responder(localStatic: impostor)
        #expect(throws: RemoteNoise.Failure.authentication) { try responder.readFirst(first) { _ in nil } }
    }

    @Test func pairingWorksOnlyWithTheToken() throws {
        let (_, _, seenKey, _, _) = try handshake(mode: .pair, phoneToken: token, macToken: token)
        #expect(seenKey == phone.publicKey.rawRepresentation)
        let wrong = Data(repeating: 7, count: 32)
        #expect(throws: RemoteNoise.Failure.authentication) { try handshake(mode: .pair, phoneToken: wrong, macToken: token) }
        #expect(throws: RemoteNoise.Failure.missingPreSharedKey) { try handshake(mode: .pair, phoneToken: token, macToken: nil) }
        #expect(throws: RemoteNoise.Failure.missingPreSharedKey) { try handshake(mode: .pair, phoneToken: nil, macToken: token) }
    }

    @Test func aChangedFirstMessageOrModeIsRefused() throws {
        var initiator = RemoteNoise.Initiator(mode: .pair, localStatic: phone, remoteStatic: mac.publicKey, preSharedKey: token)
        let first = try initiator.writeFirst(payload: Data("hello".utf8))
        for index in [1, 40, first.count - 1] {
            var changed = first
            changed[index] ^= 0x01
            var responder = RemoteNoise.Responder(localStatic: mac)
            #expect(throws: (any Error).self) { try responder.readFirst(changed) { _ in token } }
        }
        // Claiming an ordinary connection instead of pairing changes the prologue, so nothing decrypts.
        var downgraded = first
        downgraded[0] = RemoteNoise.Mode.connect.rawValue
        var responder = RemoteNoise.Responder(localStatic: mac)
        #expect(throws: (any Error).self) { try responder.readFirst(downgraded) { _ in token } }
        #expect(throws: RemoteNoise.Failure.malformed) { try responder.readFirst(Data([2, 1, 2, 3])) { _ in token } }
    }

    @Test func replayedReorderedOrChangedMessagesDontDecrypt() throws {
        var (phoneSide, macSide, _, _, _) = try handshake()
        let first = try phoneSide.sending.seal(Data("merge T1".utf8))
        let second = try phoneSide.sending.seal(Data("merge T2".utf8))
        #expect(throws: RemoteNoise.Failure.authentication) { try macSide.receiving.open(second) }   // out of order
        #expect(try macSide.receiving.open(first) == Data("merge T1".utf8))
        #expect(throws: RemoteNoise.Failure.authentication) { try macSide.receiving.open(first) }    // replayed
        var changed = second
        changed[0] ^= 0x80
        #expect(throws: RemoteNoise.Failure.authentication) { try macSide.receiving.open(changed) }
        #expect(try macSide.receiving.open(second) == Data("merge T2".utf8))
    }

    @Test func everyConnectionHasItsOwnKeys() throws {
        var one = try handshake()
        var two = try handshake()
        let a = try one.phone.sending.seal(Data("same".utf8))
        let b = try two.phone.sending.seal(Data("same".utf8))
        #expect(a != b)
        #expect(throws: RemoteNoise.Failure.authentication) { try two.mac.receiving.open(a) }
    }

    @Test func theProtocolNamesFollowNoise() {
        // A 32-character name is used as the hash as it is; a longer one is hashed.
        #expect(RemoteNoise.Mode.connect.protocolName.utf8.count == 32)
        let state = RemoteNoise.SymmetricState(protocolName: RemoteNoise.Mode.connect.protocolName)
        #expect(state.hash == Data("Noise_IK_25519_ChaChaPoly_SHA256".utf8) && state.chainingKey == state.hash)
        let pairing = RemoteNoise.SymmetricState(protocolName: RemoteNoise.Mode.pair.protocolName)
        #expect(pairing.hash == Data(SHA256.hash(data: Data("Noise_IKpsk1_25519_ChaChaPoly_SHA256".utf8))))
        // HKDF as Noise defines it (HMAC-SHA256 chained outputs).
        let out = RemoteNoise.hkdf(Data(repeating: 1, count: 32), Data("ikm".utf8), outputs: 2)
        let temp = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: Data("ikm".utf8), using: SymmetricKey(data: Data(repeating: 1, count: 32)))))
        #expect(out[0] == Data(HMAC<SHA256>.authenticationCode(for: Data([1]), using: temp)))
        #expect(out[1] == Data(HMAC<SHA256>.authenticationCode(for: out[0] + [2], using: temp)))
    }

    // MARK: Pairing code

    @Test func thePairingLinkRoundTripsAndRefusesBadOnes() throws {
        let invitation = PairingInvitation(macName: "Studio Mac", macKey: mac.publicKey.rawRepresentation, token: token,
                                           hosts: ["192.168.1.20", "10.0.0.5"], port: 51_234,
                                           expires: Date(timeIntervalSince1970: 1_900_000_000))
        let url = invitation.url
        #expect(url.absoluteString.hasPrefix("platform-remote://pair?v=1&"))
        #expect(PairingInvitation(url: url) == invitation)
        #expect(PairingInvitation(text: "  \"\(url.absoluteString)\"\n") == invitation)
        #expect(PairingInvitation(text: "https://example.com/pair") == nil)
        var short = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        short.queryItems = short.queryItems!.map { $0.name == "t" ? URLQueryItem(name: "t", value: "AAAA") : $0 }
        #expect(PairingInvitation(url: short.url!) == nil, "a token that isn't 32 bytes")
        #expect(invitation.isExpired(now: Date(timeIntervalSince1970: 1_900_000_000)))
        #expect(!invitation.isExpired(now: Date(timeIntervalSince1970: 1_899_999_999)))
        let paired = PairedMac(name: "Studio Mac", publicKey: invitation.macKey, hosts: [], port: 1, pairedAt: Date())
        #expect(paired.serviceName == "Platform-\(paired.id)" && paired.id.count == 16)
    }

    // MARK: The phone's board

    @Test func thePhoneSeesTheBoardButNotTheMacsPrivateParts() throws {
        var snapshot = EngineSnapshot(chat: [ChatMessage(role: .user, text: "hi")], status: EngineStatus(activity: "Running T1…"))
        snapshot.terminals = []
        snapshot.agentSettings = AgentSettings()
        snapshot.otherWorkspaces = []
        guard case .snapshot(let trimmed)? = RemoteEvents.forPhone(.snapshot(snapshot)) else { Issue.record("no snapshot"); return }
        #expect(trimmed.terminals == nil && trimmed.agentSettings == nil && trimmed.otherWorkspaces == nil && trimmed.config == nil)
        #expect(trimmed.chat.count == 1)
        #expect(RemoteEvents.forPhone(.terminalsUpdated([])) == nil)
        #expect(RemoteEvents.forPhone(.importableProjects([])) == nil)
        #expect(RemoteEvents.forPhone(.chatCleared) != nil)

        var board = RemoteBoard()
        board.apply(EventEnvelope(sequence: 10, event: .snapshot(trimmed)))
        #expect(board.hasSnapshot && board.lastSequence == 10 && board.status.activity == "Running T1…")
        let run = UUID()
        board.apply(EventEnvelope(sequence: 11, event: .chatDelta(runID: run, text: "Work")))
        board.apply(EventEnvelope(sequence: 12, event: .chatDelta(runID: run, text: "ing")))
        #expect(board.streamingText == "Working")
        board.apply(EventEnvelope(sequence: 13, event: .chatMessage(ChatMessage(role: .assistant, text: "Done."))))
        #expect(board.streamingText == nil && board.chat.count == 2 && board.lastSequence == 13)
        #expect(board.apply(EventEnvelope(sequence: 0, event: .commandRejected(commandID: UUID(), reason: "Only the Mac can do that."))) != nil)
        #expect(board.lastSequence == 13, "an answer only for this phone doesn't move where it picks up from")
    }

    @Test func onlyTheNewestLedgerOrStatusMatters() {
        let ledger = Ledger(projectID: "p", repositoryPath: "/r", targetBranch: "main")
        #expect(RemoteEvents.supersedes(.ledgerUpdated(revision: 2, ledger: ledger), .ledgerUpdated(revision: 1, ledger: ledger)))
        #expect(RemoteEvents.supersedes(.statusUpdated(EngineStatus()), .statusUpdated(EngineStatus())))
        #expect(!RemoteEvents.supersedes(.chatMessage(ChatMessage(role: .user, text: "a")), .chatMessage(ChatMessage(role: .user, text: "b"))))
        #expect(!RemoteEvents.supersedes(.ledgerUpdated(revision: 2, ledger: ledger), .statusUpdated(EngineStatus())))
    }
}
