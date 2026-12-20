import Foundation

/// Authenticated frame order and pairing state, shared across callbacks for one socket.
@MainActor
final class BridgeSession {
    enum State { case waiting, approved, connected }
    private(set) var state: State = .waiting
    private var nextIn: UInt64 = 0
    private var nextOut: UInt64 = 0
    private var receivedDecision = false

    func approve() -> Bool {
        guard state == .waiting else { return false }
        state = .approved
        return true
    }

    func outgoing() -> String {
        defer { nextOut += 1 }
        return "mac:\(nextOut)"
    }

    func receive(_ message: [String: Any]) -> Bool {
        guard let type = message["type"] as? String, !type.isEmpty,
              message["_frame"] as? String == "phone:\(nextIn)" else { return false }
        switch type {
        case PhoneBridgeProtocol.pairDecision:
            guard state == .approved, !receivedDecision, message["approved"] as? Bool == true else { return false }
            receivedDecision = true
        case PhoneBridgeProtocol.pairComplete:
            guard state == .approved, message["trusted"] as? Bool == true else { return false }
            state = .connected
        case PhoneBridgeProtocol.pairHello, PhoneBridgeProtocol.pairChallenge:
            return false
        default:
            guard state == .connected else { return false }
        }
        nextIn += 1
        return true
    }
}
