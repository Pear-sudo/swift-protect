# swift-protect

`swift-protect` is a Swift source obfuscator for Xcode projects and workspaces. It uses the Swift compiler index to rename declarations and their references across targets, rewrites selected string literals and log messages, then rebuilds the protected copy and inspects the resulting binaries.

Your original checkout stays in place. Each run produces a separate workspace or project. For installable app targets, `protect` creates an Xcode archive and verifies the app inside it.

## Try the included workspace

Use a Mac with full Xcode selected. The package targets macOS 14 or later and declares Swift tools version 6.2. The first build may download the dependencies pinned in `Package.resolved`. Only process trusted projects, since Xcode and SwiftPM can execute their scripts, plug-ins and manifests.

Run these commands from the repository root.

```sh
swift build -c release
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

### Preserve a name

A project can supply its own marker macros or use the `preserve` list in the optional settings file. This package ships the command-line tool. Marker macros belong to the project being protected.

| Marker | Names retained |
| --- | --- |
| `@PreserveName` on a type | The type, its stored instance fields and its enum cases. |
| `@PreserveName(recursive: false)` on a type | Only the type name. |
| `@PreserveMemberNames` | The stored fields and cases, leaving the type eligible for renaming. |
| `@PreserveName` on a member | The member name and, for functions, the argument labels. Use the nonrecursive form to preserve just the base name. |

### Select a string argument

SQL, supported diagnostic APIs, GRDB migration identifiers and selected standard arguments are protected automatically. To select a parameter in your own API, place a comment above the declaration, including any documentation, attributes and modifiers.

```swift
// swift-protect: diagnostic message
func report(_ message: String) {
    print(message)
}

// swift-protect: argument key
func lookup(named key: String) -> String? {
    Bundle.main.path(forResource: key, ofType: "json")
}
```

The annotation uses the parameter's local name. Choose a unique external label or the first unlabeled parameter. The compiler must resolve the call to the annotated declaration. A `diagnostic` selects diagnostic text and an `argument` selects a private string value. Place `// swift-protect: on-demand-directory` in a Swift file to use uncached decryption throughout its directory tree.

The app can recover protected literals at runtime. Keep credentials out of the app. Obfuscation also cannot guarantee that every spelling or representation of a value disappears from a binary.

### Logging and macros

Supported literal arguments to `print`, `debugPrint`, `NSLog`, `os_log` and `Logger` become event IDs. Interpolation expressions, supported formatting directives and OSLog privacy modifiers stay at the call site. Put `// swift-protect: preserve-log` immediately above a standard call whose output must stay readable. Review `logging.json` for nonliteral arguments, explicit output streams and unsupported formats. Runtime values can still appear in logs.

Projects with custom macros can opt into the [macro conventions](arch.md#protected-diagnostics).

- For a compatible logging plug-in, mark one external macro declaration with `// swift-protect: logger` and another with `// swift-protect: message`. Wrappers sharing their implementations inherit the roles. Use `// swift-protect: level warning` on a shorthand macro.
- Use `// swift-protect: source-text` for a macro that exposes its argument's source. Use `// swift-protect: string-markers` on one declaration of the shared implementation behind `#protectString` and `#preserveString` to select or exempt individual literal expressions.
- `@MacroInput` and `@MacroInputCases` connect handwritten names to explicit `TokenSyntax.identifier` literals in an owned plug-in. Fixed `named(...)` outputs with matching identifier tokens and compiler evidence are discovered automatically.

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
