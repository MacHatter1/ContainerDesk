import Foundation
import Testing
@testable import ContainerDeskCore

struct ResourceJSONDecoderTests {
    @Test(arguments: [ContainerSection.containers, .volumes, .networks])
    func summariesApplyTheSameCredentialKeyPolicyAsInspect(_ section: ContainerSection) throws {
        let labels = ["apiKey": "hidden-camel", "com.example.api-key": "hidden-hyphen", "privateKey": "hidden-private", "access_key": "hidden-access", "com.docker.compose.project": "storefront", "com.apple.container.plugin": "compose"]
        let data = try JSONSerialization.data(withJSONObject: [["id": "fixture", "configuration": ["name": "fixture", "labels": labels]]])
        let item = try #require(ResourceJSONDecoder.summaries(from: data, section: section).first)
        #expect(item.details.labels == ["com.docker.compose.project": "storefront", "com.apple.container.plugin": "compose"])
        let inspect = try ResourceJSONRedactor.redact(String(decoding: data, as: UTF8.self))
        #expect(!inspect.contains("hidden-"))
        #expect(inspect.contains("storefront"))
    }

    @Test func decodesPinnedMachineListResourceFields() throws {
        let json = #"[{"id":"dev","status":"running","default":true,"cpus":4,"memory":4294967296}]"#
        let machine = try #require(ResourceJSONDecoder.summaries(from: Data(json.utf8), section: .machines).first)
        #expect(machine.details.cpuCount == 4)
        #expect(machine.details.memoryBytes == 4_294_967_296)
        #expect(machine.details.isDefault == true)
    }

