---
layout: default
title: Binary auditing
nav_order: 6
---

# Review a binary audit

Every protected release includes `semantic-audit.json`. To inspect a later export, run the audit again on the file you intend to distribute.

```sh
swift-protect audit MyApp.ipa --release ../Protected/Candidate -o export-audit.json
```

Choose a new report filename for each run. Omit `--release` if you only have the compiled app.

Open [`Scripts/review-audit.html`](https://github.com/Pear-sudo/swift-protect/blob/main/Scripts/review-audit.html) from your local checkout in a browser. Choose `semantic-audit.json` or your exported audit report. Your report stays on your Mac.

Confirmed violations block verification. Potential disclosures are flagged for review. Use `--require-review` to block on pending decisions too.

Export your decisions from the viewer and pass `--reviews decisions.json`. Use `--baseline previous-audit.json` to compare findings and carry over reasons for matching IDs. An explicit review file replaces the carried decisions. Reviews cannot waive blocking violations.

The standalone `audit` command accepts an `.app`, `.xcarchive` or `.ipa`. Without a mapping it provides a general inventory. A mapping adds source correlation. A matching release identifier alone cannot authenticate an entire distribution.

See [how findings are classified](architecture.md#distribution-audit).
