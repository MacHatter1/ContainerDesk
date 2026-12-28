import Foundation
import Testing
@testable import ContainerDeskCore

struct ContainerPathSafetyTests {
    private func makeTemporaryDirectory() throws -> URL {
        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("ContainerPathSafetyTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @Test func privateTmpIsNotTreatedAsTheTmpSymlink() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(directory.path.hasPrefix("/private/tmp/"))
        #expect(!ContainerPathSafety.hasSymbolicLinkComponent(directory))
        #expect(!ContainerPathSafety.hasSymbolicLinkComponent(directory.appendingPathComponent("missing-child")))
        #expect(!ContainerPathSafety.hasSymbolicLinkComponent(URL(fileURLWithPath: "/private/tmp", isDirectory: true)))
        #expect(ContainerPathSafety.hasSymbolicLinkComponent(URL(fileURLWithPath: "/tmp", isDirectory: true)))
        #expect(ContainerPathSafety.hasSymbolicLinkComponent(URL(fileURLWithPath: "/tmp/\(directory.lastPathComponent)", isDirectory: true)))
    }

    @Test func symbolicLinkComponentsAreDetected() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let real = directory.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try Data("contents".utf8).write(to: real.appendingPathComponent("file"))
        let link = directory.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        #expect(ContainerPathSafety.isSymbolicLink(link))
        #expect(!ContainerPathSafety.isSymbolicLink(real))
        #expect(ContainerPathSafety.hasSymbolicLinkComponent(link))
        #expect(ContainerPathSafety.hasSymbolicLinkComponent(link.appendingPathComponent("file")))
        #expect(ContainerPathSafety.hasSymbolicLinkComponent(link.appendingPathComponent("missing")))
        #expect(!ContainerPathSafety.hasSymbolicLinkComponent(real.appendingPathComponent("file")))
    }

    @Test func parentReferencesDoNotHideAnEarlierSymbolicLink() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let real = directory.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let link = directory.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        // Walking with deletingLastPathComponent never gets past a trailing "..".
        #expect(ContainerPathSafety.hasSymbolicLinkComponent(URL(fileURLWithPath: link.path + "/..")))
        #expect(!ContainerPathSafety.hasSymbolicLinkComponent(URL(fileURLWithPath: real.path + "/..")))
    }

    @Test func containmentIncludesTheRootAndRejectsEscapes() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        #expect(ContainerPathSafety.isWithin(root, root: root))
        #expect(ContainerPathSafety.isWithin(root.appendingPathComponent("child"), root: root))
        #expect(ContainerPathSafety.isWithin(URL(fileURLWithPath: root.path + "/child/../other"), root: root))
        #expect(!ContainerPathSafety.isWithin(directory, root: root))
        #expect(!ContainerPathSafety.isWithin(URL(fileURLWithPath: root.path + "/../outside"), root: root))
        #expect(!ContainerPathSafety.isWithin(URL(fileURLWithPath: root.path + "-sibling"), root: root))
    }

    @Test func containmentDoesNotDependOnWhetherTheChildExists() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let missingChild = directory.appendingPathComponent("missing-child")
        #expect(!FileManager.default.fileExists(atPath: missingChild.path))
        #expect(ContainerPathSafety.isWithin(missingChild, root: directory))

        let alias = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent(directory.lastPathComponent, isDirectory: true)
        #expect(ContainerPathSafety.isWithin(alias.appendingPathComponent("missing-child"), root: directory))
        #expect(ContainerPathSafety.isWithin(missingChild, root: alias))
        #expect(!ContainerPathSafety.isWithin(URL(fileURLWithPath: "/private/tmp"), root: directory))
    }

    @Test func limitsPathChecksHaveOneSharedImplementation() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sources = repository.appendingPathComponent("Sources", isDirectory: true)
        let enumerator = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var definitions: [String: Int] = ["isSymbolicLink": 0, "hasSymbolicLinkComponent": 0, "isWithin": 0]
        var sharedCallers = 0
        for case let file as URL in enumerator where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            for name in definitions.keys {
                definitions[name, default: 0] += text.components(separatedBy: "func \(name)(").count - 1
            }
            if file.lastPathComponent == "ContainerLimitsService.swift" {
                #expect(!text.contains("cursor = url.standardizedFileURL"))
                sharedCallers = text.components(separatedBy: "ContainerPathSafety.").count - 1
            }
        }
        #expect(definitions == ["isSymbolicLink": 1, "hasSymbolicLinkComponent": 1, "isWithin": 1])
        #expect(sharedCallers > 0)
    }
}
