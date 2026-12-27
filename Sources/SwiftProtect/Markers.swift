/// Prevents swift-protect from renaming this declaration.
///
/// On a type, also preserves the names of stored instance properties and
/// enum cases by default. Set `recursive: false` to preserve only the type name.
/// To preserve a method or static property name, apply `@PreserveName` directly
/// to that method or property.
///
/// On a function, preserves the function name and its argument labels by default.
/// Set `recursive: false` to preserve only the function name.
///
/// If you specify `recursive`, write `true` or `false` directly. The protector
/// reads the source code and cannot evaluate variables or expressions.
@attached(peer)
public macro PreserveName(recursive: Bool = true) = #externalMacro(module: "SwiftProtectPlugin", type: "DeclarationMarker")

/// Preserves the names of stored instance properties, enum cases, and
/// associated value labels. The protector can still rename the type.
///
/// Use this when renaming a property would change a key in saved data.
@attached(peer)
public macro PreserveMemberNames() = #externalMacro(module: "SwiftProtectPlugin", type: "DeclarationMarker")

/// Allows the protector to rename a nested type used to satisfy a protocol's
/// associated type. Use only if Swift can infer the type after renaming.
///
/// For example, if a type conforms to `Identifiable` and declares `var id: ID`,
/// Swift can infer the associated type from the type of `id`. The nested
/// type does not need to be named `ID`.
@attached(peer)
public macro InferredAssociatedType() = #externalMacro(module: "SwiftProtectPlugin", type: "DeclarationMarker")

/// Use only when every reference to this declaration is in this file.
/// The protector can then ignore ambiguous uses of the same name in other
/// files. If the compiler confirms a reference in another file, protection fails.
@attached(peer)
public macro FileScopedReferences() = #externalMacro(module: "SwiftProtectPlugin", type: "DeclarationMarker")

/// Use when a macro generates code that refers to this declaration by name.
/// For example, if the protector renames `Record`, it also updates
/// `TokenSyntax.identifier("Record")` in the macro implementation.
/// If the macro uses the same name for several declarations, mark each one.
@attached(peer)
public macro MacroInput() = #externalMacro(module: "SwiftProtectPlugin", type: "DeclarationMarker")

/// Apply to an enum when a macro generates code that refers to its cases.
/// When the protector renames a case, it also updates the matching name
/// in `TokenSyntax.identifier(...)` in the macro implementation.
@attached(peer)
public macro MacroInputCases() = #externalMacro(module: "SwiftProtectPlugin", type: "DeclarationMarker")

/// Protects string literals passed directly to one parameter of a function
/// or initializer. The value received at runtime stays the same.
///
/// Use `@ProtectLiteralArgument` when there is only one `String` or `String?`
/// parameter. If there are several, give the name used inside the function.
///
///     @ProtectLiteralArgument("key")
///     func lookup(forKey key: String, fallback: String) -> String { ... }
///
/// In `lookup(forKey: "welcome.\(language)", fallback: "Hello")`, the protector
/// hides only `"welcome."`. It leaves `language` and `"Hello"` alone. If the caller
/// passes a variable, the protector does not trace it back to its assignment.
///
/// The argument label must be unique. An unlabeled parameter must come first.
@attached(peer)
public macro ProtectLiteralArgument(_ parameter: String? = nil) = #externalMacro(module: "SwiftProtectPlugin", type: "LiteralArgumentMarker")

@available(*, deprecated, renamed: "ProtectLiteralArgument")
@attached(peer)
public macro ProtectDiagnostic(_ parameter: String? = nil) = #externalMacro(module: "SwiftProtectPlugin", type: "LiteralArgumentMarker")

// swift-protect: string-markers
/// Tells the protector to hide the text of a string literal in the compiled app.
/// For example, in `#protectString("Hello, \(name)")`, the protector hides
/// `"Hello, "`. The app still inserts the value of `name` at runtime.
/// Without the protector, the macro returns the original string.
@freestanding(expression)
public macro protectString(_ value: String) -> String = #externalMacro(module: "SwiftProtectPlugin", type: "StringMarker")

/// Tells the protector to leave this string literal unchanged, even if it
/// would normally hide the text.
@freestanding(expression)
public macro preserveString(_ value: String) -> String = #externalMacro(module: "SwiftProtectPlugin", type: "StringMarker")
