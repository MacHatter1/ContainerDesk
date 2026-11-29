import Foundation
import CoreFoundation

/// Extracts a deliberately small, non-sensitive summary from CLI JSON. Never returns or stores raw payloads.
public enum ResourceJSONDecoder {
    public enum DecodeError: Error, LocalizedError {
        case unexpectedShape
        public var errorDescription: String? { "The container CLI returned an unexpected JSON shape." }
    }

    public static func summaries(from data: Data, section: ContainerSection? = nil) throws -> [ResourceSummary] {
        let root = try JSONSerialization.jsonObject(with: data)
        let candidates: [[String: Any]]
        if let array = root as? [[String: Any]] { candidates = array }
        else if let dict = root as? [String: Any], let array = ["items", "containers", "images", "networks", "volumes", "machines", "results"].lazy.compactMap({ dict[$0] as? [[String: Any]] }).first { candidates = array }
        else { throw DecodeError.unexpectedShape }
        var summaries: [ResourceSummary] = []
        for object in candidates {
            guard let id = firstString(in: object, keys: ["id", "ID", "name", "Name", "cluster", "clusterName"]) ?? nestedString(in: object, paths: [["configuration", "id"], ["configuration", "name"], ["configuration", "reference"], ["configuration", "clusterName"]]) else { throw DecodeError.unexpectedShape }
            let config = object["configuration"] as? [String: Any] ?? [:]
            let displayName = firstString(in: object, keys: ["name", "Name", "reference", "clusterName"]) ?? nestedString(in: object, paths: [["configuration", "name"], ["configuration", "reference"], ["configuration", "clusterName"], ["configuration", "id"]])
            let image = nestedString(in: object, paths: [["configuration", "image", "reference"]]) ?? firstString(in: object, keys: ["image", "imageName"])
            let title: String
            let subtitle: String?
            let details: ResourceDetails
            var instanceIdentity: ResourceInstanceIdentity?
            var summaryID = id
            switch section {
            case .containers:
                title = displayName ?? id
                subtitle = displayName == nil ? nil : shortID(id, excluding: displayName)
                let resources = config["resources"] as? [String: Any] ?? [:]
                details = ResourceDetails(
                    imageReference: image,
                    publishedPorts: try ports(config["publishedPorts"]),
                    labels: safeLabels(config["labels"]),
                    cpuAllocation: int(resources["cpus"]),
                    memoryLimitBytes: int64(resources["memoryInBytes"])
                )
                instanceIdentity = creationIdentity(config["creationDate"])
            case .images:
                let reference = nestedString(in: object, paths: [["configuration", "name"]]) ?? displayName ?? id
                let (repository, tag, referenceDigest) = splitImageReference(reference)
                summaryID = reference
                title = repository
                subtitle = nestedString(in: object, paths: [["configuration", "creationDate"]])
                let variants = try imageVariants(config: config, object: object)
                details = ResourceDetails(
                    imageReference: reference,
                    imageRepository: repository,
                    imageTag: tag,
                    platform: variants.platform,
                    sizeBytes: variants.sizeBytes,
                    digest: variants.digest ?? referenceDigest
                )
                instanceIdentity = imageIdentity(descriptor: config["descriptor"], referenceDigest: referenceDigest)
            case .volumes:
                title = displayName ?? id
                subtitle = displayName == nil ? nil : shortID(id, excluding: displayName)
                details = ResourceDetails(
                    sizeBytes: nestedInt64(in: object, paths: [["configuration", "sizeInBytes"]]),
                    driver: nestedString(in: object, paths: [["configuration", "driver"]]),
                    labels: safeLabels(config["labels"])
                )
                instanceIdentity = creationIdentity(config["creationDate"])
            case .networks:
                title = displayName ?? id
                subtitle = displayName == nil ? nil : shortID(id, excluding: displayName)
                let options = config["options"] as? [String: Any] ?? [:]
                details = ResourceDetails(
                    driver: nestedString(in: object, paths: [["configuration", "plugin"]]),
                    ipv4Subnet: nestedString(in: object, paths: [["status", "ipv4Subnet"]]),
                    isInternal: bool(options["internal"]) ?? bool(config["internal"]),
                    labels: safeLabels(config["labels"])
                )
                instanceIdentity = creationIdentity(config["creationDate"])
            case .machines:
                title = displayName ?? id
                subtitle = displayName == nil ? nil : shortID(id, excluding: displayName)
                let resources = config["resources"] as? [String: Any] ?? [:]
                details = ResourceDetails(
                    cpuCount: int(object["cpus"]) ?? int(resources["cpus"]) ?? int(config["cpus"]),
                    memoryBytes: int64(object["memory"]) ?? int64(resources["memoryInBytes"]) ?? int64(config["memoryInBytes"]),
                    isDefault: bool(object["isDefault"]) ?? bool(object["default"]) ?? bool(config["isDefault"])
                )
                instanceIdentity = creationIdentity(object["createdDate"])
            case .registries:
                title = displayName ?? id
                subtitle = nil
                details = ResourceDetails(registryUsername: firstString(in: object, keys: ["username", "user"]) ?? nestedString(in: object, paths: [["configuration", "username"], ["configuration", "user"]]))
            default:
                title = displayName ?? image ?? id
                subtitle = nil
                details = .init()
            }
            let state = firstString(in: object, keys: ["state", "State", "status", "Status"]) ?? nestedString(in: object, paths: [["status", "state"], ["status", "status"], ["state", "status"]])
            summaries.append(ResourceSummary(id: summaryID, title: title, subtitle: subtitle, state: state, details: details, instanceIdentity: instanceIdentity))
        }
        return summaries
    }

