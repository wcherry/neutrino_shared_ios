import Foundation

/// How safe the connection to a server address is, and whether the user has agreed to it (#403).
///
/// Self-hosted servers may be reached over plain `http://`. File contents are end-to-end encrypted
/// either way, but the password, the session, calendars and comments are readable to anyone on the
/// route, so an address like that is used only after the user has accepted a warning.
public struct ServerConnection: Equatable, Sendable {

    public enum Safety: Equatable, Sendable {
        /// `https://`, or this very device, where nothing travels over a network.
        case secure
        /// Not encrypted, on what looks like the user's own network.
        case unencryptedNearby
        /// Not encrypted, across the internet.
        case unencrypted
    }

    /// The address as the app uses it: a bare host gets `https://`, and no trailing slash.
    public let address: String
    /// The host (and port) to show the user.
    public let name: String
    public let safety: Safety

    public init(_ typed: String) {
        address = Self.normalized(typed)
        let parts = URLComponents(string: address)
        let host = (parts?.host ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        name = host + (parts?.port.map { ":\($0)" } ?? "")
        if parts?.scheme?.lowercased() == "https" || Self.isThisDevice(host) {
            safety = .secure
        } else {
            safety = Self.isNearby(host) ? .unencryptedNearby : .unencrypted
        }
    }

    /// The server this app is set to use.
    public static var current: ServerConnection { ServerConnection(NeutrinoStorage.serverHost) }

    /// Empty stays empty, which means the app's default server.
    public static func normalized(_ typed: String) -> String {
        var address = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        while address.hasSuffix("/") { address.removeLast() }
        guard !address.isEmpty else { return "" }
        return address.contains("://") ? address : "https://" + address
    }

    // MARK: - Consent

    /// Whether the user still has to accept a warning before this address may be used.
    public var needsConsent: Bool {
        safety != .secure && NeutrinoStorage.defaults.string(forKey: Self.consentKey) != address
    }

    /// Remembers the consent for this address only: another one asks again.
    public func acceptUnencrypted() {
        NeutrinoStorage.defaults.set(address, forKey: Self.consentKey)
    }

    private static var consentKey: String { NeutrinoApp.current.unencryptedServerKey }

    // MARK: - Wording

    public var warningTitle: String {
        safety == .unencrypted ? "Your Password Could Be Stolen" : "This Connection Isn\u{2019}t Encrypted"
    }

    public var warning: String {
        switch safety {
        case .secure:
            return ""
        case .unencryptedNearby:
            return "Anyone on the same network can read what you send to \(name), including your password, "
                + "calendar and comments. The contents of your files stay encrypted. Continue only on a "
                + "network you trust."
        case .unencrypted:
            return "\(name) isn\u{2019}t on your local network, and the connection to it isn\u{2019}t encrypted. "
                + "Anyone between you and the server can read your password and take over your account. "
                + "Use an https:// address instead."
        }
    }

    // MARK: - Hosts

    private static func isThisDevice(_ host: String) -> Bool {
        host == "localhost" || host.hasSuffix(".localhost") || host == "::1" || ipv4(host)?.first == 127
    }

    private static func isNearby(_ host: String) -> Bool {
        if let ip = ipv4(host) {
            return ip[0] == 10
                || (ip[0] == 172 && (16...31).contains(ip[1]))
                || (ip[0] == 192 && ip[1] == 168)
                || (ip[0] == 169 && ip[1] == 254)
        }
        if host.contains(":") {
            // Unique local (fc00::/7) and link-local (fe80::/10) addresses.
            return host.range(of: "^(f[cd][0-9a-f]{2}|fe[89ab][0-9a-f]):", options: .regularExpression) != nil
        }
        // A name without a dot can only be answered by the local network.
        return (!host.isEmpty && !host.contains("."))
            || [".local", ".lan", ".home.arpa", ".internal"].contains { host.hasSuffix($0) }
    }

    private static func ipv4(_ host: String) -> [Int]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) ?? -1 }
        return parts.count == 4 && parts.allSatisfy { (0...255).contains($0) } ? parts : nil
    }
}
