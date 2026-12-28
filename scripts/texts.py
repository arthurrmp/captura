#!/usr/bin/env python3
"""Compares the texts that the last debug build found with Localizable.xcstrings.

Usage: scripts/texts.py            says what is missing
       scripts/texts.py --list     all texts, and where they are
"""
import glob, json, re, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LANGUAGES = ["pt-BR", "es", "fr", "de", "ja", "zh-Hans"]
PLACEHOLDER = re.compile(r"%(?:(\d+)\$)?(lld|@|%|#@\w+@|arg)")


def found():
    """What the compiler saw. The pictures and tests of the debug build do not count."""
    texts = {}
    for name in glob.glob(str(ROOT / "build/xc/Build/Intermediates.noindex/Captura.build/Debug/**/*.stringsdata"), recursive=True):
        data = json.loads(Path(name).read_text())
        source = Path(data.get("source", ""))
        if not source.exists() or re.search(r"(Tests|Gallery|TestIsolation)\.swift$", source.name):
            continue
        for table, entries in data.get("tables", {}).items():
            if table != "Localizable":
                continue
            for entry in entries:
                place = f"{source.relative_to(ROOT)}:{entry.get('location', {}).get('startingLine', 0)}"
                texts.setdefault(entry["key"], []).append(place)
    return texts


def placeholders(text):
    """What is put in, in the order of the code: ["@", "lld"]."""
    result, following = {}, 1
    for place, kind in PLACEHOLDER.findall(text):
        if kind == "%":
            continue
        index = int(place) if place else following
        following = index + 1 if not place else following
        result[index] = "lld" if kind == "arg" else kind
    return [result[index] for index in sorted(result)]


def values(entry):
    """All forms of one translation: one, or one for each number."""
    if "stringUnit" in entry:
        return [entry["stringUnit"]["value"]]
    return [form["stringUnit"]["value"] for form in entry.get("variations", {}).get("plural", {}).values()]


def problems():
    texts = found()
    if not texts:
        return ["Nothing found. Build the debug app first."]
    result = []
    for name in ["Localizable", "InfoPlist"]:
        catalog = json.loads((ROOT / f"Captura/{name}.xcstrings").read_text())["strings"]
        if name == "Localizable":
            result += [f"not in the catalog: {key!r} ({texts[key][0]})" for key in sorted(texts.keys() - catalog.keys())]
            # "manual": the compiler does not list it, such as the sentence of a Shortcuts action.
            result += [f"not used any more: {key!r}" for key in sorted(catalog.keys() - texts.keys()) if catalog[key].get("extractionState") != "manual"]
        for key, entry in sorted(catalog.items()):
            if entry.get("shouldTranslate") is False:
                continue
            translations = entry.get("localizations", {})
            for language in LANGUAGES:
                forms = values(translations.get(language, {}))
                if not forms or not all(form.strip() for form in forms):
                    result.append(f"{language} is missing: {key!r}")
                for form in forms:
                    if name == "Localizable" and placeholders(form) != placeholders(key):
                        result.append(f"{language} puts in something else: {key!r}, {form!r}")
                    if "\u2014" in form:
                        result.append(f"{language} has a long dash: {form!r}")
    return result


if __name__ == "__main__":
    if "--list" in sys.argv:
        for key, places in sorted(found().items()):
            print(f"{key!r}  {', '.join(places)}")
        sys.exit()
    wrong = problems()
    print("\n".join(wrong) or "All texts are there, in every language.")
    sys.exit(bool(wrong))
