#if DEBUG
import ClackTransport
import Foundation

/// Debug launch arguments for groups, search and importing (screenshots; see
/// LaunchOptions.swift for the rest). None of them changes what -debugSampleHosts shows.
///
///     -debugGroupedHosts YES      add twelve example hosts in two groups ("work",
///                                 "homelab") and two ungrouped, if the list is empty
///     -debugCollapseGroups <a,b>  hosts list: these groups collapsed (saved, as a tap would)
///     -debugHostSearch <text>     hosts list: the search field with this typed in
///     -debugImport YES|sample|preview|user|group|ignored
///                                 open Import from SSH config: empty, with the example
///                                 config pasted, or on its preview (user: a host with
///                                 no User; group: "Put them in a group" on; ignored:
///                                 the ignored options shown)
///     -debugImportUndo YES        import the example config at launch, so the hosts
///                                 list shows Undo import
///     -debugGroupName <group>     hosts list: ask for that group's new name (Rename)
extension LaunchOptions {
    private static var hostsStore: UserDefaults { .standard }

    static var groupedHosts: Bool { hostsStore.bool(forKey: "debugGroupedHosts") }
    static var collapseGroups: [String]? {
        hostsStore.string(forKey: "debugCollapseGroups").map { $0.split(separator: ",").map(String.init) }
    }
    static var hostSearch: String? { hostsStore.string(forKey: "debugHostSearch") }
    static var importConfig: String? { hostsStore.string(forKey: "debugImport") }
    static var importUndo: Bool { hostsStore.bool(forKey: "debugImportUndo") }
    static var renameGroup: String? { hostsStore.string(forKey: "debugGroupName") }
}

@MainActor
enum HostsSeeding {
    static func apply(to hosts: HostStore, activity: HostActivityStore) {
        if LaunchOptions.groupedHosts, hosts.hosts.isEmpty { seedGroups(into: hosts, activity: activity) }
        if let collapsed = LaunchOptions.collapseGroups {
            UserDefaults.standard.set(HostGroupCollapse.encode(Set(collapsed)), forKey: HostGroupCollapse.key)
        }
    }

    /// Invented names, example.net and documentation addresses (RFC 5737).
    private static func seedGroups(into hosts: HostStore, activity: HostActivityStore) {
        let bastion = HostProfile(name: "bastion", hostname: "bastion.example.net", username: "ops", auth: .password, group: "work")
        let samples = [
            HostProfile(name: "build box", hostname: "build.example.net", username: "deploy", auth: .password,
                        startupCommand: "tmux new -A -s main", carrier: .mosh),
            HostProfile(name: "scratch vm", hostname: "203.0.113.12", username: "root", auth: .password),
            bastion,
            HostProfile(name: "db", hostname: "192.0.2.40", username: "postgres", auth: .password, jumpHostID: bastion.id,
                        forwards: [PortForward(localPort: 5432, destinationHost: "localhost", destinationPort: 5432, label: "postgres")],
                        group: "work"),
            HostProfile(name: "ci runner", hostname: "ci.example.net", username: "deploy", auth: .password, carrier: .mosh, group: "work"),
            HostProfile(name: "web 1", hostname: "web1.example.net", username: "deploy", auth: .password, jumpHostID: bastion.id, group: "work"),
            HostProfile(name: "web 2", hostname: "web2.example.net", username: "deploy", auth: .password, jumpHostID: bastion.id, group: "work"),
            HostProfile(name: "nas", hostname: "nas.local", port: 2222, username: "admin", auth: .password, group: "homelab"),
            HostProfile(name: "pi", hostname: "raspberrypi.local", username: "pi", auth: .password, group: "homelab"),
            HostProfile(name: "router", hostname: "192.0.2.1", username: "root", auth: .password, group: "homelab"),
            HostProfile(name: "home assistant", hostname: "ha.local", username: "root", auth: .password, group: "homelab"),
            HostProfile(name: "media box", hostname: "198.51.100.7", username: "media", auth: .password, carrier: .mosh, group: "homelab"),
        ]
        for host in samples { try? hosts.save(host) }
        let now = Date()
        let times: [(String, TimeInterval)] = [("build box", 240), ("db", 10_800), ("nas", 93_600), ("pi", 518_400)]
        for (name, ago) in times {
            if let host = hosts.host(matching: name) { activity.markConnected(host.id, at: now.addingTimeInterval(-ago)) }
        }
    }
}
#endif