    @Test func decodesOnlyCuratedContainerMetadata() throws {
        let json = #"[{"id":"fixture-container-1","configuration":{"image":{"reference":"example.invalid/demo:dev"},"initProcess":{"environment":["TOKEN=fixture-only"]},"publishedPorts":[{"containerPort":3000,"hostPort":8080,"hostAddress":"127.0.0.1","proto":"tcp","count":1}],"resources":{"cpus":2,"memoryInBytes":536870912},"labels":{"project":"fixture","password":"do-not-retain"}},"status":{"state":"running"}}]"#
        let items = try ResourceJSONDecoder.summaries(from: Data(json.utf8), section: .containers)
        #expect(items == [ResourceSummary(
            id: "fixture-container-1",
            title: "fixture-container-1",
            subtitle: nil,
            state: "running",
            details: ResourceDetails(
                imageReference: "example.invalid/demo:dev",
                publishedPorts: [PublishedPort(hostAddress: "127.0.0.1", hostPort: 8080, containerPort: 3000, proto: "tcp", count: 1)],
                labels: ["project": "fixture"],
                cpuAllocation: 2,
                memoryLimitBytes: 536870912
            )
        )])
        #expect(!String(describing: items).contains("fixture-only"))
        #expect(!String(describing: items).contains("do-not-retain"))
    }

    @Test func imageSizeComesFromVerboseVariantAndParsesHostPortTag() throws {
        let json = #"[{"id":"shared-content-digest","configuration":{"name":"localhost:5000/team/demo:v2","descriptor":{"size":9}},"variants":[{"digest":"sha256:fixture-digest","platform":{"os":"linux","architecture":"arm64"},"size":2048},{"digest":"sha256:attestation","platform":{"os":"unknown","architecture":"unknown"},"size":4096}]}]"#
        let items = try ResourceJSONDecoder.summaries(from: Data(json.utf8), section: .images)
        #expect(items == [ResourceSummary(
            id: "localhost:5000/team/demo:v2",
            title: "localhost:5000/team/demo",
            details: ResourceDetails(
                imageReference: "localhost:5000/team/demo:v2",
                imageRepository: "localhost:5000/team/demo",
                imageTag: "v2",
                platform: "linux/arm64",
                sizeBytes: 2048,
                digest: "sha256:fixture-digest"
            )
        )])
    }

    @Test func imageAliasesWithSameContentDigestKeepDistinctReferenceIDs() throws {
        let json = #"[{"id":"same-digest","configuration":{"name":"docker.io/library/demo:stable"},"variants":[{"digest":"sha256:same","platform":{"os":"linux","architecture":"arm64"},"size":100}]},{"id":"same-digest","configuration":{"name":"docker.io/library/demo@sha256:same"},"variants":[{"digest":"sha256:same","platform":{"os":"linux","architecture":"arm64"},"size":100}]}]"#
        let items = try ResourceJSONDecoder.summaries(from: Data(json.utf8), section: .images)
        #expect(items.map(\.id) == ["docker.io/library/demo:stable", "docker.io/library/demo@sha256:same"])
        #expect(items.map(\.details.digest) == ["sha256:same", "sha256:same"])
    }

    @Test func digestReferenceDoesNotBecomeATag() throws {
        let json = #"[{"id":"img-digest","configuration":{"name":"localhost:5000/team/demo@sha256:fixturehash","descriptor":{"size":9}},"variants":[]}]"#
        let items = try ResourceJSONDecoder.summaries(from: Data(json.utf8), section: .images)
        #expect(items.first?.title == "localhost:5000/team/demo")
        #expect(items.first?.details.imageTag == nil)
        #expect(items.first?.details.digest == "sha256:fixturehash")
    }

    @Test func digestQualifiedImageReferenceProvidesIdentityWhenDescriptorIsAbsent() throws {
        let digest = String(repeating: "a", count: 64)
        let json = "[{\"id\":\"image\",\"configuration\":{\"name\":\"demo@sha256:\(digest)\"}}]"
        let item = try #require(ResourceJSONDecoder.summaries(from: Data(json.utf8), section: .images).first)
        #expect(item.instanceIdentity == .imageDescriptorDigest("sha256:\(digest)"))
    }

    @Test func decodesInstanceIdentityFromNativeAndCLIResourceDates() throws {
        let json = #"[{"id":"container","configuration":{"name":"web","creationDate":721692800.25},"status":{"state":"running"}},{"id":"volume","configuration":{"name":"cache","creationDate":"2023-11-14T22:13:20.250Z"}},{"id":"network","configuration":{"name":"private","creationDate":"2023-11-14T22:13:20Z"}},{"id":"machine","createdDate":"2023-11-14T22:13:20.250+00:00"}]"#
        let containers = try ResourceJSONDecoder.summaries(from: Data(json.utf8), section: .containers)
        let volumes = try ResourceJSONDecoder.summaries(from: Data(json.utf8), section: .volumes)
        let networks = try ResourceJSONDecoder.summaries(from: Data(json.utf8), section: .networks)
        let machines = try ResourceJSONDecoder.summaries(from: Data(json.utf8), section: .machines)
        let numeric = try #require(containers.first?.instanceIdentity)
        let fractionalISO = try #require(volumes.first(where: { $0.id == "volume" })?.instanceIdentity)
        let wholeSecondISO = try #require(networks.first(where: { $0.id == "network" })?.instanceIdentity)
        let machineDate = try #require(machines.last?.instanceIdentity)
        #expect(numeric.matches(fractionalISO))
        #expect(wholeSecondISO.matches(fractionalISO))
        #expect(machineDate.matches(numeric))
        let changedFraction = try #require(ResourceJSONDecoder.summaries(
            from: Data(#"[{"id":"container","configuration":{"creationDate":"2023-11-14T22:13:20.251Z"}}]"#.utf8),
            section: .containers
        ).first?.instanceIdentity)
        let stoppedState = try #require(ResourceJSONDecoder.summaries(
            from: Data(#"[{"id":"container","configuration":{"creationDate":"2023-11-14T22:13:20.250Z"},"status":{"state":"stopped"}}]"#.utf8),
            section: .containers
        ).first)
        let changedNative = try #require(ResourceJSONDecoder.summaries(
            from: Data(#"[{"id":"container","configuration":{"creationDate":721692800.251}}]"#.utf8),
            section: .containers
        ).first?.instanceIdentity)
        let wholeNative = try #require(ResourceJSONDecoder.summaries(
            from: Data(#"[{"id":"container","configuration":{"creationDate":721692800}}]"#.utf8),
            section: .containers
        ).first?.instanceIdentity)
        #expect(!numeric.matches(changedFraction))
        #expect(!numeric.matches(changedNative))
        #expect(!wholeNative.matches(changedNative))
        #expect(wholeSecondISO.matches(changedNative))
        #expect(!fractionalISO.matches(changedFraction))
        #expect(containers.first?.state == "running")
        #expect(stoppedState.state == "stopped")
        #expect(numeric.matches(try #require(stoppedState.instanceIdentity)))
    }

    @Test func missingInvalidAndSyntheticEpochDatesRemainListableWithoutIdentity() throws {
        let json = #"[{"id":"missing","configuration":{"name":"missing"}},{"id":"invalid","configuration":{"creationDate":"not-a-date"}},{"id":"epoch","configuration":{"creationDate":0}}]"#
        let items = try ResourceJSONDecoder.summaries(from: Data(json.utf8), section: .containers)
        #expect(items.count == 3)
        #expect(items.allSatisfy { $0.instanceIdentity == nil })
    }

    @Test func imageIdentityUsesIndexDigestInsteadOfUnchangedARMVariant() throws {
        let variant = String(repeating: "a", count: 64)
        let firstIndex = String(repeating: "b", count: 64)
        let secondIndex = String(repeating: "c", count: 64)
        let json = """
        [
          {"id":"one","configuration":{"name":"demo:stable","descriptor":{"digest":"sha256:\(firstIndex)"}},"variants":[{"digest":"sha256:\(variant)","platform":{"os":"linux","architecture":"arm64"}}]},
          {"id":"two","configuration":{"name":"demo:stable","descriptor":{"digest":"sha256:\(secondIndex)"}},"variants":[{"digest":"sha256:\(variant)","platform":{"os":"linux","architecture":"arm64"}}]}
        ]
        """
        let items = try ResourceJSONDecoder.summaries(from: Data(json.utf8), section: .images)
        #expect(items.map { $0.details.digest } == ["sha256:\(variant)", "sha256:\(variant)"])
        let first = try #require(items[0].instanceIdentity)
        let second = try #require(items[1].instanceIdentity)
        #expect(!first.matches(second))
    }

    @Test func rejectsInvalidOrInconsistentImageIdentityDigests() throws {
        let valid = String(repeating: "a", count: 64)
        let other = String(repeating: "b", count: 64)
        let json = """
        [
          {"id":"bad","configuration":{"name":"demo:tag","descriptor":{"digest":"sha256:short"}}},
          {"id":"conflict","configuration":{"name":"demo@sha256:\(valid)","descriptor":{"digest":"sha256:\(other)"}}},
          {"id":"valid-ref","configuration":{"name":"demo@sha256:\(valid)"}}
        ]
        """
        let items = try ResourceJSONDecoder.summaries(from: Data(json.utf8), section: .images)
        #expect(items[0].instanceIdentity == nil)
        #expect(items[1].instanceIdentity == nil)
        #expect(items[2].instanceIdentity == .imageDescriptorDigest("sha256:\(valid)"))
    }

    @Test func decodesVolumeNetworkMachineAndRegistryAllowlist() throws {
        let fixtures: [(String, ResourceSummary, ContainerSection)] = [
            (
                #"[{"id":"volume-fixture","configuration":{"name":"cache","driver":"local","sizeInBytes":42,"labels":{"service":"cache"}}}]"#,
                ResourceSummary(id: "volume-fixture", title: "cache", subtitle: "volume-fixtu", details: ResourceDetails(sizeBytes: 42, driver: "local", labels: ["service": "cache"])),
                .volumes
            ),
            (
                #"[{"id":"network-fixture","configuration":{"name":"private","plugin":"bridge","mode":"nat","options":{"internal":true},"labels":{"project":"fixture"}},"status":{"ipv4Subnet":"192.0.2.0/24"}}]"#,
                ResourceSummary(id: "network-fixture", title: "private", subtitle: "network-fixt", details: ResourceDetails(driver: "bridge", ipv4Subnet: "192.0.2.0/24", isInternal: true, labels: ["project": "fixture"])),
                .networks
            ),
            (
                #"[{"id":"machine-fixture","configuration":{"name":"dev","resources":{"cpus":4,"memoryInBytes":4294967296},"isDefault":true},"status":{"state":"running"}}]"#,
                ResourceSummary(id: "machine-fixture", title: "dev", subtitle: "machine-fixt", state: "running", details: ResourceDetails(cpuCount: 4, memoryBytes: 4294967296, isDefault: true)),
                .machines
            ),
            (
                #"[{"id":"ghcr.io","username":"fixture-user"}]"#,
                ResourceSummary(id: "ghcr.io", title: "ghcr.io", details: ResourceDetails(registryUsername: "fixture-user")),
                .registries
            ),
        ]
        for (json, expected, section) in fixtures {
            #expect(try ResourceJSONDecoder.summaries(from: Data(json.utf8), section: section) == [expected])
        }
    }

    @Test func rejectsUnexpectedJSONShapeInsteadOfShowingAnEmptyList() {
        #expect(throws: ResourceJSONDecoder.DecodeError.self) {
            try ResourceJSONDecoder.summaries(from: Data(#"{"notAResourceList":[]}"#.utf8))
        }
    }
}
