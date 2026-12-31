#!/usr/bin/env python3
# dxgi-budget.py
# Read-only DXGI video-memory budgets for every hardware adapter (Windows).
# Prints JSON by default (--text for humans). No admin, no imports beyond the
# stdlib.
#
# WHY THIS EXISTS
#   strata-dsv41's Windows HIP shim (ds4_hip_win_mem.cpp) reports
#       free = hipMemGetInfo.free - (card total - DXGI LOCAL budget)
#   so a card whose budget is taken by another process (the Qwen4 server holds
#   21.6 GiB of the RX 7900 XTX when it runs) looks like ~0 free to the engine.
#   budget >= dedicated means the card is whole; budget << dedicated means
#   another process is holding it. Measure before every dsv41 start.
#
# Usage:
#   python dxgi-budget.py            -> JSON array
#   python dxgi-budget.py --text     -> human table
# Exit code: 0 on success, 2 when no adapter could be queried.

import ctypes
import json
import sys
import uuid
from ctypes import wintypes as w

GIB = float(1 << 30)
HRESULT_ZERO = 0
DXGI_ADAPTER_FLAG_SOFTWARE = 0x2


class GUID(ctypes.Structure):
    _fields_ = [
        ("Data1", w.DWORD),
        ("Data2", w.WORD),
        ("Data3", w.WORD),
        ("Data4", ctypes.c_ubyte * 8),
    ]


def make_guid(text):
    u = uuid.UUID(text)
    g = GUID()
    g.Data1, g.Data2, g.Data3 = u.fields[0], u.fields[1], u.fields[2]
    for i, b in enumerate(u.bytes[8:]):
        g.Data4[i] = b
    return g


class LUID(ctypes.Structure):
    _fields_ = [("LowPart", w.DWORD), ("HighPart", w.LONG)]


class DXGI_ADAPTER_DESC1(ctypes.Structure):
    _fields_ = [
        ("Description", w.WCHAR * 128),
        ("VendorId", w.DWORD),
        ("DeviceId", w.DWORD),
        ("SubSysId", w.DWORD),
        ("Revision", w.DWORD),
        ("DedicatedVideoMemory", ctypes.c_size_t),
        ("DedicatedSystemMemory", ctypes.c_size_t),
        ("SharedSystemMemory", ctypes.c_size_t),
        ("AdapterLuid", LUID),
        ("Flags", w.DWORD),
    ]


class DXGI_QUERY_VIDEO_MEMORY_INFO(ctypes.Structure):
    _fields_ = [
        ("Budget", ctypes.c_uint64),
        ("CurrentUsage", ctypes.c_uint64),
        ("AvailableForReservation", ctypes.c_uint64),
        ("CurrentReservation", ctypes.c_uint64),
    ]


VT_QI = 0
VT_RELEASE = 2
VT_ENUM_ADAPTERS1 = 12      # IDXGIFactory1
VT_GET_DESC1 = 10           # IDXGIAdapter1
VT_GET_ADAPTER = 7          # IDXGIDevice::GetAdapter
VT_QUERY_VIDEO_MEMORY_INFO = 14  # IDXGIAdapter3::QueryVideoMemoryInfo

IID_IDXGIFACTORY1 = "770aae78-f26f-4dba-a829-253c83d1b387"
IID_IDXGIDEVICE = "54ec77fa-1377-44e6-8c32-88fd5f44c84c"
IID_IDXGIADAPTER3 = "645967a4-1392-4310-a798-8053ce3e93fd"


def vtable_fn(obj, index, restype, *argtypes):
    vtable = ctypes.cast(obj, ctypes.POINTER(ctypes.POINTER(ctypes.c_void_p))).contents
    proto = ctypes.WINFUNCTYPE(restype, ctypes.c_void_p, *argtypes)
    return proto(vtable[index])


def release(obj):
    vtable_fn(obj, VT_RELEASE, ctypes.c_ulong)(obj)


def adapter_luid(adapter):
    desc = DXGI_ADAPTER_DESC1()
    fn = vtable_fn(adapter, VT_GET_DESC1, ctypes.c_long, ctypes.POINTER(DXGI_ADAPTER_DESC1))
    if fn(adapter, ctypes.byref(desc)) != HRESULT_ZERO:
        return None
    return "%08x:%08x" % (desc.AdapterLuid.HighPart & 0xFFFFFFFF,
                          desc.AdapterLuid.LowPart & 0xFFFFFFFF)


