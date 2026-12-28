---
layout: default
title: Logging and diagnostics
nav_order: 5
---

# Logging and diagnostics

## Decode a log

Use the release directory from the build that produced the log. Each release assigns its own event IDs.

```sh
swift-protect decode-log --release ../Protected/Candidate device.log
```

You can also pipe a UTF-8 log into the command or pass `--mapping path/to/mapping.json` instead of `--release`. Keep the mapping private. It contains the original templates.

## Built-in logging APIs

Supported literal arguments to `print`, `debugPrint`, `NSLog`, `os_log` and `Logger` become event IDs. Interpolation expressions, supported formatting directives and OSLog privacy modifiers stay at the call site. To leave one call readable, wrap it in `#preserveLog(print("Ready"))`. Review `logging.json` for nonliteral arguments, explicit output streams and unsupported formats. Runtime values can still appear in logs.

## Custom logging macros

If your plug-in supports the [protected logging format](architecture.md#protected-diagnostics), put `@ProtectLogger` on the macro that creates a logger and `@ProtectLogMessage` on the macro that writes a message. If the same Swift type implements `#log`, `#debug` and `#info`, marking `#log` alone protects all three.

```swift
@ProtectLogMessage(label: "warning")
@freestanding(expression)
public macro warn(_ message: String) -> Void =
    #externalMacro(module: "AppMacros", type: "MessageMacro")
```

With this annotation, `swift-protect decode-log` displays `warning` for `#warn("Ready")`. Without a label, the decoder uses the macro name or the level supplied by the caller. The label does not change how the app logs the message.
