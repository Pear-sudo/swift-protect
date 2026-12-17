# IndexStore

The CLI uses the Swift wrapper for Xcode's `libIndexStore`. The upstream package depends on a Git branch and our previous manifest pinned it by commit. SwiftPM rejects a numbered release with that dependency even when an app selects only the `SwiftProtect` library.

These files come unchanged from [swiftlang/indexstore-db at 64aa0b2](https://github.com/swiftlang/indexstore-db/tree/64aa0b26913249c4e7c21d351a215fba02702003). To update them, copy the following files from the same upstream revision and check the two targets' build settings in `Package.swift`.

| Upstream | Here |
| --- | --- |
| `Sources/IndexStore/*.swift` | `IndexStore/` |
| `Sources/IndexStoreCAPI/` | `IndexStoreCAPI/` |
| `LICENSE.txt` | `LICENSE.txt` |
| `Sources/IndexStoreDB_LLVMSupport/LICENSE.TXT` | `LLVM-LICENSE.txt` |

Keep both licenses with these files and include them in the CLI release archive.
