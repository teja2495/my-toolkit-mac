// Run from the repo root with swiftc (see Tests/BridgeSession/check.sh).
import Foundation

let session = BridgeSession()
let complete: [String: Any] = ["_frame": "phone:0", "type": "pair.complete", "trusted": true]
precondition(!session.receive(complete))
precondition(session.approve() && !session.approve())
precondition(session.outgoing() == "mac:0")
precondition(!session.receive(["_frame": "phone:0", "type": "vault.sync"]))
precondition(!session.receive(["_frame": "phone:0", "type": "pair.complete", "trusted": false]))
precondition(session.receive(complete))
precondition(!session.receive(complete))
precondition(!session.receive(["_frame": "phone:1", "type": "pair.complete", "trusted": true]))
precondition(!session.receive(["_frame": "mac:1", "type": "vault.sync"]))
precondition(!session.receive(["_frame": "phone:2", "type": "vault.sync"]))
precondition(session.receive(["_frame": "phone:1", "type": "vault.sync"]))

let manual = BridgeSession()
precondition(manual.approve())
precondition(manual.receive(["_frame": "phone:0", "type": "pair.decision", "approved": true]))
precondition(manual.receive(["_frame": "phone:1", "type": "pair.complete", "trusted": true]))

let suite = "toolkit-session-check-" + UUID().uuidString
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }
let sync = PhonePMVaultSync(defaults: defaults)
sync.setSupported(true, publicKey: "test-phone")
sync.setEnabled(true, publicKey: "test-phone")
precondition(!sync.isEnabled(publicKey: "other-phone"))
sync.setEnabled(false, publicKey: "test-phone")
var messages: [String] = []
sync.connect(connectionID: "test", publicKey: "test-phone") {
    messages.append($0["type"] as! String)
}
sync.handleRequest(["sha256": "not-pending"], connectionID: "test")
precondition(messages == ["vault.remove"])
precondition(!PhonePMVaultSync(defaults: defaults).isEnabled(publicKey: "test-phone"))
