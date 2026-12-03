import Foundation

public struct ContainerLogEntry: Identifiable, Equatable, Sendable {
    public let id: Int
    public let containerID: String
    /// Time received by ContainerDesk; the CLI does not provide source timestamps.
    public let receivedAt: Date
    public let message: String
    public let isStandardError: Bool
}

/// A bounded session buffer. Each source and pipe has its own partial-line assembler.
public struct ContainerLogBuffer: Sendable {
    public struct Revision: Equatable, Sendable {
        fileprivate let sessionID = UUID()
        fileprivate var mutation: UInt64 = 0
    }
    public var entries: [ContainerLogEntry] { storage[head...].map { $0! } }
    public private(set) var revision = Revision()
    public var count: Int { storage.count - head }
    private var storage: [ContainerLogEntry?] = []
    private var head = 0
    public private(set) var discardedCount = 0
    private struct Source: Hashable { let id: String; let stderr: Bool }
    private struct PipeState {
        var line = ""
        var escapes = LogEscapeFilter()
        var awaitingCredentialValue = false
        var discardingLine: Bool
    }
    private var pipes: [Source: PipeState] = [:]
    // If a pipe's state was evicted, its next chunk may begin halfway through a credential.
    private var lostPipeState = false
    private var nextID = 0
    private var byteCount = 0
    private var partialByteCount = 0
    private let maxEntries: Int
    private let maxBytes: Int
    private let maxLineBytes: Int

    public init(maxEntries: Int = 20_000, maxBytes: Int = 4_000_000) {
        self.maxEntries = max(1, maxEntries)
        self.maxBytes = max(1, maxBytes)
        self.maxLineBytes = min(16_384, max(1, maxBytes))
    }

    public mutating func append(_ chunk: String, containerID: String, stderr: Bool = false, at date: Date = .now) {
        let key = Source(id: containerID, stderr: stderr)
        var pipe = pipes.removeValue(forKey: key) ?? PipeState(discardingLine: lostPipeState)
        var lineBytes = pipe.line.utf8.count
        partialByteCount -= lineBytes
        // Iterate scalars, not Characters: a grapheme can contain unbounded combining marks.
        // After truncation, ignore the continuation: its credential key may be in the lost prefix.
        for scalar in chunk.unicodeScalars {
            guard let scalar = pipe.escapes.visible(scalar) else { continue }
            if scalar == "\n" {
                if !pipe.discardingLine { appendLine(pipe.line, awaitingValue: &pipe.awaitingCredentialValue, containerID: containerID, stderr: stderr, at: date) }
                pipe.discardingLine = false
                pipe.line = ""; lineBytes = 0
                continue
            }
            if pipe.discardingLine { continue }
            let count = scalar.utf8.count
            if lineBytes + count > maxLineBytes {
                if !pipe.line.isEmpty { appendLine(pipe.line, awaitingValue: &pipe.awaitingCredentialValue, containerID: containerID, stderr: stderr, at: date, truncated: true) }
                pipe.line = ""; lineBytes = 0
                pipe.discardingLine = true
                discardedCount += 1
                continue
            }
            pipe.line.unicodeScalars.append(scalar)
            lineBytes += count
        }
        if lostPipeState || pipe.discardingLine || pipe.awaitingCredentialValue || !pipe.line.isEmpty || !pipe.escapes.isGround {
            pipes[key] = pipe
            partialByteCount += lineBytes
        }
        trim()
    }

    public mutating func finish(containerID: String, at date: Date = .now) {
        for stderr in [false, true] {
            let source = Source(id: containerID, stderr: stderr)
            if var pipe = pipes.removeValue(forKey: source), !pipe.line.isEmpty {
                partialByteCount -= pipe.line.utf8.count
                appendLine(pipe.line, awaitingValue: &pipe.awaitingCredentialValue, containerID: containerID, stderr: stderr, at: date)
            }
        }
    }

    public mutating func finishAll(at date: Date = .now) {
        for id in Set(pipes.keys.map(\.id)).sorted() { finish(containerID: id, at: date) }
        lostPipeState = false
    }

