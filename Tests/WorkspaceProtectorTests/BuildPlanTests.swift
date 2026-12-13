import Foundation
import Testing
@testable import WorkspaceProtector

struct BuildPlanTests {
    private func target(_ name: String, platform: String? = "iOS", dependencies: [String] = [],
                        role: DiscoveredTarget.Role = .protected, products: [String]? = nil,
                        sources: [String] = ["Shared.swift"], scheme: String? = nil) -> DiscoveredTarget {
        let container = platform == nil ? "Package.swift" : "Demo.xcodeproj"
        let target = DiscoveredTarget(container: container, name: name, kind: "fixture", module: name,
                                      platform: platform, role: role, sources: sources, dependencies: dependencies,
                                      externalProducts: [], products: products ?? ["Release/" + name], scheme: scheme)
        return target
    }

    private func plan(_ targets: [DiscoveredTarget], overrides: [String: String]? = nil) throws -> BuildPlan {
        let json = """
            {"workspace":"Demo.xcworkspace","configuration":"Release","destination":"generic/platform=iOS",
             "testSchemes":[],"preserve":[]}
            """
        let policy = try JSONDecoder().decode(ReleasePolicy.self, from: Data(json.utf8))
        let options = DiscoveryOptions(testTargets: .exclude, packageDestination: "platform=macOS,arch=arm64",
                                       additionalInputs: nil, schemeOverrides: overrides)
        let result = try WorkspaceDiscovery.makePlan(for: targets, policy: policy, options: options)
        return result
    }

    @Test func distinctNativeAndPackageDestinations() throws {
        let app = target("App", dependencies: ["Core", "Widget"], scheme: "Run App")
        let widget = target("Widget", dependencies: ["Core"])
        let core = target("Core", products: [])
        let tool = target("Tool", platform: "macOS", scheme: "Tool")
        let host = target("Host", platform: nil, scheme: "CLI")
        let tests = target("Tests", dependencies: ["App"], role: .excludedTest)
        let inventory = [app, widget, tool, core, host, tests]
        let result = try plan(inventory)
        #expect(result.modules == ["App", "Core", "Host", "Tool", "Widget"])
        #expect(result.builds == [
            BuildSelection(schemes: ["Run App"], destination: "generic/platform=iOS"),
            BuildSelection(schemes: ["Tool"], destination: "generic/platform=macOS"),
            BuildSelection(schemes: ["CLI"], destination: "platform=macOS,arch=arm64")
        ])
        #expect(result.products == ["Release/App", "Release/Host", "Release/Tool", "Release/Widget"])
        let reordered = try plan(inventory.reversed())
        #expect(result.builds == reordered.builds && result.products == reordered.products)
    }

    @Test func independentRootsCanShareAnExplicitScheme() throws {
        let first = target("A")
        let second = target("B")
        #expect(throws: Failure.self) { try plan([first, second]) }
        let result = try plan([first, second], overrides: ["A": "Both", "B": "Both"])
        #expect(result.builds == [BuildSelection(schemes: ["Both"], destination: "generic/platform=iOS")])
        #expect(throws: Failure.self) { try plan([first], overrides: ["A": "Both", "B": "Both"]) }
    }

    @Test func ambiguousOrIncompleteOwnership() {
        let app = target("App", dependencies: ["Core"], scheme: "App")
        let core = target("Core")
        #expect(throws: Failure.self) { try plan([app]) }
        #expect(throws: Failure.self) { try plan([app, core, core]) }
        #expect(throws: Failure.self) { try plan([app, target("Core", role: .excludedTest)]) }
        #expect(throws: Failure.self) { try plan([app, target("Core", sources: [])]) }
        #expect(throws: Failure.self) { try plan([app, target("Core", products: ["Release/App"])]) }
        #expect(throws: Failure.self) { try plan([app, core, target("Unused", products: [], scheme: "Unused")]) }
    }

    @Test func cyclesEvenWhenReachableFromAValidRoot() {
        let app = target("App", dependencies: ["A"], scheme: "App")
        let a = target("A", dependencies: ["B"])
        let b = target("B", dependencies: ["A"])
        #expect(throws: Failure.self) { try plan([a, b]) }
        #expect(throws: Failure.self) { try plan([app, a, b]) }
    }

    @Test func compilerCoverageIsPerFileAndPerModule() throws {
        let app = target("App", dependencies: ["Core"], scheme: "App")
        let core = target("Core")
        let test = target("Tests", role: .excludedTest)
        let client = target("Client", role: .referenceClient)
        let plan = try plan([app, core])
        let inventory = WorkspaceDiscovery(workspace: "Demo.xcworkspace", configuration: "Release", projects: [],
                                           packages: [], inputs: [], targets: [app, core, test, client],
                                           plan: plan, nonProductFiles: [], referenceClients: nil)
        let root = URL(fileURLWithPath: "/example")
        let stage = StagedRelease(output: root, source: root.appendingPathComponent("source"), swiftFiles: [])
        func record(_ module: String, _ path: String = "Shared.swift") -> CompilationRecords.Provider {
            let file = stage.source.appendingPathComponent(path)
            return CompilationRecords.Provider(path: file.path, module: module, recordName: module)
        }
        let complete: Set = [record("App"), record("Core")]
        try inventory.validateIndex(complete, in: stage, required: .protected)
        let generated = CompilationRecords.Provider(path: "/example/IndexBuild/DerivedSources/Assets.swift",
                                                    module: "App", recordName: "generated")
        try inventory.validateIndex(complete.union([generated]), in: stage, required: .protected)
        try inventory.validateIndex([record("Client")], in: stage, required: .referenceClient)
        #expect(throws: Failure.self) { try inventory.validateIndex(complete, in: stage, required: .referenceClient) }
        #expect(throws: Failure.self) { try inventory.validateIndex([record("App")], in: stage, required: .protected) }
        let original = CompilationRecords.Provider(path: "/checkout/App.swift", module: "App", recordName: "original")
        for unexpected in [record("Unknown"), record("Tests"), record("App", "Other.swift"), original] {
            #expect(throws: Failure.self) {
                try inventory.validateIndex(complete.union([unexpected]), in: stage, required: .protected)
            }
        }
    }
}
