#!/usr/bin/env python3
"""Check the shipped catalogs and exercise the SwiftPM CLI without changing system settings."""
import json
from pathlib import Path
import re
import subprocess
import sys
import xml.etree.ElementTree as ET

root = Path(__file__).resolve().parents[1]


def strings(path):
    return json.loads(subprocess.check_output(["plutil", "-convert", "json", "-o", "-", path]))


def compare(reference, translated, token):
    assert reference.keys() == translated.keys(), reference.keys() ^ translated.keys()
    for key, source in reference.items():
        target = translated[key]
        assert target.strip(), key
        assert sorted(re.findall(token, source)) == sorted(re.findall(token, target)), (key, target)


keys = set()
for directory in ("Mac", "MacGUI", "Shared", "iPad"):
    for file in (root / directory).glob("*.swift"):
        keys.update(json.loads(s) for s in re.findall(r'\b(?:L|LocalizedStatus)\(("(?:[^"\\]|\\.)*")', file.read_text()))
for language in ("zh-Hans", "zh-Hant"):
    table = strings(root / "Shared" / f"{language}.lproj/Localizable.strings")
    compare({key: key for key in keys}, table, r"%[@%]|%")
    name = "声邻" if language == "zh-Hans" else "聲鄰"
    assert table["Shenglin"] == name
    for app in ("MacGUI", "iPad"):
        base = strings(root / app / "Info.plist")
        english = strings(root / app / "en.lproj/InfoPlist.strings")
        localized = strings(root / app / f"{language}.lproj/InfoPlist.strings")
        compare(english, localized, r"%[@%]|%")
        assert localized["CFBundleName"] == localized["CFBundleDisplayName"] == name
        for key in base:
            if key.endswith("UsageDescription"):
                assert localized[key] != english[key] == base[key], (app, language, key)


def android(qualifier=""):
    path = root / "Android/app/src/main/res" / ("values" + qualifier) / "strings.xml"
    return {item.attrib["name"]: item.text for item in ET.parse(path).findall("string")}


for script in ("Hans", "Hant"):
    compare(android(), android("-b+zh+" + script), r"%(?:\d+\$[sd]|%)|%")


def extension(locale):
    path = root / "BrowserExtension/public/_locales" / locale / "messages.json"
    return {key: value["message"] for key, value in json.loads(path.read_text()).items()}


for locale in ("zh_CN", "zh_TW"):
    compare(extension("en"), extension(locale), r"\$\w+\$")
print(f"Catalogs match: Apple {len(keys)}, Android {len(android())}, extension {len(extension('en'))}")

if len(sys.argv) == 2:
    for tag, expected in (("en", "Unknown command: "), ("zh-Hans", "未知命令："),
                          ("zh-TW", "未知命令："), ("zh-HK", "未知命令："),
                          ("fr", "Unknown command: ")):
        # A user-supplied value must never become a format string.
        name = "Test%@裝置"
        result = subprocess.run([sys.argv[1], name, "-interfaceLanguage", "system", "-AppleLanguages", f'("{tag}")'],
                                capture_output=True, text=True)
        assert result.returncode != 0 and result.stdout.strip() == expected + name, (tag, result)
        usage = subprocess.run([sys.argv[1], "mute", "?", "-interfaceLanguage", "system", "-AppleLanguages", f'("{tag}")'],
                               capture_output=True, text=True)
        label = "識別碼" if tag in ("zh-HK", "zh-TW") else "标识" if tag == "zh-Hans" else "ID"
        assert label in usage.stdout, (tag, usage)
    print("SwiftPM CLI language selection and argument formatting passed")
