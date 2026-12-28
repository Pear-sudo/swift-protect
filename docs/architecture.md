---
layout: default
title: Architecture and limitations
nav_order: 10
---

# How swift-protect builds and verifies a release

## What the package builds

The `swift-protect` executable performs the transformation on macOS. It reads Xcode's compiler index through the [IndexStore wrapper](https://github.com/Pear-sudo/swift-protect/blob/main/Vendor/IndexStore/README.md). The executable has no dependency on the optional `SwiftProtect` library.

Apps can import `SwiftProtect` to use [source annotations](annotations.md#add-the-optional-swiftprotect-macros). Swift runs `SwiftProtectPlugin` on the build machine. The attached macros add no declarations, and the string macros return their arguments. Only the CLI rewrites the app's source. This keeps an ordinary Xcode build useful for debugging.

When the app uses a local copy of this repository, discovery checks the package name, library, compiler plug-in and executable reported by SwiftPM. The checkout directory can have any name. SwiftPM reports which targets belong to the library. Those targets appear as `buildDependency` in the inventory. Xcode can compile them, but the protector excludes them from renaming, string selection, filename changes and the list of app products to verify.

Each release keeps the local package manifest and the exact Swift sources of the library and its build dependencies. SwiftPM checks the directories of all targets declared in the manifest, so the copy contains empty source placeholders for the unused targets. It contains no CLI implementation, tests or vendored IndexStore code.

## Release scope

One rename plan spans all owned Swift modules. Public declarations can change spelling when all consumers compile against the transformed sources. A separately distributed binary client needs its public names preserved.

`ProjectInput` resolves the bundle, common source root, requested configuration and optional overrides. Xcode discovery produces one `BuildPlan` and an auditable `WorkspaceDiscovery` report.

1. `WorkspaceLayout` follows workspace groups, project references and local SwiftPM dependencies. The Xcode project model enumerates targets even when no scheme builds them. It also supplies source membership, synchronized folder exceptions and target, link and embed relationships. SwiftPM evaluates package manifests and returns the actual source lists and module names.
2. `StagedRelease` stages a fresh copy of the selected inputs at a stable path, preserving relative paths. `XcodeWorkspace` lists available schemes and asks Xcode for build settings using a temporary scheme with one entry per native target. Ordinary app scheme queries can omit dependency targets. Only the staged workspace receives the temporary scheme. Evaluated settings supply additional supporting files, platform, module and executable paths.
3. `TargetGraph` resolves owned dependencies to module identities and classifies each target. `WorkspaceDiscovery` follows the dependencies of the selected scheme or, by default, all application targets. Without an application or an explicit scheme it considers every non-test product. It selects build schemes for the roots of that subgraph and checks module, product, source and policy consistency. A preview stops here. A release writes the inventory to `discovery.json`.
4. The release checks each protected module's source paths and every expected binary against the baseline build. A shared source needs evidence in every production module that compiles it. Files belonging only to tests or unrelated targets are excluded from rewriting. After filename membership checks the protector removes those files from the protected copy. Unselected SwiftPM products keep empty source placeholders so their declared targets still resolve. The baseline fails if Xcode compiles an excluded source or omits a required one.

Only use trusted inputs. SwiftPM evaluates package manifests during discovery. Build scripts and package plug-ins execute with the caller's permissions.

## Cache reuse

The cache is private to an output parent and a canonical input workspace or project path. A nonblocking file lock covers staging through publication. A second writer fails before touching the workspace. `inspect` uses temporary storage.

- `SourcePackages/` holds Xcode's dependency checkouts. Listing, discovery and compilation all use that directory. Xcode resolves the staged lockfile on a cold cache or after the pins change. On matching pins the protector requests that Xcode skip upstream updates. A project with no lockfile can resolve its dependencies on initial discovery.
- `Original/` receives the selected inputs at stable paths with the checkout's modification dates. `DiscoveryBuild/` isolates Xcode's settings query. `IndexBuild/` and `IndexStore/` belong to the unsigned baseline.
- `Protected/` is a separate working copy. The rewrite uses a fresh random key. Only its build uses `VerifiedBuild/`. Archive output goes directly into the new release. After verification the protector saves the protected source and any standalone products in that release before writing the receipt.

Xcode recreates the archive intermediates on each run. For archives the protector enables `COMPILATION_CACHE_ENABLE_CACHING` so supported toolchains can reuse compilation results for unchanged inputs, including package dependencies. Xcode still creates a new archive and the protector checks that archive on every run.

The index records the target graph, build settings files, package pins and toolchain in a fingerprint. It also includes the contents of local SwiftProtect sources because changing a macro can change the code generated for an unchanged caller. A changed context or interrupted indexing pass invalidates compilation state. For an ordinary Swift edit the protector compares source digests, updates timestamps on changed files in the staged copy and rejects old index units for those files. It validates module and file coverage on every run. Xcode decides which individual compilation tasks can be reused.

## From compiler records to source edits

1. `WorkspaceBuild` builds each selected scheme into a common baseline DerivedData directory and compiler index store. Swift's per-file compilation and local indexing expose references inside functions. The transformed build uses a separate DerivedData directory and the project's ordinary compilation mode.
2. `CompilationRecords` inventories every Swift source record in the non-system compilation units. `CompilerIndex` relates compiler symbol identities (USRs) to exact source tokens. A file compiled into two targets may have different bindings at the same location. The index retains both and marks locations with incomplete evidence. It also checks indexed consumers outside the selected inputs.
3. `SourceCatalog` records the original UTF-8 bytes, syntax token ranges, declaration policies and potential reference sites. `DeclarationPolicy` recognizes the preservation annotation, caller-visible argument labels, stored fields and compiler entry points. `ResourceNames` reads Interface Builder connections and extension principal classes. `MacroPeerNames` reads the prefix and suffix rules on attached macro declarations.
4. `RenamePlanner` groups identities that share a physical token or an override or witness relationship. Every member must permit the same edit. An external protocol requirement fixes the group's name. A source reference without a compiler binding can also exclude an otherwise eligible declaration. Compiler-reported generated peers with handwritten callers derive their replacement from the renamed host.
5. The planner allocates group names in stable USR order using HMAC-SHA-256 and a fresh random seed per run. It reserves existing identifiers, each new name and the derived peer names. `SourceCatalog` applies each physical edit once after checking the input bytes. Function argument labels can move with a uniquely bound owned signature. The planner keeps dispatch contracts and unresolved signatures stable. A single-name parameter can acquire a separate internal name when its caller-visible label stays fixed.

An attached macro expands again during the transformed build. Use `@PreserveName` when changing a name could break database migrations, decoding or runtime lookups. The default keeps the type, stored field and case names. `@PreserveName(recursive: false)` keeps just the type name. `@PreserveMemberNames` keeps only the field and case names. Methods, locals and references inside that type can still be transformed.

The compiler only indexes active conditional compilation branches. When all branches contain the same simple call with reference arguments and exactly one branch resolves to an owned function, `RepeatedConditionalCalls` can apply its bindings to an unbound copy. Distinct calls, declarations and closures do not qualify.

### Tuple labels

Swift gives a property an identity in the index, but it can omit the label of a tuple element. Consider `let pairs = dictionary.sorted { $0.key < $1.key }`. The index identifies both the call to `sorted` and the dictionary it operates on. That tells `StandardTupleReads` that both `key` labels belong to dictionary entries. Sorting keeps the same elements, so the same reasoning applies to `pairs.map(\.key)`. The result of `map` can have a different element type, so the inference stops there.

`CompiledCalls` supplies this evidence only when every compilation of the file agrees on the method and receiver. `TupleResultLabels` separates these fixed labels from labels declared in the project. An unknown method or a disagreement between targets leaves the use unresolved and blocks a potentially conflicting rename.

This uses the existing index. Reading a type-checked syntax tree would require running the compiler again with the original build arguments and interpreting a dump format that can change between Swift versions.

### Declarations with more than one role

The compiler can assign multiple roles to one source token. A shorthand optional binding reads the previous value and introduces a new local. When the index identifies both declarations, the planner can assign them different names and write an explicit initializer.

An external protocol can require a type named `Item` and a property `var entry: Item`. If the conforming type declares a nested `Item` and uses it as the type of `entry`, Swift can infer the associated type even after the nested type is renamed. The property must keep its name. A reference to `Item` inside the getter would tell us nothing about the property's type.

`AssociatedTypeInference` checks each conformance separately. SwiftSyntax identifies a direct property type, a constructor such as `let entry = Item()`, or a method's return type. The index connects those types to the protocol requirements, even when an extension implements the member in a separate file. Every compilation of the conformance must agree on a member that supplies the type.

The protector asks `swift-demangle` for the candidate requirement signatures in one batch. It checks that the same protocol requires that exact associated type as the result. A wrapped result such as `[Item]`, an unrecognized signature, or another protocol that still requires the name can prevent a rename. When the protector owns the protocol too, the protocol and its implementations continue to share a replacement name.

### Identifiers in macro expansions

Swift records the declarations referenced by an expansion at the macro invocation. A name supplied in the caller's own expression can already be updated there. For a name introduced by the plug-in, `MacroIdentifiers` follows the invocation to its macro declaration and the type named in `#externalMacro`. Automatic linking requires a single implementation across the indexed builds. Nested expansions attributed to the enclosing invocation do not establish that link.

`MacroExpansionIndex` follows calls and property references from that type's expansion methods, including helpers in other files. A matching `TokenSyntax.identifier` literal in reachable code shares the declaration's replacement name. The compiler establishes which declaration was used and which code is reachable. Matching the spelling within that code is still an inference. If several reachable literals use the same spelling, they change together. Unrelated implementations in the same plug-in keep their own identifiers.

Generated argument labels have no editable call site. The protector keeps required labels and defaulted labels it finds in the plug-in's literal text. It can still rename the local parameter. For labels or identifiers assembled dynamically, keep the relevant names with `@PreserveName` if the plug-in depends on their spelling.

For explicit `@LinkMacroIdentifier` and `@MacroInputCases` annotations imported from `SwiftProtect`, the protector requires a single project plug-in containing matching identifier literals for every marked name. Missing or ambiguous matches stop the build. For a project that defines its own markers, the compiler identifies the plug-in that implements the marker. Fixed `named(...)` outputs with matching identifier tokens and compiler evidence are discovered automatically.

## Protected diagnostics

`StandardLogging` uses resolved compiler identities to distinguish Swift and Apple logging APIs from unrelated user functions. `LiteralTemplate` replaces each static portion of an interpolated message, leaving the original expressions and privacy controls intact. `LogFormat` retains supported printf conversions including argument order and privacy modifiers. Unsupported arguments are listed in `logging.json`.

`@ProtectLogger` and `@ProtectLogMessage` identify the two implementations of a custom logging plug-in. The compiler validates each annotated declaration. The CLI follows the implementation to find its other entry points. The optional `label` controls how the decoder displays a shorthand call. The logging plug-in determines runtime severity. The CLI rejects conflicting labels, missing roles and simultaneous configuration through both annotations and `protectedLogging` in JSON.

`ProtectedLogging` reads the original call sites, including conditional branches in indexed files. `LiteralTemplate` separates the literal parts from the expressions that produce values. The edits cover only the literal portions so references inside expressions remain available to the compiler-driven rename pass. Freestanding macro argument labels follow the corresponding indexed overload. `#preserveLog` exempts a direct call from the logging rewrite and the report counts it as preserved.

Custom logging macros need a compatible plug-in in the project. The version 1 convention reserves the prefix `~sp1:`. Adding annotations alone cannot teach a plug-in to interpret the rewritten arguments.

- A logger declaration takes a subsystem member followed by an optional string category. The staged category becomes `~sp1:S…:C…`, with separate subsystem and category IDs.
- A message macro takes a literal message, optionally preceded by a log level written as a member. Its staged literal starts with `~sp1:E…` and retains the original interpolation expressions. A plug-in can read that marker to emit the event ID and runtime fields.
- For formatted fields, `decode-log` expects a separator before the first field and after each field. The separator is the last eight hexadecimal digits of the event ID between vertical bars. Preserve OSLog privacy modifiers. The same separator appearing inside a formatted value can make decoding ambiguous.
- For file output, the decoder also accepts the event ID followed by a Base64-encoded JSON array of strings enclosed in square brackets. Base64 provides framing only. Anyone with the file can read those values.

`DiagnosticIDs` derives separate 96-bit identifiers for subsystems, categories, events and files from the naming seed. The event identity includes the original template, decoded label and source position. Existing mappings retain the JSON key `level` for this label. The offline decoder looks up the event in the private JSON mapping. A release never needs a mapping key.

`SourceFilePlan` uses the original target inventory to rename ordinary source files and remove directory settings files. It resolves Xcode references against their groups before editing the copy. It removes file references from groups and the corresponding build files from every target's build phases. It also updates membership exceptions and per-file settings in synchronized folders. Each physical file changes once. The protector reads the resulting project and package metadata again to verify each target's source membership. Swift entry points using `main.swift` keep their physical filename and receive a `#sourceLocation` alias. The private reports use input paths, so a retained-name report still leads to the original declaration.

## Runtime strings

`#protectDirectory` and the CLI share the argument parser in `SwiftProtectSyntax`. The index must identify the macro as a SwiftProtect declaration, including when another library re-exports it. The CLI accepts only a dedicated file in a selected target. The file participates in indexing and is omitted from the protected copy and filename mapping.

`DirectoryProtection` looks up each option from the source file's physical folder toward the workspace root. The nearest explicit value wins. An entry in `protectedStrings.onDemandDirectories` supplies a default of `false` for that folder. A macro setting at the same path takes precedence. Neither the filename nor the Xcode group name controls the scope.

`@ProtectLiteralArgument` and the CLI share the parameter selection rules in `SwiftProtectSyntax`. The macro checks the declaration during compilation. The CLI verifies that the annotation comes from `SwiftProtect`, then uses the compiler's record of each call to identify the selected overload and argument. The CLI removes the annotation from the protected copy because the parameter it names may be renamed. Both the current spelling and the deprecated `@ProtectDiagnostic` spelling produce `literalArgument` entries in `strings.json`.

`SourceAnnotations` collects candidate attributes while parsing the original source. Once the compiler identifies the SwiftProtect attributes, `SourceContracts` supplies the rules for renaming, logging and string protection. For a macro marked `@PreserveArgumentSource`, the protector keeps the source of the arguments intact. A retired comment setting stops the run with its file and line.

`ProtectedStrings` visits each indexed production source once, including shared files. Logging edits take precedence. `LiteralSelector` combines source context, SQL recognition and project rules. `ArgumentContracts` binds a selected parameter to its compiler identity so unrelated overloads stay independent. It records a decision for each Swift string expression, including inactive branches in those files. The inventory excludes implicit raw values, generated code, resource files and strings that Swift parses as attribute syntax instead of expressions.

`StringPolicy` uses the compiler index to recognize calls to `#protectString` and `#preserveString` imported from `SwiftProtect`. This works even when the library source lives outside the workspace. Projects that define their own pair can specify the shared implementation in `protectedStrings.markerImplementation`.

Explicit preservation wins over automatic selection. An explicit request can select a runtime String outside the automatic rules. Restricted contexts include attributes, enum raw values, parameter defaults, source-capturing macros and inlinable functions. The selector uses syntax and configured API conventions. Review new overloads, custom literal types and calls that rely on a literal for localization or database binding.

`LiteralTemplate` uses SwiftParser to decode static segments. A static value becomes a reference. For an interpolated string only the original literal portions and delimiters change. Each nonempty part becomes an interpolation of a generated value. The original expressions retain their order, and name edits inside them still use the original byte offsets. The catalog rejects overlapping edits and verifies authored declarations before appending the generated private storage.

`StringLiteralStorage` deduplicates exact UTF-8 bytes within a physical file and uses a fresh key per file. CryptoKit seals each distinct part using AES-256-GCM and a random nonce. The protector checks every encoded part by opening it and comparing bytes. The generated Swift opens authenticated values on first access, or on each access in configured directories. Authentication or UTF-8 failure stops execution. This avoids executing corrupted queries. The ciphertext and keys change with every run. Anyone able to inspect this code or the running app can recover the values.

## Distribution audit

The optional `semanticAudit` policy adds the same local scanner used by `swift-protect audit`. The release scans the app bundles selected by the product plan. This excludes detached host tools and duplicate build products. A plan without an app scans its listed binaries. The existing product checks continue to inspect the full plan.

### Source evidence

Before rewriting, `AuditSources` relates original spellings to retained declarations, nonlocal renamed declarations and literal sites. It uses the same Swift syntax and selection decisions as string protection. Context such as a database argument, coding key, preference or notification supplies a clue to the literal's role. The optional `auditSources` field in the local mapping indexes those facts by SHA-256 of the exact UTF-8 value. It adds no plaintext literal catalog. The hashes alone could still be guessed, so keep the mapping private.

The scanner also uses original compiler identities and logging evidence. It checks for generated aliases or event IDs before accepting a supplied mapping. An observed marker is a consistency check for the supplied release. Only distribute the app and keep release evidence private. The string verifier can identify text supplied by a package object. Its attribution is bound to the executable digest and byte offset. Rebuilding or signing an image can require another review.

When filename protection is enabled, the standalone and build checks use the same rules for matching original Swift filenames. Module-qualified file IDs from dependencies and absolute paths that identify different sources are excluded. Older mappings lack an explicit module list, so only modules with renamed symbols can be identified by short file ID.

### Shipped files

`Distribution` normalizes paths to the app name and its contents. Archive scans read apps under `Products/Applications`. IPA scans read `Payload/*.app` without expanding files on disk. The ZIP reader accepts stored and deflated entries with UTF-8 paths, validates the directory, local headers, sizes and checksums, and rejects encryption, special files, split archives and ZIP64. The per-entry limit is 512 MiB and the total payload limit is 4 GiB. Use the unpacked app for larger distributions. Broken or external links in local bundles, missing app executables and malformed images stop the scan.

`MachOImage` traverses load commands in 32-bit and 64-bit slices. Section offsets in reports are absolute file offsets. `DistributionText` reads UTF-8 string tables, Objective-C names, Swift reflection and type sections, OSLog strings, constants, UTF-16 string sections and symbol strings. It parses JSON and property lists including binary plists, scans ordinary text by line and looks for UTF-8 strings in other resources. Structured values carry logical locations because encoding can change the relation to file bytes. The scanner does not decode arbitrary asset formats or recover strings assembled by executable code.

### Interpretation

Shared SQL is a special case. Before rewriting, the protector records digests and counts for automatically selected SQL also present in images outside the owned product plan. Records are scoped to an exact payload path and Mach-O section. The final scan attributes up to that count to the additional image. Extra occurrences, new paths and copies in owned targets receive no exemption. This rule cannot override `#protectString` or a forbidden text policy.

A short string passed to a marked parameter can also be a key or value in a bundled resource. For matches under 16 UTF-8 bytes in structured files, the protector records the original file's path and SHA-256 digest in the private mapping. If both still match, the audit flags the resource for review and withholds the text. If the file changed or the mapping lacks that evidence, the match blocks verification. A stricter rule on the same text, such as `#protectString`, still takes precedence.

Explicit forbidden text is checked in file bytes as UTF-8 and both UTF-16 byte orders, and in decoded resource values. The semantic classifier checks recognizable values and exact source matches. The separate product checks inspect raw bytes, linked identities and diagnostics. Classified SQL and diagnostic previews are withheld. The report still contains identifiers, paths, hosts, source locations and review reasons. Source matches are possible origins. The first twelve are shown and all contribute to the review identity.

`AuditReview` compares finding IDs, carries forward reasoned decisions and evaluates the selected enforcement policy. A baseline cannot turn an unresolved item into an approved one. An explicit review file overrides the baseline's approvals. Unknown or obsolete decisions are listed in `unusedReviewIDs`. A successful standalone report only covers this audit. It carries no claim about the build, runtime behavior, signatures or platform distribution eligibility.

## Verification and release evidence

`WorkspaceBuild` uses an unsigned build for the original index. For the protected sources it runs the Archive action once per installable app scheme. Each archive must identify the expected app in its metadata. Simulator destinations, targets with Skip Install enabled and standalone tools use the Build action. Both actions honor project signing settings unless `--no-sign` is set.

`BuildProducts` resolves the logical paths in the build plan. Checks of the protected app and its embedded code read directly from `Products/Applications` in the archive. Xcode keeps standalone copies of dependencies and the linker input lists in the archive's build intermediates. The semantic audit scans the app payload. The archive and app paths in `verified.json` are relative to the release directory.

`LinkedProduct` finds the executable and its UUID-matched dSYM. The dSYM supplies linked names that Xcode stripped from the distributed binary. `LinkedIdentityInspection` compares their Swift symbol manglings with the original build and compares exported App Intents metadata when either bundle contains it. A changed action, identifier, parameter or value fails verification. Ordering of protocol conformances is insignificant. Each protocol's metadata stays associated with its identifier.

`DiagnosticInspection` scans each rebuilt executable independently of the symbol inspection. It records only IDs for string matches. It looks for original NUL-terminated Swift filenames, whole short static messages and the longest literal part of messages with at least 16 bytes in that part. Original file or template matches block the receipt. Exact category word matches are review items because the same word may have a separate meaning.

`StringAudit` writes source decisions to `strings.json` before rebuilding. It retains plaintext only in memory for `StringInspection`. The product scan looks for every static value and each interpolated part of at least 16 UTF-8 bytes. Short static values require surrounding NUL bytes to count as matches. The independent SQL scan classifies NUL-terminated UTF-8 strings of at least seven bytes. It reports offsets even for queries from external libraries. These scans cannot establish that every runtime representation is concealed.

Each match blocks verification unless all matching sites are diagnostics or macro-selected string arguments and the build supplies evidence for another source. For short words, `StringMatchOrigin` checks each offset against Objective-C class and method names and Swift reflection strings in the executable's Mach-O section table. For longer text, it inspects the executable's Xcode link file list. A matching external package object is recorded only when no local object or recognized owned module in that list contains the text. Unresolved inputs or ambiguous lists prevent that exemption. Matches for `#protectString`, configured arguments and SQL still block verification.

The release writes coverage and exclusion counts, a plaintext `mapping.json` and a per-product inspection report. `ReleaseMapping` creates the mapping with mode 0600 in a mode 0700 release directory and publishes it by atomic rename. Only `import-mapping` accepts a key file for one-way migration of legacy encrypted data. `verified.json` is written last. A failed run retains its diagnostic output. When replacing a marked release, `ReleaseDestination` builds into a new sibling directory and swaps it into place only after verification. Symbolication also needs the dSYM for the distributed binary.

An index describes the selected build variants. Unselected targets are outside the rename contract. Runtime-generated strings, external data and binary-only clients may require explicit preservation. Local variables and declarations removed by the optimizer can have no standalone linked symbol. Compilation and product inspection establish build and linkage properties. Data migration and runtime behavior require separate validation.