def query_budget_via_device(adapter):
    """D3D11CreateDevice on this adapter (DriverType 0 = UNKNOWN lets the adapter pick
    the driver), then IDXGIDevice::GetAdapter -> IDXGIAdapter3::QueryVideoMemoryInfo
    (NodeIndex, MemorySegmentGroup = LOCAL(0), &info). Returns a dict or None."""
    d3d11 = ctypes.WinDLL("d3d11")
    create = d3d11.D3D11CreateDevice
    create.restype = ctypes.c_long
    create.argtypes = [ctypes.c_void_p, ctypes.c_uint, ctypes.c_void_p, ctypes.c_uint,
                       ctypes.c_void_p, ctypes.c_uint, ctypes.c_uint,
                       ctypes.POINTER(ctypes.c_void_p), ctypes.POINTER(ctypes.c_uint),
                       ctypes.POINTER(ctypes.c_void_p)]
    device = ctypes.c_void_p()
    hr = create(adapter, 0, None, 0, None, 0, 0x7, ctypes.byref(device), None, None)
    if hr != 0 or not device.value:
        return None
    try:
        dxgi_dev = ctypes.c_void_p()
        qi = vtable_fn(device, VT_QI, ctypes.c_long, ctypes.POINTER(GUID), ctypes.POINTER(ctypes.c_void_p))
        if qi(device, ctypes.byref(make_guid(IID_IDXGIDEVICE)), ctypes.byref(dxgi_dev)) != HRESULT_ZERO or not dxgi_dev.value:
            return None
        try:
            get_adapter = vtable_fn(dxgi_dev, VT_GET_ADAPTER, ctypes.c_long, ctypes.POINTER(ctypes.c_void_p))
            own = ctypes.c_void_p()
            if get_adapter(dxgi_dev, ctypes.byref(own)) != HRESULT_ZERO or not own.value:
                return None
            try:
                a3 = ctypes.c_void_p()
                qi3 = vtable_fn(own, VT_QI, ctypes.c_long, ctypes.POINTER(GUID), ctypes.POINTER(ctypes.c_void_p))
                if qi3(own, ctypes.byref(make_guid(IID_IDXGIADAPTER3)), ctypes.byref(a3)) != HRESULT_ZERO or not a3.value:
                    return None
                try:
                    qvmi = vtable_fn(a3, VT_QUERY_VIDEO_MEMORY_INFO, ctypes.c_long, ctypes.c_uint,
                                     ctypes.c_uint, ctypes.POINTER(DXGI_QUERY_VIDEO_MEMORY_INFO))
                    info = DXGI_QUERY_VIDEO_MEMORY_INFO()
                    if qvmi(a3, 0, 0, ctypes.byref(info)) != HRESULT_ZERO:
                        return None
                    return {
                        "budget_gib": round(info.Budget / GIB, 2),
                        "usage_gib": round(info.CurrentUsage / GIB, 2),
                        "reservation_gib": round(info.CurrentReservation / GIB, 2),
                        "available_for_reservation_gib": round(info.AvailableForReservation / GIB, 2),
                    }
                finally:
                    release(a3)
            finally:
                release(own)
        finally:
            release(dxgi_dev)
    finally:
        release(device)


def query_adapters():
    dxgi = ctypes.WinDLL("dxgi")
    factory = ctypes.c_void_p()
    create = dxgi.CreateDXGIFactory1
    create.restype = ctypes.c_long
    create.argtypes = [ctypes.POINTER(GUID), ctypes.POINTER(ctypes.c_void_p)]
    if create(ctypes.byref(make_guid(IID_IDXGIFACTORY1)), ctypes.byref(factory)) != HRESULT_ZERO or not factory.value:
        raise OSError("CreateDXGIFactory1 failed")
    enum = vtable_fn(factory, VT_ENUM_ADAPTERS1, ctypes.c_long, ctypes.c_uint,
                     ctypes.POINTER(ctypes.c_void_p))
    get_desc = None
    out = []
    index = 0
    while True:
        adapter = ctypes.c_void_p()
        if enum(factory, index, ctypes.byref(adapter)) != HRESULT_ZERO or not adapter.value:
            break
        index += 1
        try:
            desc = DXGI_ADAPTER_DESC1()
            if get_desc is None:
                get_desc = vtable_fn(adapter, VT_GET_DESC1, ctypes.c_long,
                                     ctypes.POINTER(DXGI_ADAPTER_DESC1))
            if get_desc(adapter, ctypes.byref(desc)) != HRESULT_ZERO:
                continue
            if desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE:
                continue
            name = "".join(ch for ch in desc.Description if ch != "\0").strip()
            if not name:
                continue
            rec = {
                "name": name,
                "luid": adapter_luid(adapter),
                "dedicated_gib": round(desc.DedicatedVideoMemory / GIB, 2),
                "shared_gib": round(desc.SharedSystemMemory / GIB, 2),
                "budget_gib": None,
                "usage_gib": None,
                "reservation_gib": None,
                "available_for_reservation_gib": None,
            }
            try:
                budget = query_budget_via_device(adapter)
            except Exception:  # noqa: BLE001 - one adapter's failure must not hide the others
                budget = None
            if budget:
                rec.update(budget)
            out.append(rec)
        finally:
            release(adapter)
    release(factory)
    return out


def main(argv):
    as_text = "--text" in argv
    try:
        adapters = query_adapters()
    except OSError as exc:
        if as_text:
            sys.stderr.write("dxgi-budget: %s\n" % exc)
        else:
            sys.stdout.write(json.dumps({"error": str(exc)}))
        return 2
    if not adapters:
        if as_text:
            sys.stderr.write("dxgi-budget: no hardware adapters found\n")
        else:
            sys.stdout.write("[]")
        return 2
    if not as_text:
        sys.stdout.write(json.dumps(adapters, indent=1))
        return 0
    print("DXGI adapters (LOCAL segment, GiB):")
    print("  %-28s %-19s %9s %9s %9s %9s %9s" % (
        "name", "luid", "dedicated", "shared", "budget", "usage", "availRes"))
    for a in adapters:
        print("  %-28s %-19s %9.2f %9.2f %9s %9s %9s" % (
            a["name"][:28], a["luid"], a["dedicated_gib"], a["shared_gib"],
            "n/a" if a["budget_gib"] is None else "%.2f" % a["budget_gib"],
            "n/a" if a["usage_gib"] is None else "%.2f" % a["usage_gib"],
            "n/a" if a["available_for_reservation_gib"] is None else "%.2f" % a["available_for_reservation_gib"]))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
