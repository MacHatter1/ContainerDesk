import Foundation

/// One policy for credential-shaped JSON keys, curated resource labels, and captured output.
enum SensitiveMetadataKey {
    private static let fragments = ["password", "passwd", "passphrase", "token", "secret", "authorization", "credential", "privatekey", "accesskey", "apikey", "sessioncookie"]

    static func normalized(_ key: String) -> String { key.lowercased().filter(\.isLetter) }

    static func containsCredential(_ key: String) -> Bool {
        let words = key.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        if words.contains(where: { ["pass", "pwd", "auth"].contains(String($0)) }) { return true }
        let key = normalized(key)
        return fragments.contains { key.contains($0) }
    }

    private static let assignment = try! NSRegularExpression(
        pattern: #"(?:"([^"\n=:]++)"|'([^'\n=:]++)'|(?<![\w.-])([\w.-]++))[ \t]*[=:]"#
    )
    /// CLI/runtime assignment form used by command output and Inspect JSON strings.
    private static let credentialAssignment = try! NSRegularExpression(
        pattern: #"([A-Za-z0-9_.-]+)(\s*=\s*)([^,;\r\n}]+)"#
    )
    /// Quoted JSON field form used by command output sanitizing.
    private static let credentialJSONField = try! NSRegularExpression(
        pattern: #""([^"]+)"(\s*:\s*")([^"]*)(")"#
    )

    /// Masks `KEY=value` assignments whose key matches `containsCredential`.
    /// Values stop at comma, semicolon, newline, or `}`, matching previous output sanitizing.
    static func redactingCredentialAssignments(in source: String) -> String {
        replacingCredentialMatches(in: source, regex: credentialAssignment, keyGroup: 1) { match, text in
            text.substring(with: match.range(at: 1))
                + text.substring(with: match.range(at: 2))
                + "••••"
        }
    }

    /// Masks credential-shaped assignments and quoted JSON fields in captured command text.
    static func redactingCredentialOutput(in source: String) -> String {
        let assignments = redactingCredentialAssignments(in: source)
        return replacingCredentialMatches(in: assignments, regex: credentialJSONField, keyGroup: 1) { match, text in
            "\"" + text.substring(with: match.range(at: 1)) + "\""
                + text.substring(with: match.range(at: 2))
                + "••••"
                + text.substring(with: match.range(at: 4))
        }
    }

    private static func replacingCredentialMatches(
        in source: String,
        regex: NSRegularExpression,
        keyGroup: Int,
        replacement: (NSTextCheckingResult, NSString) -> String
    ) -> String {
        let text = source as NSString
        let matches = regex.matches(in: source, range: NSRange(location: 0, length: text.length))
        guard !matches.isEmpty else { return source }
        let output = NSMutableString(string: source)
        for match in matches.reversed() {
            guard containsCredential(text.substring(with: match.range(at: keyGroup))) else { continue }
            output.replaceCharacters(in: match.range, with: replacement(match, text))
        }
        return output as String
    }

    static func redactingAssignment(in line: String, awaitingValue: inout Bool) -> String {
        if awaitingValue {
            if line.allSatisfy(\.isWhitespace) { return line }
            awaitingValue = false
            return "••••"
        }
        guard line.utf8.contains(UInt8(ascii: "=")) || line.utf8.contains(UInt8(ascii: ":")) else { return line }
        let source = line as NSString
        var redacted: String?
        var missingValue = false
        assignment.enumerateMatches(in: line, range: NSRange(line.startIndex..., in: line)) { match, _, stop in
            guard let match else { return }
            for group in 1..<match.numberOfRanges {
                let range = match.range(at: group)
                guard range.location != NSNotFound, containsCredential(source.substring(with: range)) else { continue }
                // A runtime-provided value can contain spaces, quotes, commas and further assignments.
                let valueStart = NSMaxRange(match.range)
                redacted = source.substring(to: valueStart) + "••••"
                missingValue = source.substring(from: valueStart).allSatisfy(\.isWhitespace)
                stop.pointee = true
                break
            }
        }
        awaitingValue = missingValue
        return redacted ?? line
    }
}
