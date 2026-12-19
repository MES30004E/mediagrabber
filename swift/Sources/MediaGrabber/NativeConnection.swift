import Foundation
import MorganBackendClient

/// Non-secret per-session route. The worker owns routing and never gets a
/// credential URL or an instruction to cycle routes on failure.
struct NativeConnection: Equatable, Sendable {
    enum Mode: String, CaseIterable, Sendable {
        case direct = "Direct", system = "System / Proton VPN"
        case http = "Custom HTTP Proxy", socks = "Custom SOCKS5 Proxy", externalTor = "External Tor"
    }

    var mode = Mode.direct
    var host = ""
    var port = ""
    var torPort = "9150"

    var usesEndpoint: Bool { mode == .http || mode == .socks }
    var usesProxy: Bool { usesEndpoint || mode == .externalTor }

    var explanation: String {
        switch mode {
        case .direct: return "No app-managed proxy."
        case .system: return "Uses the current system connection. MediaGrabber does not start or verify your VPN."
        case .http: return "Uses the selected HTTP proxy. MediaGrabber does not switch to Direct on failure."
        case .socks: return "The SOCKS proxy resolves hostnames. MediaGrabber does not switch to Direct on failure."
        case .externalTor:
            return "Uses an already running Tor SOCKS listener on this Mac. Tor resolves hostnames. MediaGrabber does not start Tor, rotate circuits, or fall back to Direct."
        }
    }

    var configuration: ProxyConfiguration? {
        if mode == .externalTor {
            guard let number = Self.portNumber(torPort) else { return nil }
            return ProxyConfiguration(mode: mode.rawValue, host: "127.0.0.1", port: number)
        }
        guard usesEndpoint else { return ProxyConfiguration(mode: mode.rawValue) }
        guard !host.isEmpty, host.utf8.count <= 253,
              host.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) }),
              let number = Self.portNumber(port) else { return nil }
        return ProxyConfiguration(mode: mode.rawValue, host: host, port: number)
    }

    private static func portNumber(_ port: String) -> Int? {
        guard !port.isEmpty, port.utf8.count <= 5, port.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = Int(port), (1...65535).contains(number) else { return nil }
        return number
    }
}
