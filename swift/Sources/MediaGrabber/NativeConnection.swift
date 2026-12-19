import Foundation
import MorganBackendClient

/// Non-secret per-session route. The worker owns routing and never gets a
/// credential URL or an instruction to cycle routes on failure.
struct NativeConnection: Equatable, Sendable {
    enum Mode: String, CaseIterable, Sendable {
        case direct = "Direct", system = "System / Proton VPN"
        case http = "Custom HTTP Proxy", socks = "Custom SOCKS5 Proxy"
    }

    var mode = Mode.direct
    var host = ""
    var port = ""

    var usesEndpoint: Bool { mode == .http || mode == .socks }

    var configuration: ProxyConfiguration? {
        guard usesEndpoint else { return ProxyConfiguration(mode: mode.rawValue) }
        guard !host.isEmpty, host.utf8.count <= 253, !port.isEmpty, port.utf8.count <= 5,
              host.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) }),
              port.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = Int(port), (1...65535).contains(number) else { return nil }
        return ProxyConfiguration(mode: mode.rawValue, host: host, port: number)
    }
}
