# swift-protect

`swift-protect` is a Swift source obfuscator for Xcode projects and workspaces. It uses the Swift compiler index to rename declarations and their references across targets, rewrites selected string literals and log messages, then rebuilds the protected copy and inspects the resulting binaries.

Your original checkout stays in place. Each run produces a separate workspace or project. For installable app targets, `protect` creates an Xcode archive and verifies the app inside it.

## Try the included workspace

Build the CLI on macOS 14 or later with full Xcode selected and Swift 6.2 or later. The first build may download the dependencies pinned in `Package.resolved`. Only process trusted projects, since Xcode and SwiftPM can execute their scripts, plug-ins and manifests.

Run these commands from the repository root.

```sh
swift build -c release --product swift-protect
.build/release/swift-protect inspect Examples/Workspace/Demo.xcworkspace
.build/release/swift-protect protect Examples/Workspace/Demo.xcworkspace -o Releases
```

The example has two frameworks and a command-line client. `inspect` prints the target and product plan. `protect` builds the three products, creates a directory under `Releases/` and prints the path to the rewritten workspace. The test target is excluded.

For command help, run `.build/release/swift-protect -h` or `.build/release/swift-protect protect -h`. The remaining examples assume that `swift-protect` is on your `PATH`. In zsh, run `source <(swift-protect completions zsh)` after `compinit` to enable completion.

## Protect an app

```sh
swift-protect protect MyApp.xcworkspace -o ../Protected
```

Pass the `.xcodeproj` instead if your app builds directly from a project. Xcode supplies the target graph and build settings. The default configuration is `Release`. Each run uses fresh random names.

By default the protector follows each application's dependencies, including embedded extensions and build-time macros. It skips unrelated tools and sample clients. Workspaces without apps keep all non-test root products. Use `--scheme <name>` with `inspect` or `protect` to select a specific product. Check `discovery.json` for the selected modules and excluded targets.

The protected build uses each target's Xcode signing settings. If a target requires signing, make sure the necessary certificates and provisioning profiles are available on the build machine. To verify the transformation without signing, add `--no-sign` to `protect`.

