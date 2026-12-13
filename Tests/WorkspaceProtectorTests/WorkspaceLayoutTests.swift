import Foundation
import Testing
@testable import WorkspaceProtector

struct Fixture {
    let root: URL

    static func withDirectory(_ body: (Fixture) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Workspace \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(Fixture(root: directory.canonical))
    }

    func write(_ path: String, _ text: String) throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    func read(_ children: String) throws -> WorkspaceLayout {
        try write("Group/Sample.xcworkspace/contents.xcworkspacedata", "<Workspace>\(children)</Workspace>")
        let layout = try WorkspaceLayout.read(root: root, workspace: "Group/Sample.xcworkspace", additionalInputs: [])
        return layout
    }
}

struct WorkspaceLayoutTests {
    static let example = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Examples/Workspace")

    @Test func classicProjectMembership() throws {
        let layout = try WorkspaceLayout.read(root: Self.example, workspace: "Demo.xcworkspace", additionalInputs: [])
        #expect(layout.sources.projects.count == 2)
        #expect(layout.sources.inputs.count == 8)
        #expect(!layout.sources.inputs.contains("release.json"))
        let reader = try #require(layout.nativeTargets.first { $0.name == "Reader" })
        #expect(reader.linkedProducts == ["CoreKit.framework", "LayerKit.framework"])
        #expect(reader.includes("Client/main.swift"))
        #expect(!reader.includes("Client/Checks.swift"))
        let shared = layout.nativeTargets.filter { $0.includes("Libraries/Shared.swift") }
        #expect(shared.count == 2)
    }

    @Test func nestedAndContainerLocations() throws {
        try Fixture.withDirectory { fixture in
            try fixture.write("Shared Files/a.swift", "")
            try fixture.write("Group/b.swift", "")
            let layout = try fixture.read("""
                <Group location="group:../Shared Files">
                    <FileRef location="group:a.swift"/>
                    <FileRef location="container:b.swift"/>
                </Group>
                """)
            #expect(layout.sources.inputs == ["Group/Sample.xcworkspace", "Shared Files/a.swift", "Group/b.swift"])
        }
    }

    @Test(arguments: ["absolute:/no", "group:../../escape", "group:../.release-keys/key", "group:missing.swift"])
    func unsafeOrMissingReference(_ location: String) throws {
        try Fixture.withDirectory { fixture in
            try fixture.write(".release-keys/key", "")
            #expect(throws: Failure.self) { try fixture.read("<FileRef location=\"\(location)\"/>") }
        }
    }

    @Test func aliasInsideCheckoutIsRejected() throws {
        try Fixture.withDirectory { fixture in
            try fixture.write("real.swift", "")
            try FileManager.default.createSymbolicLink(atPath: fixture.root.appendingPathComponent("alias.swift").path,
                                                       withDestinationPath: "real.swift")
            #expect(throws: Failure.self) { try fixture.read(#"<FileRef location="group:../alias.swift"/>"#) }
        }
    }

    @Test func recursivePackagesAndCustomPaths() throws {
        try Fixture.withDirectory { fixture in
            try fixture.write("A/Package.swift", """
                // swift-tools-version: 6.0
                import PackageDescription
                let package = Package(name: "A", dependencies: [.package(path: "../B")], targets: [
                    .executableTarget(name: "My-Tool", dependencies: ["B"], path: "Custom Folder")
                ])
                """)
            try fixture.write("A/Custom Folder/main.swift", "print(42)")
            try fixture.write("B/Package.swift", """
                // swift-tools-version: 6.0
                import PackageDescription
                let package = Package(name: "B", products: [.library(name:"B", targets:["B"])], targets: [.target(name:"B")])
                """)
            try fixture.write("B/Sources/B/lib.swift", "public let value = 1")
            let layout = try fixture.read(#"<FileRef location="container:../A"/>"#)
            #expect(layout.packages.map(\.manifest) == ["A/Package.swift", "B/Package.swift"])
            #expect(layout.packages.flatMap(\.manifestFiles) == ["A/Package.swift", "B/Package.swift"])
            #expect(layout.packages.first?.targets.first?.c99name == "My_Tool")
            #expect(layout.sources.inputs.contains("A/Custom Folder"))
            #expect(layout.sources.inputs.contains("B/Sources/B"))
            #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("A/.build").path))
        }
    }
}
