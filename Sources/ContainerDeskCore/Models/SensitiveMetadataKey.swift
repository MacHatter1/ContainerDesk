import Foundation

/// One policy for credential-shaped JSON keys and curated resource labels.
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