    private mutating func appendLine(_ text: String, awaitingValue: inout Bool, containerID: String, stderr: Bool, at date: Date, truncated: Bool = false) {
        var message = SensitiveMetadataKey.redactingAssignment(in: text, awaitingValue: &awaitingValue)
        if truncated && maxLineBytes >= 3 {
            while message.utf8.count > maxLineBytes - 3 { message.unicodeScalars.removeLast() }
            message += "…"
        }
        storage.append(ContainerLogEntry(id: nextID, containerID: containerID, receivedAt: date, message: message, isStandardError: stderr))
        nextID += 1
        revision.mutation &+= 1
        byteCount += message.utf8.count
        trim()
    }

    private mutating func trim() {
        while head < storage.count && (count > maxEntries || byteCount + partialByteCount > maxBytes) {
            byteCount -= storage[head]!.message.utf8.count
            storage[head] = nil // Release discarded text immediately, even before compaction.
            head += 1
            revision.mutation &+= 1
            discardedCount += 1
        }
        if head >= 1_024 && head >= storage.count / 2 {
            storage.removeFirst(head)
            head = 0
        }
        // Pending lines from many quiet sources must also fit in the session budget.
        while pipes.count > maxEntries || partialByteCount > maxBytes {
            guard let key = pipes.keys.first, let evicted = pipes.removeValue(forKey: key) else { break }
            partialByteCount -= evicted.line.utf8.count
            lostPipeState = true
            discardedCount += 1
        }
    }

    /// Consume completed rows while retaining unfinished stdout/stderr for the next read.
    public mutating func takeText() -> String {
        guard count > 0 else { return "" }
        let text = storage[head...].map { $0!.message }.joined(separator: "\n") + "\n"
        storage.removeAll(keepingCapacity: true)
        head = 0
        byteCount = 0
        revision.mutation &+= 1
        return text
    }

    public static func sanitizedText(_ text: String) -> String {
        var buffer = ContainerLogBuffer()
        buffer.append(text, containerID: "")
        buffer.finish(containerID: "")
        var rendered = buffer.takeText()
        if text.utf8.last != UInt8(ascii: "\n") && !rendered.isEmpty { rendered.removeLast() }
        return rendered
    }

    public static func export(_ entries: [ContainerLogEntry]) -> String {
        entries.map { "\($0.receivedAt.ISO8601Format()) [\($0.containerID)]\($0.isStandardError ? " [stderr]" : "") \($0.message)" }.joined(separator: "\n") + (entries.isEmpty ? "" : "\n")
    }
}

/// Strip control strings before line assembly, including across chunks and line limits.
/// Payloads are discarded as they arrive; an unterminated OSC never grows a buffer.
private struct LogEscapeFilter: Sendable {
    private enum State: Sendable { case text, escape, intermediate, csi, string(osc: Bool), stringEscape(osc: Bool) }
    private var state = State.text
    var isGround: Bool { if case .text = state { return true }; return false }

    mutating func visible(_ scalar: UnicodeScalar) -> UnicodeScalar? {
        switch state {
        case .text:
            switch scalar.value {
            case 0x1B: state = .escape
            case 0x9B: state = .csi
            case 0x9D: state = .string(osc: true)
            case 0x90, 0x98, 0x9E, 0x9F: state = .string(osc: false)
            default:
                if scalar == "\n" || scalar == "\t" || scalar == "\u{200C}" || scalar == "\u{200D}" || !CharacterSet.controlCharacters.contains(scalar) { return scalar }
            }
        case .escape:
            switch scalar.value {
            case 0x1B: break
            case 0x5B: state = .csi
            case 0x5D: state = .string(osc: true)
            case 0x50, 0x58, 0x5E, 0x5F: state = .string(osc: false)
            case 0x20...0x2F: state = .intermediate
            default: state = .text
            }
        case .intermediate:
            if (0x30...0x7E).contains(scalar.value) { state = .text }
            else if scalar.value == 0x1B { state = .escape }
        case .csi:
            if (0x40...0x7E).contains(scalar.value) { state = .text }
            else if scalar.value == 0x1B { state = .escape }
        case .string(let osc), .stringEscape(let osc):
            let escaped: Bool
            if case .stringEscape = state { escaped = true } else { escaped = false }
            if scalar.value == 0x9C || (osc && scalar.value == 0x07) || (escaped && scalar == "\\") { state = .text }
            else if scalar.value == 0x1B { state = .stringEscape(osc: osc) }
            else { state = .string(osc: osc) }
        }
        return nil
    }
}
