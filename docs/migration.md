---
layout: default
title: Migration guide
nav_order: 9
---

# Migration guide

## Upgrading from v0.3.0

Update the CLI and SwiftProtect library together. An older CLI can silently ignore annotations it does not recognize.

| Previous annotation | What to do |
| --- | --- |
| `@FileScopedReferences` | Remove it. The protector now checks references itself. |
| `@InferredAssociatedType` | Remove it. The protector now checks which associated types Swift can infer. |
| `@ProtectDiagnostic` | Use [`@ProtectLiteralArgument`](annotations.md#protect-a-string-argument). |
| `@MacroInput` | Use [`@LinkMacroIdentifier`](annotations.md#macros-that-read-or-generate-source) for names the original build does not reveal. |

The first two annotations were removed. The last two still work as deprecated aliases.

## Replacing comment directives

The CLI stops at a retired protection comment so an old project cannot silently lose protection. Delete the comment after making the corresponding change.

| Previous setting | Replacement |
| --- | --- |
| `argument` or `diagnostic` | Apply `@ProtectLiteralArgument` to the function or initializer. Supply the local parameter name if needed. |
| `logger` | Apply `@ProtectLogger` to the logger declaration macro. |
| `message` | Apply `@ProtectLogMessage` to the message macro. |
| `level` | Apply `@ProtectLogMessage(label: "warning")` using the label you want to see in decoded logs. |
| `preserve-log` | Wrap the direct call in `#preserveLog(...)`. |
| `source-text` | Apply `@PreserveArgumentSource` to the macro declaration. |
| `on-demand-directory` | Put `#protectDirectory(cacheDecryptedStrings: false)` in a [dedicated file](annotations.md#control-how-long-decrypted-strings-are-cached). |
| `string-markers` | Import SwiftProtect. If you implement your own marker pair, set `protectedStrings.markerImplementation` in JSON to the shared `Module.Type`. |
