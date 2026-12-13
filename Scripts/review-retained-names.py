#!/usr/bin/env python3
"""List names retained in a swift-protect run, using original source locations."""

import argparse
import collections
import csv
import json
import sys
from pathlib import Path


def read_names(path, *, products_only):
    if path.is_dir():
        reports = path / "Verification"
        if not (path / "retained-names.json").is_file() and reports.is_dir():
            path = reports
        path = path / "retained-names.json"
    report = json.loads(path.read_text())
    if report["version"] != 1:
        raise ValueError(f"Unsupported report version {report['version']}")

    exclusions = json.loads(path.with_name("exclusions.json").read_text())
    indexed = collections.Counter(row["reason"] for row in report["names"] if row["category"] == "indexed")
    if dict(indexed) != exclusions:
        raise ValueError("Retained declarations and exclusion counts disagree")
    if products_only:
        receipt = json.loads(path.with_name("verified.json").read_text())
        clients = set(receipt.get("compiledClientModules", []))
        return [row for row in report["names"] if set(row["modules"]) - clients]
    return report["names"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=Path, help="release directory, published cache, or retained-names.json")
    parser.add_argument("--module", help="exact module name")
    parser.add_argument("--file", help="substring of the relative source path")
    parser.add_argument("--name", help="exact original spelling")
    parser.add_argument("--reason", help="substring of the reason")
    parser.add_argument("--blocked-by", help="substring of a blocking reference's file or location")
    parser.add_argument("--category", choices=["indexed", "sourceOnly", "label"])
    parser.add_argument("--products-only", action="store_true",
                        help="show names in verified product modules, excluding unbuilt files and client-only declarations")
    parser.add_argument("--summary", action="store_true", help="count matching rows by category and reason")
    args = parser.parse_args()
    try:
        names = read_names(args.run, products_only=args.products_only)
    except (OSError, ValueError, KeyError) as error:
        parser.exit(1, f"{parser.prog}: {error}\n")

    rows = [row for row in names if
            (not args.module or args.module in row["modules"])
            and (not args.file or args.file in row["file"])
            and (not args.name or args.name == row["name"])
            and (not args.reason or args.reason in row["reason"])
            and (not args.category or args.category == row["category"])]
    writer = csv.writer(sys.stdout, dialect="excel-tab", lineterminator="\n")
    if args.blocked_by:
        rows = [row for row in rows if any(args.blocked_by in site for site in row.get("blockingReferences", []))]
    if args.summary:
        writer.writerow(["category", "reason", "count"])
        counts = collections.Counter((row["category"], row["reason"]) for row in rows)
        for (category, reason), count in sorted(counts.items()):
            writer.writerow([category, reason, count])
    else:
        writer.writerow(["location", "module", "category", "kind", "name", "reason", "blocking references"])
        for row in rows:
            location = f"{row['file']}:{row['line']}:{row['column']}"
            writer.writerow([location, ",".join(row["modules"]), row["category"],
                             row["kind"], row["name"], row["reason"], " | ".join(row.get("blockingReferences", []))])


if __name__ == "__main__":
    try:
        main()
    except BrokenPipeError:
        pass
