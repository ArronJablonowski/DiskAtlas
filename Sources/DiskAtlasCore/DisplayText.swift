import Foundation

public extension String {
    /// One literal argument for POSIX-compatible shells, including embedded quotes.
    var shellQuotedPath: String {
        "'" + replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    var containsHiddenControls: Bool {
        unicodeScalars.contains {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: true
            default: false
            }
        }
    }

    /// For UI labels only. File operations always retain the original name.
    var safeDisplay: String {
        var result = ""
        for scalar in unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator, .format:
                result += String(format: "\\u{%04X}", scalar.value)
            default:
                if scalar == "\\" { result += "\\" }
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}
