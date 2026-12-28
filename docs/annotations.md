---
layout: default
title: Swift macros
nav_order: 4
---

# Swift macro reference

The index covers the selected build variants. Files used only by test targets are excluded. A file shared with a production target stays in scope. An external binary consumer, runtime-generated key or old database can depend on names that the compiler cannot identify.

## Add the optional SwiftProtect macros

You can protect an app without adding a dependency to it. Add `SwiftProtect` when you want to mark individual declarations or strings in your source.

1. In Xcode, choose **File → Add Package Dependencies** and enter `https://github.com/Pear-sudo/swift-protect.git`.
2. Choose a release that includes the **SwiftProtect** library. Add that product to each target where you use the macros. The `swift-protect` executable runs separately on your Mac.
3. Add `import SwiftProtect` to the file. Build once in Xcode and review the prompt to enable `SwiftProtectPlugin`.

Suppose an older version of your app saved preferences as JSON. With `@PreserveMemberNames`, the new version still looks for the key `theme` even if the protector renames `Preferences`.

```swift
import SwiftProtect

@PreserveMemberNames
struct Preferences: Codable {
    let theme: String
}

let lookupKey = #protectString("preferences.current")
let publicLabel = #preserveString("Appearance")
```

In an ordinary Xcode build, the annotations leave declarations and string values unchanged. Run `swift-protect protect` to apply them to a separate copy. Use the CLI and library from the same release or local checkout.

## Try local changes before publishing

To build an app against unpublished macros, add the local `swift-protect` folder in Xcode or point your package at it. For example, if the two packages share a parent directory, use `.package(path: "../swift-protect")` in `dependencies` and `.product(name: "SwiftProtect", package: "swift-protect")` in the target. The package identifier follows the local folder name.

From the protector repository, run the CLI from the same checkout. Adjust the paths to match your workspace.

```sh
swift run -c release swift-protect protect ../MyApp/MyApp.xcworkspace --source-root .. -o ../Protected
```

`swift run` rebuilds the CLI when needed. Xcode builds the local macros. The protected copy includes the macro sources unchanged so you can reopen it after the local package changes. Other local packages still receive the usual protection. Look for `buildDependency` in `discovery.json` to see which targets were kept unchanged.

## Preserve a name

For a few names that must stay the same across all modules, you can also use the `preserve` list in the [optional settings](configuration.md).

| Marker | Names retained |
| --- | --- |
| `@PreserveName` on a type | The type, its stored instance fields and its enum cases. |
| `@PreserveName(recursive: false)` on a type | Only the type name. |
| `@PreserveMemberNames` | The stored fields and cases, leaving the type eligible for renaming. |
| `@PreserveName` on a property or method | The property or method name and any argument labels. Mark methods and static properties individually. |
| `@PreserveName(recursive: false)` on a function | Only the function name. The protector can rename argument labels. |

If you used `@FileScopedReferences` in an earlier version, remove it. The protector now checks what each use refers to. For example, sorting a dictionary by `$0.key` no longer prevents the protector from renaming a property called `key` on your own type. If a use remains ambiguous, the protector keeps the name and lists the locations in `retained-names.json`.

If you used `@InferredAssociatedType`, remove it. For example, suppose an `Identifiable` type declares a nested `ID` and a property `var id: ID`. If the protector renames the nested type to `A`, it updates the property to `var id: A`. Swift can infer that `A` is the identifier type. The property keeps the name `id` required by `Identifiable`. The protector applies the same check to other protocols and keeps the nested type's name when it cannot establish that connection.

## Protect individual strings

SQL, supported diagnostic APIs, GRDB migration identifiers and selected standard arguments are protected automatically. Wrap one literal in `#protectString(...)` to hide its fixed text or in `#preserveString(...)` to leave it readable. Interpolated expressions still run normally. Check `strings.json` for the decision at each source location.

## Protect a string argument

Put `@ProtectLiteralArgument` on a function or initializer to protect string literals passed to one parameter. If there is only one `String` or `String?` parameter, the macro selects it automatically.

```swift
import Foundation
import SwiftProtect

@ProtectLiteralArgument
func lookup(_ key: String) -> String? {
    UserDefaults.standard.string(forKey: key)
}

let title = lookup("welcome.title")
```

With several string parameters, specify the name used inside the function. Here `forKey:` is the argument label and `key` is the parameter name. The protector hides `"welcome.title"` and leaves `"Welcome"` readable.

```swift
import Foundation
import SwiftProtect

@ProtectLiteralArgument("key")
func lookup(forKey key: String, fallback: String) -> String {
    UserDefaults.standard.string(forKey: key) ?? fallback
}

let heading = lookup(forKey: "welcome.title", fallback: "Welcome")
```

The compiler checks the parameter name and type. The argument label must be unique, or the parameter must come first if unlabeled. The CLI protects the fixed text in literals passed directly to this overload, including the fixed parts of an interpolated string. It does not follow a variable back to where its value came from. The function receives the original value at runtime.

**Upgrading from 0.3.0** — Update the CLI before replacing `@ProtectDiagnostic` with `@ProtectLiteralArgument`. Older CLIs can silently ignore the new spelling. The updated CLI recognizes both. Check `strings.json` for entries marked `literalArgument`.

The app can recover protected literals at runtime. Keep credentials out of the app. Obfuscation also cannot guarantee that every spelling or representation of a value disappears from a binary.

## Control how long decrypted strings are cached

By default, the app decrypts a protected string the first time it needs it and keeps the result for reuse. For code that runs rarely, you can have the app decrypt the string on each access instead.

For example, add `_protect_Migration.swift` to the target that compiles your migration code. Put it in the `Migration` folder on disk.

```swift
import SwiftProtect

#protectDirectory(cacheDecryptedStrings: false)
```

This applies to `Migration` and all its subfolders. A subfolder can set `cacheDecryptedStrings: true` in its own file to resume caching. Omitted settings inherit the enclosing folder's choice. The setting affects only strings already selected for protection. It cannot prevent other code from keeping a decrypted value.

Use one settings file per folder. The name `_protect_<Folder>.swift` is a convention. Choose a unique filename within the target. Only plain imports, comments and one top-level `#protectDirectory` belong in the file because the protector removes it from the protected copy. The macro generates no code in an ordinary build.

Check the `lifetime` field in `strings.json` for `onDemand` or `cached`.

## Macros that read or generate source

Update the CLI before replacing `@MacroInput` with `@LinkMacroIdentifier`. Older CLIs do not recognize the new annotation.

Put `@PreserveArgumentSource` on a macro that reads its arguments as source text. For example, a macro that displays `total + tax` should still display those names after protection.

If a macro in your project generates a call to `Metrics.record()` using `TokenSyntax.identifier("Metrics")` and `TokenSyntax.identifier("record")`, the protector can normally rename both declarations and update the plug-in automatically. It uses the references Swift recorded in the original build. The plug-in source must be part of the protected project.

Use explicit links for names that the original build doesn't reveal.

- If your plug-in checks `TokenSyntax.identifier("log")` to decide whether the caller wrote `#log`, apply `@LinkMacroIdentifier` to each `log` overload. The protector updates the comparison when it renames the macro.
- If a macro calls a method only in a build configuration you aren't protecting, mark that method with `@LinkMacroIdentifier` to keep its name in sync with the plug-in.
- Use `@MacroInputCases` to link all cases of an enum, including those absent from the original expansions.

An explicit link updates all matching identifier literals in one project plug-in. If the same name has unrelated meanings in that plug-in, check the rewritten source before shipping.

See also [logging macros](logging.md) and the [migration guide](migration.md).