    private static func shortID(_ id: String, excluding displayName: String?) -> String? {
        guard id != displayName, id.count > 12 else { return nil }
        return String(id.prefix(12))
    }

    private static func splitImageReference(_ reference: String) -> (repository: String, tag: String?, digest: String?) {
        if let separator = reference.lastIndex(of: "@") {
            return (String(reference[..<separator]), nil, String(reference[reference.index(after: separator)...]))
        }
        guard let colon = reference.lastIndex(of: ":"),
              !reference[colon...].contains("/") else { return (reference, nil, nil) }
        return (String(reference[..<colon]), String(reference[reference.index(after: colon)...]), nil)
    }

    private static func imageIdentity(descriptor: Any?, referenceDigest: String?) -> ResourceInstanceIdentity? {
        let descriptorObject = descriptor as? [String: Any]
        let descriptorValue = descriptorObject?["digest"] as? String
        let descriptorDigest = descriptorValue.flatMap(validatedDigest)
        let reference = referenceDigest.flatMap(validatedDigest)
        if descriptor != nil, descriptorValue == nil { return nil }
        if descriptorValue != nil, descriptorDigest == nil { return nil }
        if referenceDigest != nil, reference == nil { return nil }
        if let descriptorDigest, let reference, descriptorDigest != reference { return nil }
        guard let digest = descriptorDigest ?? reference else { return nil }
        return .imageDescriptorDigest(digest)
    }

    private static func validatedDigest(_ value: String) -> String? {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let algorithm = String(parts[0]).lowercased()
        let encoded = String(parts[1]).lowercased()
        let expectedLength: Int
        switch algorithm {
        case "sha256": expectedLength = 64
        case "sha384": expectedLength = 96
        case "sha512": expectedLength = 128
        default: return nil
        }
        guard encoded.count == expectedLength, encoded.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return "\(algorithm):\(encoded)"
    }

