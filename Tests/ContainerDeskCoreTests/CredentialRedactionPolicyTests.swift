import Foundation
import Testing
@testable import ContainerDeskCore

struct CredentialRedactionPolicyTests {
    @Test(arguments: [
        "Error: passphrase=hidden-passphrase",
        "Error: DB_PASS=hidden-db-pass",
        "service status: passphrase=hidden-passphrase",
        "service status: DB_PASS=hidden-db-pass",
        "mlx download: passphrase=hidden-passphrase",
        "mlx download: DB_PASS=hidden-db-pass",
    ])
    func sanitizeOutputMasksSharedPolicyAssignments(_ sample: String) {
        let output = CommandRequest(arguments: ["run"]).sanitizeOutput(sample)
        #expect(!output.contains("hidden-"))
        #expect(output.contains("••••"))
    }

    @Test func sanitizeOutputKeepsUnrelatedTextAroundMaskedAssignments() {
        let output = CommandRequest(arguments: ["run"]).sanitizeOutput(
            "Error: passphrase=hidden-passphrase; MODE=test\n{\"DB_PASS\":\"hidden-db-pass\"}"
        )
        #expect(!output.contains("hidden-passphrase"))
        #expect(!output.contains("hidden-db-pass"))
        #expect(output.contains("passphrase=••••"))
        #expect(output.contains("MODE=test"))
        #expect(output.contains(#""DB_PASS":"••••""#))
    }

    @Test func inspectJSONTextMasksSharedPolicyAssignments() throws {
        let json = #"{"note":"passphrase=hidden-passphrase","detail":"DB_PASS=hidden-db-pass","mode":"MODE=test"}"#
        let redacted = try ResourceJSONRedactor.redact(json)
        #expect(!redacted.contains("hidden-passphrase"))
        #expect(!redacted.contains("hidden-db-pass"))
        #expect(redacted.contains("passphrase=••••"))
        #expect(redacted.contains("DB_PASS=••••"))
        #expect(redacted.contains("MODE=test"))
    }

    @Test func redactionSitesShareSensitiveMetadataKeyPolicy() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let commandRequest = try String(
            contentsOf: root.appendingPathComponent("Sources/ContainerDeskCore/CLI/CommandRequest.swift"),
            encoding: .utf8
        )
        let reader = try String(
            contentsOf: root.appendingPathComponent("Sources/ContainerDeskCore/CLI/ContainerResourceReader.swift"),
            encoding: .utf8
        )
        #expect(commandRequest.contains("SensitiveMetadataKey.redactingCredentialOutput"))
        #expect(reader.contains("SensitiveMetadataKey.redactingCredentialAssignments"))
        let driftedPattern = "password|passwd|token|secret|authorization"
        #expect(!commandRequest.contains(driftedPattern))
        #expect(!reader.contains(driftedPattern))
    }
}
