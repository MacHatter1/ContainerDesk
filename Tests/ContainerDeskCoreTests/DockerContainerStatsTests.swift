import Foundation
import Testing
@testable import ContainerDeskCore

struct DockerContainerStatsTests {
    private let idA = String(repeating: "a", count: 64)
    private let idB = String(repeating: "b", count: 64)

    @Test func decodesDockerStatsLines() {
        // Shapes taken from a live `docker container stats --no-stream --format` run.
        let output = """
        {"id":"\(idA)","cpu":"0.45%","memory":"463.8MiB / 1GiB"}
        {"id":"\(idB)","cpu":"152.30%","memory":"1.606GiB / 8GiB"}
        """
        let stats = DockerContainerStats.decodeList(output)
        #expect(stats[idA] == DockerContainerStats(id: idA, cpuPercent: 0.45, memoryUsageBytes: 486_329_549, memoryLimitBytes: 1_073_741_824))
        #expect(stats[idB]?.cpuPercent == 152.30)
        #expect(stats[idB]?.memoryLimitBytes == Int64(8) * 1_073_741_824, "\(String(describing: stats[idB]))")
    }

    @Test func skipsMalformedLinesAndUnsampledValues() {
        let output = """
        {"id":"\(idA)","cpu":"--","memory":"-- / --"}
        not json
        {"id":"short","cpu":"1%","memory":"1MiB / 2MiB"}
        """
        let stats = DockerContainerStats.decodeList(output)
        #expect(stats.count == 1)
        #expect(stats[idA]?.cpuPercent == nil)
        #expect(stats[idA]?.memoryUsageBytes == nil)
    }

    @Test func parsesDockerSizeUnits() {
        #expect(DockerContainerStats.bytes("0B") == 0)
        #expect(DockerContainerStats.bytes("512kB") == 512_000)
        #expect(DockerContainerStats.bytes("94.8MiB") == 99_405_005)
        #expect(DockerContainerStats.bytes("2GB") == 2_000_000_000)
        #expect(DockerContainerStats.bytes("1.5 GiB") == nil)
        #expect(DockerContainerStats.bytes("lots") == nil)
        #expect(DockerContainerStats.percent("12.5%") == 12.5)
        #expect(DockerContainerStats.percent("-1%") == nil)
    }

    @Test func statsRequestStaysOnTheInventoryEndpointAndTreatsIDsAsOperands() {
        let request = DockerEndpoint.context("desktop-linux").statsRequest(ids: [idA])
        #expect(request.arguments.prefix(5) == ["--context", "desktop-linux", "container", "stats", "--no-stream"])
        #expect(Array(request.arguments.suffix(2)) == ["--", idA])
        #expect(request.suppressOutputEvents)
        #expect(DockerEndpoint.environmentHost.engineCPUCountRequest.arguments == ["info", "--format", "{{.NCPU}}"])
    }
}