1. **Before the build**, check which names your app depends on at runtime. Public names can change when consumers are rebuilt together. Preserve names used by external callers, database migrations, serialized data, reflection and string lookups. See [source contracts](#source-contracts).
2. **After verification**, use the printed app path to install the development-signed app on a device covered by its profile. Exercise the app, including upgrades from existing installations.
3. **For distribution**, open the printed `.xcarchive` in Xcode Organizer or pass it to `xcodebuild -exportArchive`. You can use the same archive for TestFlight and App Store Connect without recompiling. Keep the archive, mapping and reports private for debugging and log decoding.

`-o` selects a parent directory. The default is the current directory. Each run creates `Release-YYYYMMDD-HHMMSS` and adds a numeric suffix on collision. To choose a fixed path for a candidate build, use `--release-dir`.

```sh
swift-protect protect MyApp.xcworkspace --release-dir ../Protected/Candidate
xcrun devicectl device install app --device YOUR_DEVICE_UDID \
  ../Protected/Candidate/MyApp.xcarchive/Products/Applications/MyApp.app
swift-protect audit ../Protected/Candidate/MyApp.xcarchive --release ../Protected/Candidate -o archive-audit.json
swift-protect decode-log --release ../Protected/Candidate device.log
```

Adding `-f` to `--release-dir` replaces a marked protector directory after successful verification. **Replacement discards the previous mapping.** Keep a separate directory for every distributed version.

Both `audit` and `decode-log` accept `--mapping path/to/mapping.json` in place of `--release`. The decoder reads a UTF-8 file or standard input. To convert a legacy encrypted mapping once, run `swift-protect import-mapping old.aesgcm --key-file old-base64-key -o mapping.json`.

## Reuse build work

Repeat the same `protect` command with the same output parent. The first run populates `.swift-protect-cache/<workspace-id>/` beside your releases. Subsequent runs share its package checkouts and Xcode build data. Each workspace path has its own cache, separate from the one Xcode uses for development. Only one release can use a given cache at a time.

Swift identifiers and protected filenames are randomized again on every run. Xcode can reuse unchanged work in the original build. Expect the protected sources to recompile. See [cache reuse](arch.md#cache-reuse) for when the protector starts a fresh index.

The cache contains original source and build products. Keep it private. To reclaim space, delete the cache directory when no release is running. The next run rebuilds it. Deleting a release leaves the cache intact. Keep each distributed release for its unique mapping and symbols.

## Understand the output

A successful run writes `verified.json` after the build and verification checks pass. A failed run can leave a partial directory for diagnosis. The release contains sensitive data, including the original names and logging templates in the mapping. Distribute only the signed app produced from the protected sources.

| Path | Purpose |
| --- | --- |
| `source/` | The rewritten checkout to open in Xcode. |
| `<App>.xcarchive/` | Protected app in `Products/Applications/` and private debug symbols in `dSYMs/`. |
| `VerifiedBuild/Build/Products/` | Standalone products for tools and simulator builds. Omitted for archive-only releases. |
| `mapping.json` | Original names, source locations and log templates for this release. Stored locally as plaintext with owner-only permissions. |
| `verified.json` | Verified schemes and products, relative paths to archives and apps, and counts of renamed declarations and edited tokens. |
| `semantic-audit.json` | Readable information found in the products, its location and which findings need review. |
| `discovery.json` | The modules, source membership, products and dependencies discovered for this build. |
| `coverage.json`, `exclusions.json`, `retained-names.json` | Rename coverage and the reasons individual names stayed unchanged. |
| `logging.json`, `strings.json` | Log arguments left unchanged and selection decisions for string literals. |
| `inspection.json`, `diagnostics.json` | Checks for original compiler identities, source filenames and log messages. |

For a summary of retained names, run `python3 Scripts/review-retained-names.py ../Protected/Candidate --summary`.

### Review an audit

Open [the local report viewer](Scripts/review-audit.html) in a browser and choose `semantic-audit.json`. Confirmed violations block verification. Potential disclosures are flagged for review. Use `--require-review` to block on pending decisions too.

Export your decisions from the viewer and pass `--reviews decisions.json`. Use `--baseline previous-audit.json` to compare findings and carry over reasons for matching IDs. An explicit review file replaces the carried decisions. Reviews cannot waive blocking violations.

The standalone `audit` command accepts an `.app`, `.xcarchive` or `.ipa`. Without a mapping it provides a general inventory. A mapping adds source correlation. A matching release identifier alone cannot authenticate an entire distribution.

## Source contracts

The index covers the selected build variants. Files used only by test targets are excluded. A file shared with a production target stays in scope. An external binary consumer, runtime-generated key or old database can depend on names that the compiler cannot identify.

### Add the optional SwiftProtect macros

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

### Try local changes before publishing

To build an app against unpublished macros, add the local `swift-protect` folder in Xcode or point your package at it. For example, if the two packages share a parent directory, use `.package(path: "../swift-protect")` in `dependencies` and `.product(name: "SwiftProtect", package: "swift-protect")` in the target. The package identifier follows the local folder name.

From the protector repository, run the CLI from the same checkout. Adjust the paths to match your workspace.

```sh
swift run -c release swift-protect protect ../MyApp/MyApp.xcworkspace --source-root .. -o ../Protected
```

`swift run` rebuilds the CLI when needed. Xcode builds the local macros. The protected copy includes the macro sources unchanged so you can reopen it after the local package changes. Other local packages still receive the usual protection. Look for `buildDependency` in `discovery.json` to see which targets were kept unchanged.

### Preserve a name

For a few names that must stay the same across all modules, you can also use the `preserve` list in the [optional settings](#optional-settings).

| Marker | Names retained |
| --- | --- |
| `@PreserveName` on a type | The type, its stored instance fields and its enum cases. |
| `@PreserveName(recursive: false)` on a type | Only the type name. |
| `@PreserveMemberNames` | The stored fields and cases, leaving the type eligible for renaming. |
| `@PreserveName` on a property or method | The property or method name and any argument labels. Mark methods and static properties individually. |
| `@PreserveName(recursive: false)` on a function | Only the function name. The protector can rename argument labels. |

If you used `@FileScopedReferences` in an earlier version, remove it. The protector now checks what each use refers to. For example, sorting a dictionary by `$0.key` no longer prevents the protector from renaming a property called `key` on your own type. If a use remains ambiguous, the protector keeps the name and lists the locations in `retained-names.json`.

If you used `@InferredAssociatedType`, remove it. For example, suppose an `Identifiable` type declares a nested `ID` and a property `var id: ID`. If the protector renames the nested type to `A`, it updates the property to `var id: A`. Swift can infer that `A` is the identifier type. The property keeps the name `id` required by `Identifiable`. The protector applies the same check to other protocols and keeps the nested type's name when it cannot establish that connection.

### Protect individual strings

SQL, supported diagnostic APIs, GRDB migration identifiers and selected standard arguments are protected automatically. Wrap one literal in `#protectString(...)` to hide its fixed text or in `#preserveString(...)` to leave it readable. Interpolated expressions still run normally. Check `strings.json` for the decision at each source location.

### Protect a string argument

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

### Control how long decrypted strings are cached

By default, the app decrypts a protected string the first time it needs it and keeps the result for reuse. For code that runs rarely, you can have the app decrypt the string on each access instead.

For example, add `_protect_Migration.swift` to the target that compiles your migration code. Put it in the `Migration` folder on disk.

```swift
import SwiftProtect

#protectDirectory(cacheDecryptedStrings: false)
```

This applies to `Migration` and all its subfolders. A subfolder can set `cacheDecryptedStrings: true` in its own file to resume caching. Omitted settings inherit the enclosing folder's choice. The setting affects only strings already selected for protection. It cannot prevent other code from keeping a decrypted value.

Use one settings file per folder. The name `_protect_<Folder>.swift` is a convention. Choose a unique filename within the target. Only plain imports, comments and one top-level `#protectDirectory` belong in the file because the protector removes it from the protected copy. The macro generates no code in an ordinary build.

Check the `lifetime` field in `strings.json` for `onDemand` or `cached`.

### Logging and macros

Supported literal arguments to `print`, `debugPrint`, `NSLog`, `os_log` and `Logger` become event IDs. Interpolation expressions, supported formatting directives and OSLog privacy modifiers stay at the call site. To leave one call readable, wrap it in `#preserveLog(print("Ready"))`. Review `logging.json` for nonliteral arguments, explicit output streams and unsupported formats. Runtime values can still appear in logs.

If your plug-in supports the [protected logging format](arch.md#protected-diagnostics), put `@ProtectLogger` on the macro that creates a logger and `@ProtectLogMessage` on the macro that writes a message. If the same Swift type implements `#log`, `#debug` and `#info`, marking `#log` alone protects all three.

```swift
@ProtectLogMessage(label: "warning")
@freestanding(expression)
public macro warn(_ message: String) -> Void =
    #externalMacro(module: "AppMacros", type: "MessageMacro")
```

With this annotation, `swift-protect decode-log` displays `warning` for `#warn("Ready")`. Without a label, the decoder uses the macro name or the level supplied by the caller. The label does not change how the app logs the message.

### Macros that read or generate source

Update the CLI before replacing `@MacroInput` with `@LinkMacroIdentifier`. Older CLIs do not recognize the new annotation.

Put `@PreserveArgumentSource` on a macro that reads its arguments as source text. For example, a macro that displays `total + tax` should still display those names after protection.

If a macro in your project generates a call to `Metrics.record()` using `TokenSyntax.identifier("Metrics")` and `TokenSyntax.identifier("record")`, the protector can normally rename both declarations and update the plug-in automatically. It uses the references Swift recorded in the original build. The plug-in source must be part of the protected project.

Use explicit links for names that the original build doesn't reveal.

- If your plug-in checks `TokenSyntax.identifier("log")` to decide whether the caller wrote `#log`, apply `@LinkMacroIdentifier` to each `log` overload. The protector updates the comparison when it renames the macro.
- If a macro calls a method only in a build configuration you aren't protecting, mark that method with `@LinkMacroIdentifier` to keep its name in sync with the plug-in.
- Use `@MacroInputCases` to link all cases of an enum, including those absent from the original expansions.

An explicit link updates all matching identifier literals in one project plug-in. If the same name has unrelated meanings in that plug-in, check the rewritten source before shipping.

### Migration guide

Upgrade the CLI and SwiftProtect library together. The CLI stops at a retired protection comment so an old project cannot silently lose protection. Delete the comment after making the corresponding change.

| Previous setting | Replacement |
| --- | --- |
| `argument` or `diagnostic` | Apply `@ProtectLiteralArgument` to the function or initializer. Supply the local parameter name if needed. |
| `logger` | Apply `@ProtectLogger` to the logger declaration macro. |
| `message` | Apply `@ProtectLogMessage` to the message macro. |
| `level` | Apply `@ProtectLogMessage(label: "warning")` using the label you want to see in decoded logs. |
| `preserve-log` | Wrap the direct call in `#preserveLog(...)`. |
| `source-text` | Apply `@PreserveArgumentSource` to the macro declaration. |
| `on-demand-directory` | Put `#protectDirectory(cacheDecryptedStrings: false)` in a [dedicated file](#control-how-long-decrypted-strings-are-cached). |
| `string-markers` | Import SwiftProtect. If you implement your own marker pair, set `protectedStrings.markerImplementation` in JSON to the shared `Module.Type`. |

## Optional settings

Use `--configuration AppStore` for a custom build configuration. Override the inferred platform with `--platform` or `--destination`. Use `--source-root` when dependencies extend beyond the inferred common directory. Use `--package-cache` only to override automatic caching with an already resolved Xcode `SourcePackages` directory. This asks Xcode to honor the lockfile and skip routine package updates. Missing dependencies can still require network access. Avoid sharing a writable override with another build.

For persistent exceptions, place `.swift-protect.json` beside the project or workspace, or supply `--config path.json`. This example adds a build script input, selects a scheme, preserves a name across modules and blocks a staging hostname.

```json
{
  "additionalInputs": ["BuildSupport"],
  "schemeOverrides": {"MyApp": "MyApp Distribution"},
  "preserve": ["LegacyDocument"],
  "semanticAudit": {"forbiddenText": ["private-staging.example"]}
}
```

Staged inputs and `nonProductDirectories` use paths relative to the source root. Only unused development sources can be listed as non-product directories. Additional overrides include `sourceTextMacros`, `macroGeneratedNames`, `protectedLogging` and `protectedStrings`. Unknown settings fail the command. See [architecture and limitations](arch.md) for details of each check.
