#!/usr/bin/env python3

#  Copyright (C) 2023-2026 Yubico.
#
#  Licensed under the Apache License, Version 2.0 (the "License");
#  you may not use this file except in compliance with the License.
#  You may obtain a copy of the License at
#
#        http://www.apache.org/licenses/LICENSE-2.0
#
#  Unless required by applicable law or agreed to in writing, software
#  distributed under the License is distributed on an "AS IS" BASIS,
#  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
#  See the License for the specific language governing permissions and
#  limitations under the License.

"""Rebuild Android String resources from ARB files."""

import json
import os
import xml.etree.ElementTree as ET
from os import path as p


escape_chars = str.maketrans(
    {
        "@": r"\@",
        "?": r"\?",
        "\n": r"\n",
        "\t": r"\t",
        "'": r"\'",
        '"': r"\"",
    }
)


def read_arb_file(file_path):
    """Load translations from flutter ARB file."""
    with open(file_path, "r", encoding="utf-8") as file:
        return json.load(file)


def get_lang_file_dir(lang, region):
    """Return path of Android resource directory for lang."""
    if lang == "en" and region is None:
        return "android/app/src/main/res/values"

    if region and len(region) == 4:
        # A script subtag, such as sr_Latn, needs the BCP 47 qualifier form.
        return f"android/app/src/main/res/values-b+{lang}+{region}"

    suffix = f"-{lang}"
    if region:
        suffix += f"-r{region}"
    return f"android/app/src/main/res/values{suffix}"


def get_lang_file(lang, region):
    """Return path of Android string resource file for lang."""
    return p.join(get_lang_file_dir(lang, region), "strings.xml")


def indent_xml(tree):
    """Match ElementTree.indent on Python 3.8, which lacks it."""
    if hasattr(ET, "indent"):
        ET.indent(tree, "    ")
        return

    def indent_children(element, level):
        if not len(element):
            return
        padding = "\n" + "    " * level
        child_padding = padding + "    "
        if not element.text or not element.text.strip():
            element.text = child_padding
        for child in element:
            indent_children(child, level + 1)
            if not child.tail or not child.tail.strip():
                child.tail = child_padding
        if not child.tail.strip():
            child.tail = padding

    indent_children(tree.getroot(), 0)


def process_android_res(lang, region, arb, keys_to_translate):
    """Generate or update Android string resource for lang.

    Parameters
    ----------
    lang : str
         language code
    region: str | None
         region code
    arb : dict
         content of flutter ARB file
    keys_to_translate : list
         string resources which will be generated or updated
    """
    res_dir = get_lang_file_dir(lang, region)
    if not p.exists(res_dir):
        os.makedirs(res_dir)

    res_path = get_lang_file(lang, region)

    res = (
        ET.parse(res_path).getroot() if p.exists(res_path) else ET.Element("resources")
    )
    for key in keys_to_translate:
        # only add the string if translation exists in arb
        if key in arb.keys() and arb[key] is not None:
            existing = res.find(f"./string[@name='{key}']")
            escaped_val = arb[key].translate(escape_chars)
            if existing is not None:
                existing.text = escaped_val
            else:
                ET.SubElement(res, "string", name=f"{key}").text = escaped_val
    tree = ET.ElementTree(res)
    indent_xml(tree)
    tree.write(res_path, encoding="utf-8", xml_declaration=True)
    return True


def get_english_strings():
    """Extract translatable strings from English Android string resource."""
    strings_en = "android/app/src/main/res/values/strings.xml"
    resources_en = ET.parse(strings_en).getroot()

    return [
        key.attrib.get("name")
        for key in resources_en
        if key.attrib.get("translatable") in [None, True]
    ]


if __name__ == "__main__":
    arb_files = "lib/l10n"
    english_strings = get_english_strings()

    for arb_file in os.listdir(arb_files):
        if arb_file.startswith("app_") and arb_file.endswith(".arb"):
            suffix = arb_file.split("_", 1)[1].split(".")[0]
            parts = suffix.split("_")
            lang = parts[0]
            region = parts[1] if len(parts) > 1 else None
            arb_path = p.join(arb_files, arb_file)
            arb = read_arb_file(arb_path)
            if process_android_res(lang, region, arb, english_strings):
                print(f"Processed: {get_lang_file(lang, region)}")
