#!/usr/bin/env python3
"""Reconcile Jellyfin encoding.xml and network.xml before startup.

Updates only the declared settings in-place and leaves all other
Jellyfin configuration intact. Runs as the jellyfin user in preStart.
"""

from __future__ import annotations

import os
import sys
import xml.etree.ElementTree as ET

CONFIG_DIR = os.environ.get("JELLYFIN_CONFIG_DIR", "/var/lib/nixarr/jellyfin/config")

ENCODING_SCALARS: dict[str, str] = {
    "HardwareAccelerationType": "vaapi",
    "VaapiDevice": "/dev/dri/renderD128",
    "EnableHardwareEncoding": "true",
    "AllowHevcEncoding": "true",
    "EnableTonemapping": "true",
    "EnableThrottling": "true",
    "EnableDecodingColorDepth10Hevc": "true",
    "EnableDecodingColorDepth10Vp9": "true",
}

# Verified via `vainfo --display drm --device /dev/dri/renderD128` on
# AMD Ryzen 5 PRO 4650G (Renoir / VCN 2.1).
ENCODING_LISTS: dict[str, list[str]] = {
    "HardwareDecodingCodecs": ["h264", "hevc", "mpeg2video", "vc1", "vp9"],
}

NETWORK_LISTS: dict[str, list[str]] = {
    "KnownProxies": ["127.0.0.1"],
}


def set_scalar(root: ET.Element, tag: str, value: str) -> bool:
    node = root.find(tag)
    if node is None:
        node = ET.SubElement(root, tag)
        node.text = value
        return True
    if (node.text or "").strip() != value:
        node.text = value
        return True
    return False


def set_string_list(root: ET.Element, tag: str, values: list[str]) -> bool:
    node = root.find(tag)
    if node is None:
        node = ET.SubElement(root, tag)
        current: list[str] = []
    else:
        current = [(child.text or "").strip() for child in node.findall("string")]
    if current == values:
        return False
    node.clear()
    for value in values:
        item = ET.SubElement(node, "string")
        item.text = value
    return True


def patch_xml(
    path: str,
    scalars: dict[str, str],
    lists: dict[str, list[str]],
) -> None:
    if not os.path.exists(path):
        print(f"jellyfin-configure: {path} not present yet, skipping", flush=True)
        return

    ET.register_namespace("xsi", "http://www.w3.org/2001/XMLSchema-instance")
    ET.register_namespace("xsd", "http://www.w3.org/2001/XMLSchema")

    tree = ET.parse(path)
    root = tree.getroot()

    changed = False
    for tag, value in scalars.items():
        if set_scalar(root, tag, value):
            changed = True
    for tag, values in lists.items():
        if set_string_list(root, tag, values):
            changed = True

    if not changed:
        return

    ET.indent(tree, space="  ")
    tmp = f"{path}.tmp"
    tree.write(tmp, encoding="utf-8", xml_declaration=True)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)
    print(f"jellyfin-configure: updated {path}", flush=True)


def main() -> int:
    patch_xml(
        os.path.join(CONFIG_DIR, "encoding.xml"),
        ENCODING_SCALARS,
        ENCODING_LISTS,
    )
    patch_xml(
        os.path.join(CONFIG_DIR, "network.xml"),
        {},
        NETWORK_LISTS,
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
