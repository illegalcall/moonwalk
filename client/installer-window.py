"""Writes the .DS_Store of Moonwalk.dmg: window size, icon places and background. usage: installer-window.py MOUNTED_IMAGE
The format is not documented by Apple: https://metacpan.org/dist/Mac-Finder-DSStore/view/DSStoreFormat.pod"""
import os
import plistlib
import struct
import sys

VOLUME, FOLDER, PICTURE = "Moonwalk", ".background", "window.tiff"


def utf16(s):
    return s.encode("utf-16-be")


def counted(s):
    return struct.pack(">H", len(s)) + utf16(s)


def mac_time(path):
    return int(os.stat(path).st_birthtime) + 2082844800  # HFS+ counts from 1904


def alias(image):
    """The link to the picture. A pBBk bookmark beside it leaves the window empty since macOS 26.2."""
    folder = os.path.join(image, FOLDER)
    picture = os.path.join(folder, PICTURE)
    folder_id = os.stat(folder).st_ino
    body = struct.pack(">h28pI2shI64pII4s4shhI2s10s", 0, VOLUME.encode(), mac_time(image), b"H+", 0, folder_id,
                       PICTURE.encode(), os.stat(picture).st_ino, mac_time(picture), b"", b"", -1, -1, 0, b"", b"")
    for tag, value in [(0, FOLDER.encode()), (1, struct.pack(">I", folder_id)),
                       (2, f"{VOLUME}:{FOLDER}:{PICTURE}".encode()), (14, counted(PICTURE)), (15, counted(VOLUME)),
                       (18, f"/{FOLDER}/{PICTURE}".encode()), (19, f"/Volumes/{VOLUME}".encode())]:
        body += struct.pack(">hh", tag, len(value)) + value + b"\0" * (len(value) % 2)
    body += struct.pack(">hh", -1, 0)
    return struct.pack(">4shh", b"", len(body) + 8, 2) + body


def blob(data):
    return b"blob" + struct.pack(">I", len(data)) + data


def place(x, y):
    return blob(struct.pack(">IIII", x, y, 0xFFFFFFFF, 0xFFFF0000))


def records(image):
    window = dict(WindowBounds="{{200, 200}, {600, 428}}", ShowSidebar=False, ContainerShowSidebar=False, ShowToolbar=False,
                  ShowStatusBar=False, ShowPathbar=False, ShowTabView=False, PreviewPaneVisibility=False)
    icons = dict(viewOptionsVersion=1, backgroundType=2, backgroundImageAlias=alias(image), backgroundColorRed=1.0,
                 backgroundColorGreen=1.0, backgroundColorBlue=1.0, gridOffsetX=0.0, gridOffsetY=0.0, gridSpacing=100.0,
                 arrangeBy="none", showIconPreview=False, showItemInfo=False, labelOnBottom=True, textSize=14.0, iconSize=128.0,
                 scrollPositionX=0.0, scrollPositionY=0.0)
    return [  # Finder needs them sorted
        (".", b"bwsp", blob(plistlib.dumps(window, fmt=plistlib.FMT_BINARY))),
        (".", b"icvl", b"typeicnv"),
        (".", b"icvp", blob(plistlib.dumps(icons, fmt=plistlib.FMT_BINARY))),
        (".", b"vSrn", b"long" + struct.pack(">I", 1)),
        ("Applications", b"Iloc", place(440, 190)),
        ("moonwalk.app", b"Iloc", place(160, 190)),
    ]


def ds_store(rows):
    """One page of records at 4096, the tree's head at 32, the table of blocks at 2048. Offsets start after 4 bytes."""
    page = struct.pack(">II", 0, len(rows))
    page += b"".join(struct.pack(">I", len(name)) + utf16(name) + key + value for name, key, value in rows)
    assert len(page) <= 4096
    table = struct.pack(">5I", 3, 0, 2048 | 11, 32 | 5, 4096 | 12) + bytes(4 * 253)  # offset | log2 of the size
    table += struct.pack(">I", 1) + b"\x04DSDB" + struct.pack(">I", 1)
    for k in range(32):  # free blocks of 2**k bytes
        table += struct.pack(">II", 1, 1 << k) if 6 <= k <= 10 or 13 <= k <= 30 else struct.pack(">I", 0)
    out = bytearray(4 + 8192)
    for at, data in [(0, struct.pack(">I4sIII", 1, b"Bud1", 2048, 2048, 2048)),
                     (4 + 32, struct.pack(">5I", 2, 0, len(rows), 1, 4096)), (4 + 2048, table), (4 + 4096, page)]:
        out[at:at + len(data)] = data
    return bytes(out)


if __name__ == "__main__":
    with open(os.path.join(sys.argv[1], ".DS_Store"), "wb") as f:
        f.write(ds_store(records(sys.argv[1])))
