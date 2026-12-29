#!/usr/bin/env python3
"""Every text the app shows has a Spanish translation, and none is left over.

usage: check_translations.py DIR   (.stringsdata files, from swiftc -emit-localized-strings)
"""
import json, pathlib, re, sys

root = pathlib.Path(__file__).resolve().parents[2]
catalog = json.loads((root / "App/Localizable.xcstrings").read_text())["strings"]
used = {entry["key"] for file in pathlib.Path(sys.argv[1]).glob("*.stringsdata")
        for table in json.loads(file.read_text())["tables"].values() for entry in table}
# The daemon's own sentences, shown as they come: they must match its source.
manual = {key for key, value in catalog.items() if value.get("extractionState") == "manual"}
source = "".join(p.read_text() for p in [*(root / "Daemon/Sources").rglob("*.swift"), *(root / "App").glob("*.swift")])
source = re.sub(r'"\s*\+\s*"', "", source)

problems = [f"no translation: {key}" for key in sorted(used - catalog.keys())]
problems += [f"no longer used: {key}" for key in sorted(catalog.keys() - used - manual)]
problems += [f"not in the source: {key}" for key in sorted(manual) if key not in source]
for key, value in catalog.items():
    text = value["localizations"]["es"]["stringUnit"]["value"]
    if len(re.findall(r"%(?:\d\$)?@", text)) != key.count("%@"):
        problems.append(f"different placeholders: {key}")
assert used, "no texts were extracted"
print("\n".join(problems) or f"{len(catalog)} texts translated")
sys.exit(bool(problems))
