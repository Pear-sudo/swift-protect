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

/// When the protector renames the marked declaration, it also updates
/// matching `TokenSyntax.identifier(...)` calls in the macro plug-in.
///
/// The protector can usually find this link when the generated code uses
/// the declaration. Use this annotation when the name is only checked by
/// the plug-in or used in code the current build never generates.
///
/// For example, `#log(.info, "Hello")` and `#info("Hello")` can share an
/// implementation that checks the macro name to decide whether the first
/// argument is a log level or a message.
///
/// If you mark the `log` macro with `@LinkMacroIdentifier` and the protector renames
/// it to `A`, it also changes `TokenSyntax.identifier("log")` to
/// `TokenSyntax.identifier("A")`. The check then recognizes `#A`.
///
/// If several overloads share the same name check, mark each overload.
@attached(peer)
public macro LinkMacroIdentifier() = #externalMacro(module: "SwiftProtectPlugin", type: "DeclarationMarker")

@available(*, deprecated, renamed: "LinkMacroIdentifier")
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

/// Configures this folder and its subfolders. Put the macro in a dedicated
/// Swift file, such as `_protect_Migration.swift`, with only imports and comments.
/// The protector removes that file from the protected copy.
///
///     #protectDirectory(cacheDecryptedStrings: false)
///
/// By default, the app decrypts each protected string once and reuses it.
/// Pass `false` to decrypt it on each access. A subfolder can pass `true`
/// to start caching again. Omitted settings are inherited.
///
/// Write `true` or `false` directly. This setting leaves the choice of
/// which strings to protect unchanged.
@freestanding(declaration)
public macro protectDirectory(cacheDecryptedStrings: Bool? = nil) = #externalMacro(module: "SwiftProtectPlugin", type: "DirectoryMarker")

/// Marks the declaration macro that creates a logger. The protector replaces
/// the subsystem and category at each call with IDs from the private mapping.
/// The macro implementation must support the SwiftProtect logging format.
@attached(peer)
public macro ProtectLogger() = #externalMacro(module: "SwiftProtectPlugin", type: "MacroMarker")

/// Protects messages passed to a logging macro.
///
/// If the same Swift type implements `#log`, `#debug` and `#info`, marking
/// `#log` alone protects all three.
///
/// The optional label appears in decoded log messages. For example, put
/// `@ProtectLogMessage(label: "warning")` on `#warn` to display `warning`
/// instead of `warn`. This does not change how the app logs the message.
///
/// Without a label, the decoder shows the macro name or the level supplied
/// by the caller, such as `info` in `#log(.info, "Ready")`.
@attached(peer)
public macro ProtectLogMessage(label: String? = nil) = #externalMacro(module: "SwiftProtectPlugin", type: "MacroMarker")

/// Apply to a macro that reads its arguments as source text. The protector
/// keeps the names and literals in those arguments so the text stays intact.
@attached(peer)
public macro PreserveArgumentSource() = #externalMacro(module: "SwiftProtectPlugin", type: "MacroMarker")

/// Leaves one direct logging call readable, for example `#preserveLog(print("Ready"))`.
/// The enclosed call still runs normally.
@freestanding(expression)
public macro preserveLog<Result>(_ call: Result) -> Result = #externalMacro(module: "SwiftProtectPlugin", type: "PreservedLog")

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
