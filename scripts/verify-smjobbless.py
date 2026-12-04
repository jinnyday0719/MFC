#!/usr/bin/env python3
"""Check the actual embedded SMJobBless property lists before installation."""
import plistlib
import struct
import subprocess
import sys
from pathlib import Path


def embedded_plists(path):
    data = path.read_bytes()
    if struct.unpack_from("<I", data)[0] != 0xFEEDFACF:
        raise ValueError("Expected a thin 64-bit helper executable")
    offset = 32
    found = {}
    for _ in range(struct.unpack_from("<I", data, 16)[0]):
        command, length = struct.unpack_from("<II", data, offset)
        if command == 0x19:
            count = struct.unpack_from("<I", data, offset + 64)[0]
            for index in range(count):
                section = offset + 72 + index * 80
                name = data[section:section + 16].split(b"\0")[0].decode()
                segment = data[section + 16:section + 32].split(b"\0")[0]
                if segment == b"__TEXT" and name in ("__info_plist", "__launchd_plist"):
                    size, start = struct.unpack_from("<QI", data, section + 40)
                    found[name] = plistlib.loads(data[start:start + size].rstrip(b"\0"))
        offset += length
    return found["__info_plist"], found["__launchd_plist"]


def verify(app, helper_id, signed=False):
    with (app / "Contents/Info.plist").open("rb") as source:
        info = plistlib.load(source)
    helper = app / "Contents/Library/LaunchServices" / helper_id
    helper_info, launchd = embedded_plists(helper)
    team = "93BTXAM95W"
    app_requirement = f'anchor apple generic and identifier "{info["CFBundleIdentifier"]}" and certificate leaf[subject.OU] = "{team}"'
    helper_requirement = f'identifier "{helper_id}" and certificate leaf[subject.OU] = "{team}"'
    assert helper_info["CFBundleIdentifier"] == helper_id, "helper identifier mismatch"
    assert helper_info["CFBundleVersion"] == info["CFBundleVersion"], "helper build mismatch"
    assert helper_info["SMAuthorizedClients"] == [app_requirement], "authorized client mismatch"
    assert info["SMPrivilegedExecutables"][helper_id] == helper_requirement, "reciprocal requirement mismatch"
    for requirement in (app_requirement, helper_requirement):
        subprocess.run(["/usr/bin/csreq", "-r", "=" + requirement], check=True)
    if signed:
        for executable, requirement in ((app, app_requirement), (helper, helper_requirement)):
            subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "-R", "=" + requirement, str(executable)], check=True)
        for other in (helper, "/usr/bin/true"):
            result = subprocess.run(["/usr/bin/codesign", "--verify", "-R", "=" + app_requirement, str(other)], capture_output=True)
            assert result.returncode != 0, f"Unexpectedly authorized {other}"
    assert launchd["Label"] == helper_id, "job label mismatch"
    assert launchd["MachServices"] == {helper_id: True}, "Mach service mismatch"
    assert launchd["RunAtLoad"] is True, "writer must run at load"
    assert "Program" not in launchd and "ProgramArguments" not in launchd, "SMJobBless must supply the installed program"
    print(f"SMJobBless embedded metadata verified: build {info['CFBundleVersion']}")


if __name__ == "__main__":
    verify(Path(sys.argv[1]), sys.argv[2], signed="--signed" in sys.argv[3:])
