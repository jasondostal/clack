#if DEBUG
import ClackTransport
import Foundation

/// Debug launch arguments for agent forwarding (screenshots and the real-server proof;
/// see LaunchOptions.swift for the rest):
///
///     -debugSeedAgent <host>[,allow]   turn on Forward agent for that saved host (asking
///                                      before each use, or allowing while connected)
///     -debugAgentDemo YES|ask          demo sessions forward an agent (the menu glyph);
///                                      `ask`: with the Allow card up
///     -debugAgentKeyPicker YES         host editor: open the Keys offered panel
///     -debugAgentAnswer allow|session|deny
///     -debugAgentAnswerAfter <s>       answer each Allow card by itself after s seconds
///                                      (default 4), so a scripted run can go on past it
///
/// With -debugEditorScroll agent the host editor scrolls to the row.
enum AgentLaunchOptions {
    static var seedAgent: String? { UserDefaults.standard.string(forKey: "debugSeedAgent") }
    static var demo: String? { UserDefaults.standard.string(forKey: "debugAgentDemo") }
    static var openKeyPicker: Bool { UserDefaults.standard.bool(forKey: "debugAgentKeyPicker") }
    static var answer: AgentAnswer? {
        switch UserDefaults.standard.string(forKey: "debugAgentAnswer") {
        case "allow": return .allow
        case "session": return .allowForSession
        case "deny": return .deny
        default: return nil
        }
    }
    static var answerAfter: TimeInterval {
        let value = UserDefaults.standard.double(forKey: "debugAgentAnswerAfter")
        return value > 0 ? value : 4
    }

    /// -debugSeedAgent, after -debugSeedHost saved the host.
    @MainActor
    static func seed(_ hosts: HostStore) {
        guard let spec = seedAgent else { return }
        let parts = spec.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
        guard let name = parts.first, var host = hosts.host(matching: name) else {
            NSLog("Clack: -debugSeedAgent wants the name of a saved host")
            return
        }
        host.agentForwarding.isEnabled = true
        host.agentForwarding.confirmation = parts.count > 1 && parts[1] == "allow" ? .allowWhileConnected : .ask
        try? hosts.save(host)
    }

    /// -debugAgentDemo on a demo session; -debugAgentAnswer on every session.
    @MainActor
    static func applyDemo(to agent: AgentSession, target: SessionTarget) {
        if let answer {
            let delay = answerAfter
            let prompts = agent.$prompt.values
            Task { @MainActor [weak agent] in
                for await prompt in prompts where prompt != nil {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    guard let agent else { return }
                    if agent.prompt?.id == prompt?.id { agent.answer(answer) }
                }
            }
        }
        guard let demo, LaunchOptions.demoHosts || target == .demo else { return }
        agent.showDemo(hostName: target.title, keyName: "laptop ed25519", question: demo == "ask")
    }
}
#endif
