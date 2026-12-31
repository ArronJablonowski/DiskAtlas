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
              validPort(in: input),
              let decoded = input.removingPercentEncoding,
              !decoded.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return components.url
    }
    private static func validPort(in input: String) -> Bool {
        guard let separator = input.range(of: "://") else { return false }
        let authority = input[separator.upperBound...].prefix { !"/?#".contains($0) }
        let suffix: Substring
        if authority.first == "[" {
            guard let closing = authority.firstIndex(of: "]") else { return false }
            suffix = authority[authority.index(after: closing)...]
        } else {
            guard let colon = authority.firstIndex(of: ":") else { return true }
            suffix = authority[colon...]
        }
        if suffix.isEmpty { return true }
        guard suffix.first == ":" else { return false }
        let digits = suffix.dropFirst()
        guard !digits.isEmpty, digits.count <= 5,
              digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let port = Int(digits), (1...65535).contains(port) else { return false }
        return true
    }

}
