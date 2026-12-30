"""Reads the layout back. usage: test-installer-window.py [MOUNTED_IMAGE], without one it checks a folder it makes itself."""
import os
import plistlib
import shutil
import struct
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))


def read(path):
    data = open(path, "rb").read()[4:]
    number = lambda at: struct.unpack_from(">I", data, at)[0]
    table = number(4)
    assert data[:4] == b"Bud1" and data[table + 8 + 1024 + 4:][:5] == b"\x04DSDB"
    blocks = [number(table + 8 + 4 * i) & ~31 for i in range(number(table))]
    at = blocks[number(blocks[number(table + 8 + 1024 + 9)])]
    count, at, found = number(at + 4), at + 8, {}
    for _ in range(count):
        end = at + 4 + 2 * number(at)
        name, key, kind, at = data[at + 4:end].decode("utf-16-be"), data[end:end + 4], data[end + 4:end + 8], end + 12
        if kind == b"blob":
            size = number(at - 4)
            found[name, key], at = data[at:at + size], at + size
        else:
            found[name, key] = data[at - 4:at]
    return found


def check(image):
    found = read(os.path.join(image, ".DS_Store"))
    assert sorted(found) == [(".", b"bwsp"), (".", b"icvl"), (".", b"icvp"), (".", b"vSrn"), ("Applications", b"Iloc"), ("moonwalk.app", b"Iloc")]
    assert struct.unpack_from(">II", found["moonwalk.app", b"Iloc"]) == (160, 190)
    assert struct.unpack_from(">II", found["Applications", b"Iloc"]) == (440, 190)
    assert plistlib.loads(found[".", b"bwsp"])["WindowBounds"] == "{{200, 200}, {600, 428}}"
    icons = plistlib.loads(found[".", b"icvp"])
    assert (icons["backgroundType"], icons["iconSize"]) == (2, 128)
    # The link must name the file that lies in this image.
    link, picture = icons["backgroundImageAlias"], os.stat(os.path.join(image, ".background", "window.tiff"))
    assert struct.unpack_from(">h", link, 4)[0] == len(link)
    _, volume, _, _, _, folder_id, name, file_id, born = struct.unpack_from(">h28pI2shI64pII", link, 8)
    assert (volume, name) == (b"Moonwalk", b"window.tiff")
    assert (folder_id, file_id) == (os.stat(os.path.join(image, ".background")).st_ino, picture.st_ino)
    assert born == int(picture.st_birthtime) + 2082844800


if len(sys.argv) > 1:
    check(sys.argv[1])
else:
    with tempfile.TemporaryDirectory() as folder:
        os.mkdir(os.path.join(folder, ".background"))
        shutil.copy(os.path.join(HERE, "installer-window.tiff"), os.path.join(folder, ".background", "window.tiff"))
        subprocess.run([sys.executable, os.path.join(HERE, "installer-window.py"), folder], check=True)
        check(folder)
print("installer window: layout ok")
