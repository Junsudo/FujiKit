#!/usr/bin/env python3
"""Connect to the camera with Fujifilm's own SDK, over WiFi.

This is the reference implementation, so what it does on the wire is by
definition the correct handshake. Run it with a packet capture going and the
protocol our Swift client has to speak stops being guesswork.

    python3 sdk_detect.py              # scan the local segment
    python3 sdk_detect.py 192.168.0.1  # or go straight at an address
"""
import ctypes
import os
import sys

SDK_DIR = "/Users/junsu/Downloads/SDK13410/REDISTRIBUTABLES/macOS/SDK_13400"
BUNDLE = os.path.join(SDK_DIR, "XAPI.bundle")

XSDK_COMPLETE = 0
IF_USB = 0x01
IF_WIFI_LOCAL = 0x10      # look for cameras on this subnet
IF_WIFI_IP = 0x20         # go to one address


class CameraList(ctypes.Structure):
    _pack_ = 1
    _fields_ = [
        ("strProduct", ctypes.c_char * 256),
        ("strSerialNo", ctypes.c_char * 256),
        ("strIPAddress", ctypes.c_char * 256),
        ("strFramework", ctypes.c_char * 256),
        ("bValid", ctypes.c_bool),
    ]


def load():
    # The SDK ships as a CFBundle; its executable is the dylib we need.
    exe = os.path.join(BUNDLE, "Contents/MacOS/XAPI")
    if not os.path.exists(exe):
        for root, _, files in os.walk(BUNDLE):
            for name in files:
                if name.startswith("XAPI"):
                    exe = os.path.join(root, name)
                    break
    print(f"loading {exe}")
    os.chdir(SDK_DIR)          # the SDK finds its FF00xxAPI bundles relative to cwd
    return ctypes.CDLL(exe)


def main():
    target = sys.argv[1] if len(sys.argv) > 1 else None
    sdk = load()

    rc = sdk.XSDK_Init(0)
    print(f"XSDK_Init → {rc}")
    if rc != XSDK_COMPLETE:
        return 1

    interface = IF_WIFI_IP if target else IF_WIFI_LOCAL
    ip = ctypes.c_char_p(target.encode() if target else None)
    count = ctypes.c_long(0)

    print(f"XSDK_Detect(interface=0x{interface:02x}, ip={target or '(local segment)'}) …")
    rc = sdk.XSDK_Detect(ctypes.c_long(interface), ip, None, ctypes.byref(count))
    print(f"XSDK_Detect → {rc}, cameras found: {count.value}")

    if rc != XSDK_COMPLETE:
        api = ctypes.c_long(0)
        err = ctypes.c_long(0)
        sdk.XSDK_GetErrorNumber(None, ctypes.byref(api), ctypes.byref(err))
        print(f"  error: api=0x{api.value:x} err={err.value}")

    for index in range(count.value):
        entry = CameraList()
        if hasattr(sdk, "XSDK_GetDeviceInfo"):
            pass
        # XSDK_Detect fills an internal list; the sample reads it back by index.
        try:
            rc2 = sdk.XSDK_GetCameraList(ctypes.c_long(index), ctypes.byref(entry))
            print(f"  [{index}] rc={rc2} {entry.strProduct} {entry.strIPAddress} {entry.strFramework}")
        except AttributeError:
            print(f"  [{index}] (no XSDK_GetCameraList export to read it back)")

    if count.value > 0:
        handle = ctypes.c_void_p()
        mode = ctypes.c_long(0)
        rc = sdk.XSDK_OpenEx(ctypes.c_long(0), ctypes.byref(handle),
                             ctypes.byref(mode), None)
        print(f"XSDK_OpenEx → {rc}, mode={mode.value}")
        if rc == XSDK_COMPLETE:
            print("CONNECTED over WiFi with the official SDK")
            sdk.XSDK_Close(handle)

    sdk.XSDK_Exit()
    return 0


if __name__ == "__main__":
    sys.exit(main())
