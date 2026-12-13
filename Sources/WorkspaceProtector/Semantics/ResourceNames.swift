import Foundation

/// Names looked up by Interface Builder or by an extension host.
final class ResourceNames: NSObject, XMLParserDelegate {
    private var names: Set<String> = []

    static func read(in root: URL) throws -> Set<String> {
        let reader = ResourceNames()
        guard let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            throw Failure("Cannot enumerate resources in \(root.path)")
        }
        for case let file as URL in entries {
            switch file.pathExtension {
            case "storyboard", "xib":
                let parser = XMLParser(data: try Data(contentsOf: file))
                parser.delegate = reader
                guard parser.parse() else { throw Failure("Cannot parse Interface Builder resource: \(file.path)") }
            case "plist" where file.lastPathComponent == "Info.plist":
                let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil)
                reader.collectPrincipalClasses(in: plist)
            default: continue
            }
        }
        return reader.names
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes: [String: String]) {
        for key in ["customClass", "property", "selector"] {
            if let value = attributes[key] { names.formUnion(value.split(separator: ":").map(String.init)) }
        }
    }

    private func collectPrincipalClasses(in value: Any) {
        if let dictionary = value as? [String: Any] {
            for (key, child) in dictionary {
                if ["NSPrincipalClass", "NSExtensionPrincipalClass", "UISceneDelegateClassName"].contains(key),
                   let name = (child as? String)?.split(separator: ".").last { names.insert(String(name)) }
                collectPrincipalClasses(in: child)
            }
        } else if let array = value as? [Any] {
            for child in array { collectPrincipalClasses(in: child) }
        }
    }
}
