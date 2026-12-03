import ContainerDeskCore
import Testing
@testable import ContainerDeskApp

struct ListFormattingTests {
    @Test func countLabelsUseSingularForOne() {
        #expect(countLabel(0, "item") == "0 items")
        #expect(countLabel(1, "network") == "1 network")
        #expect(countLabel(2, "registry", "registries") == "2 registries")
        #expect(countLabel(1, ContainerSection.registries.singularNoun, "registries") == "1 registry")
    }

    @Test func dockerCPUExplainsTheDenominatorForSightedAndVoiceOverUsers() {
        let engine = DockerCPUDisplay(percent: 100, engineCPUs: 8)
        #expect(engine.value == "12.5% engine")
        #expect(engine.description == "12.5% of Docker engine capacity (8 CPUs), 100.0% of one core")
        #expect(engine.engineFraction == 0.125)
        let raw = DockerCPUDisplay(percent: 225, engineCPUs: nil)
        #expect(raw.value == "225.0% 1-core" && raw.engineFraction == nil)
        #expect(raw.description == "225.0% of one CPU core")
    }

    @Test func dockerPortsMatchAppleRowFormat() {
        #expect(ContainerListFormat.dockerPorts("0.0.0.0:8080->80/tcp, [::]:8080->80/tcp") == "8080→80")
        #expect(ContainerListFormat.dockerPorts(":::5432->5432/tcp") == "5432→5432")
        #expect(ContainerListFormat.dockerPorts("127.0.0.1:8787->8787/tcp") == "127.0.0.1:8787→8787")
        #expect(ContainerListFormat.dockerPorts("0.0.0.0:53->53/udp") == "53→53/udp")
        #expect(ContainerListFormat.dockerPorts("3306/tcp, 33060/tcp") == "3306/tcp, 33060/tcp")
        #expect(ContainerListFormat.dockerPorts("") == "")
    }

    @Test func imageReferencesAreShortenedWithoutLosingIdentity() {
        #expect(ContainerListFormat.image("docker.io/library/mysql:8.4") == "mysql:8.4")
        #expect(ContainerListFormat.image("sha256:e7abadc479c9ac78ffffffffffff") == "sha256:e7abadc479c9")
        #expect(ContainerListFormat.image("mysql@sha256:7dcddc01f13b0000aaaa") == "mysql@7dcddc01f13b")
        #expect(ContainerListFormat.image("laagent:local") == "laagent:local")
    }

    @Test func everySectionHasOneDistinctSymbol() {
        let symbols = ContainerSection.allCases.map(\.symbol)
        #expect(Set(symbols).count == symbols.count)
    }
}
