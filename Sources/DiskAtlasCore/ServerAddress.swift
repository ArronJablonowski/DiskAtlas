import Foundation

public enum ServerAddress {
    /// Authentication stays in the system mount dialog rather than the URL.
    public static func parse(_ input: String) -> URL? {
        let input = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: input),
              let scheme = components.scheme?.lowercased(),
              ["smb", "afp", "nfs", "http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.port.map({ (1...65535).contains($0) }) ?? true,
              let decoded = input.removingPercentEncoding,
              !decoded.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return components.url
    }
}
