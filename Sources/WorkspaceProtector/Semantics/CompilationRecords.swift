import Foundation
import IndexStore

/// A physical source may have different compiler records in the app, an extension, or a host tool.
struct CompilationRecords {
    struct Provider: Hashable {
        let path: String
        let module: String
        let recordName: String
    }

    private var stores: [Provider: IndexStore]
    var providers: Set<Provider> { Set(stores.keys) }

    func record(for provider: Provider) throws -> IndexStoreRecord {
        guard let store = stores[provider] else { throw Failure("Missing compiler record for \(provider.path)") }
        let record = try store.record(named: provider.recordName)
        return record
    }

    static func read(store directory: URL) async throws -> Self {
        let output = try Command.run("--find", ["swiftc"], capture: true)
        let compiler = URL(fileURLWithPath: String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        let libraryURL = compiler.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("lib/libIndexStore.dylib")
        let library = try await IndexStoreLibrary.at(dylibPath: libraryURL)
        let store = try library.indexStore(at: directory)
        var stores: [Provider: IndexStore] = [:]
        for name in store.unitNames(sorted: false).map({ $0.string }) {
            let unit = try store.unit(named: name)
            guard !unit.isSystemUnit else { continue }
            unit.dependencies.forEach { dependency in
                let path = dependency.filePath.string
                guard dependency.kind == .record, !dependency.isSystem, path.hasSuffix(".swift") else { return .continue }
                let dependencyModule = dependency.moduleName.string
                let module = dependencyModule.isEmpty ? unit.moduleName.string : dependencyModule
                let provider = Provider(path: URL(fileURLWithPath: path).canonical.path,
                                        module: module, recordName: dependency.name.string)
                stores[provider] = store
                return .continue
            }
        }
        let records = Self(stores: stores)
        return records
    }
}