    private static func creationIdentity(_ value: Any?) -> ResourceInstanceIdentity? {
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            let referenceSeconds = number.doubleValue
            let wholeReferenceSeconds = floor(referenceSeconds)
            guard referenceSeconds.isFinite else { return nil }
            // JSONEncoder writes a round-trippable number and drops unnecessary trailing
            // zeros. A shorter spelling does not mean the native timestamp was rounded.
            let text = number.stringValue
            let decimalNanos = referenceSeconds >= 0 && !text.lowercased().contains("e")
                ? fractionalNanoseconds(in: text) : nil
            let nanos = decimalNanos ?? Int32(((referenceSeconds - wholeReferenceSeconds) * 1_000_000_000).rounded())
            return makeCreationIdentity(unixSeconds: wholeReferenceSeconds + 978_307_200,
                                        fractionalDigits: 9, fractionalNanoseconds: nanos)
        }
        guard let text = value as? String else { return nil }
        let fractional = text.contains(".")
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = fractional ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
        guard let date = formatter.date(from: text) else { return nil }
        let digits = fractional ? fractionalDigits(in: text) : 0
        return makeCreationIdentity(unixSeconds: date.timeIntervalSince1970, fractionalDigits: digits, fractionalNanoseconds: fractional ? fractionalNanoseconds(in: text) : nil)
    }

    private static func makeCreationIdentity(unixSeconds: Double, fractionalDigits: Int, fractionalNanoseconds: Int32? = nil) -> ResourceInstanceIdentity? {
        guard unixSeconds.isFinite, abs(unixSeconds) < Double(Int64.max / 2) else { return nil }
        let seconds = floor(unixSeconds)
        guard seconds != 0, seconds != 978_307_200 else { return nil }
        let nanoseconds = fractionalNanoseconds ?? Int32(((unixSeconds - seconds) * 1_000_000_000).rounded())
        let normalizedSeconds = nanoseconds == 1_000_000_000 ? Int64(seconds) + 1 : Int64(seconds)
        let normalizedNanos = nanoseconds == 1_000_000_000 ? 0 : nanoseconds
        return .creationTime(seconds: normalizedSeconds, nanoseconds: normalizedNanos, fractionalDigits: min(max(fractionalDigits, 0), 9))
    }

    private static func fractionalDigits(in number: String) -> Int {
        guard let dot = number.firstIndex(of: ".") else { return 0 }
        let suffix = number[number.index(after: dot)...]
        let digits = suffix.prefix { $0.isNumber }.count
        return min(digits, 9)
    }

    private static func fractionalNanoseconds(in value: String) -> Int32? {
        guard let dot = value.firstIndex(of: ".") else { return 0 }
        let digits = value[value.index(after: dot)...].prefix { $0.isNumber }
        guard !digits.isEmpty else { return nil }
        let nanos = String(digits.prefix(9)).padding(toLength: 9, withPad: "0", startingAt: 0)
        return Int32(nanos)
    }

    private static func imageVariants(config: [String: Any], object: [String: Any]) throws -> (platform: String?, sizeBytes: Int64?, digest: String?) {
        let variantValues = (object["variants"] as? [Any]) ?? (config["variants"] as? [Any]) ?? []
        guard !variantValues.isEmpty else {
            return (nestedString(in: object, paths: [["configuration", "descriptor", "platform"]]), nil, nil)
        }
        let variants = try variantValues.map { value -> [String: Any] in
            guard let variant = value as? [String: Any] else { throw DecodeError.unexpectedShape }
            return variant
        }
        let concrete = variants.filter { parsedPlatform($0["platform"]).name != nil }
        let selected = concrete.first { parsedPlatform($0["platform"]).architecture == "arm64" }
            ?? (concrete.count == 1 ? concrete.first : nil)
        return (
            selected.flatMap { parsedPlatform($0["platform"]).name },
            selected.flatMap { int64($0["size"]) },
            selected.flatMap { firstString(in: $0, keys: ["digest"]) }
        )
    }

    private static func parsedPlatform(_ value: Any?) -> (name: String?, architecture: String?) {
        if let text = value as? String {
            let parts = text.split(separator: "/").map(String.init)
            guard parts.count >= 2, !parts.contains(where: { $0.localizedCaseInsensitiveCompare("unknown") == .orderedSame }) else { return (nil, nil) }
            return (text, parts[1])
        }
        guard let value = value as? [String: Any],
              let os = firstString(in: value, keys: ["os"]),
              let architecture = firstString(in: value, keys: ["architecture", "arch"]),
              os.localizedCaseInsensitiveCompare("unknown") != .orderedSame,
              architecture.localizedCaseInsensitiveCompare("unknown") != .orderedSame else { return (nil, nil) }
        let variant = firstString(in: value, keys: ["variant"])
        return ([os, architecture, variant].compactMap { $0 }.joined(separator: "/"), architecture)
    }

    private static func ports(_ value: Any?) throws -> [PublishedPort] {
        guard let value else { return [] }
        guard let array = value as? [Any] else { throw DecodeError.unexpectedShape }
        return try array.map { item in
            guard let entry = item as? [String: Any], let containerPort = int(entry["containerPort"]) else { throw DecodeError.unexpectedShape }
            return PublishedPort(
                hostAddress: firstString(in: entry, keys: ["hostAddress"]),
                hostPort: int(entry["hostPort"]),
                containerPort: containerPort,
                proto: firstString(in: entry, keys: ["proto"]),
                count: int(entry["count"])
            )
        }
    }

    private static func safeLabels(_ value: Any?) -> [String: String] {
        guard let labels = value as? [String: Any] else { return [:] }
        return labels.reduce(into: [:]) { result, pair in
            guard !SensitiveMetadataKey.containsCredential(pair.key), let labelValue = pair.value as? String else { return }
            let sanitized = CommandRequest(arguments: []).sanitizeOutput(labelValue)
            if !sanitized.isEmpty { result[pair.key] = sanitized }
        }
    }

    private static func firstString(in object: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let string = object[key] as? String, !string.isEmpty { return string }
            if let number = object[key] as? NSNumber { return number.stringValue }
        }
        return nil
    }

    private static func nestedString(in object: [String: Any], paths: [[String]]) -> String? {
        for path in paths {
            var value: Any? = object
            for key in path { value = (value as? [String: Any])?[key] }
            if let string = value as? String, !string.isEmpty { return string }
            if let number = value as? NSNumber { return number.stringValue }
        }
        return nil
    }

    private static func nestedInt64(in object: [String: Any], paths: [[String]]) -> Int64? {
        for path in paths {
            var value: Any? = object
            for key in path { value = (value as? [String: Any])?[key] }
            if let parsed = int64(value) { return parsed }
        }
        return nil
    }

    private static func int(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.intValue
    }

    private static func int64(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.int64Value
    }

    private static func bool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
}
