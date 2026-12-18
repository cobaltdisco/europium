#!/usr/bin/env python3
"""Exit 0 if this user's screen is locked, 1 if it is not.

Used by sign-and-package.sh to wait for an unlock: the notary credential is a
when-unlocked keychain item, unreadable while the screen is locked.

Primary source: CGSessionCopyCurrentDictionary()["CGSSessionScreenIsLocked"],
the documented per-session dictionary (1 while locked, absent while unlocked;
verified on macOS 27.2 and, with a live lock/unlock, on 27.3). It returns NULL
outside a GUI session (e.g. over SSH); only then fall back to the IORegistry
mirror in IOConsoleUsers, parsed as a
plist rather than grepped: `ioreg | grep -q` under `set -o pipefail` reports
failure whenever grep matches, because ioreg (200+ KB) dies of SIGPIPE.

--verbose prints what each source saw, for diagnosing the lock wait.
"""
import ctypes
import os
import plistlib
import subprocess
import sys
from xml.parsers.expat import ExpatError

KEY = b"CGSSessionScreenIsLocked"
kCFStringEncodingUTF8 = 0x08000100
kCFNumberSInt64Type = 4


def from_cgsession():
    """True/False from CGSession, or None if there is no session dictionary."""
    cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
    cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    cg.CGSessionCopyCurrentDictionary.argtypes = []
    cg.CGSessionCopyCurrentDictionary.restype = ctypes.c_void_p
    cf.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
    cf.CFStringCreateWithCString.restype = ctypes.c_void_p
    cf.CFDictionaryGetValue.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
    cf.CFDictionaryGetValue.restype = ctypes.c_void_p  # not owned: no CFRelease
    cf.CFGetTypeID.argtypes = [ctypes.c_void_p]
    cf.CFGetTypeID.restype = ctypes.c_ulong
    cf.CFBooleanGetTypeID.argtypes = []
    cf.CFBooleanGetTypeID.restype = ctypes.c_ulong
    cf.CFBooleanGetValue.argtypes = [ctypes.c_void_p]
    cf.CFBooleanGetValue.restype = ctypes.c_ubyte  # Boolean is unsigned char
    cf.CFNumberGetTypeID.argtypes = []
    cf.CFNumberGetTypeID.restype = ctypes.c_ulong
    cf.CFNumberGetValue.argtypes = [ctypes.c_void_p, ctypes.c_long, ctypes.c_void_p]
    cf.CFNumberGetValue.restype = ctypes.c_ubyte
    cf.CFRelease.argtypes = [ctypes.c_void_p]
    cf.CFRelease.restype = None

    d = cg.CGSessionCopyCurrentDictionary()
    if not d:
        return None
    key = cf.CFStringCreateWithCString(None, KEY, kCFStringEncodingUTF8)
    locked = False
    try:
        val = cf.CFDictionaryGetValue(d, key) if key else None
        if val:
            tid = cf.CFGetTypeID(val)
            if tid == cf.CFBooleanGetTypeID():
                locked = bool(cf.CFBooleanGetValue(val))
            elif tid == cf.CFNumberGetTypeID():
                num = ctypes.c_int64(0)
                if cf.CFNumberGetValue(val, kCFNumberSInt64Type, ctypes.byref(num)):
                    locked = num.value != 0
    finally:
        if key:
            cf.CFRelease(key)
        cf.CFRelease(d)
    return locked


def from_ioreg():
    """True/False from IOConsoleUsers for this uid, or None if ioreg fails."""
    try:
        data = plistlib.loads(subprocess.check_output(["ioreg", "-n", "Root", "-d1", "-a"]))
    except (OSError, subprocess.CalledProcessError, plistlib.InvalidFileException, ExpatError) as e:
        print(f"screen-locked: ioreg unreadable: {e}", file=sys.stderr)
        return None
    nodes = data if isinstance(data, list) else [data]
    users = [u for n in nodes if isinstance(n, dict) for u in n.get("IOConsoleUsers", [])]
    mine = [u for u in users if u.get("CGSSessionUserIDKey") == os.getuid()]
    return any(bool(u.get(KEY.decode())) for u in (mine or users))


def main():
    verbose = "--verbose" in sys.argv[1:]
    cgs = from_cgsession()
    locked = cgs if cgs is not None else from_ioreg()
    if verbose:
        io = from_ioreg()
        print(f"cgsession={cgs} ioreg={io} -> locked={bool(locked)}")
    sys.exit(0 if locked else 1)


if __name__ == "__main__":
    main()
