#!/usr/bin/env python3
"""Windows / monitors / capture / reference resolution / activation / launching
for the Basalt voice sidecar (2026-12-15 backend agent - the VISION feature).

The voice companion can LOOK at the user's screens:

  enumerate_monitors()   -> [{index, left, top, width, height, primary}] via
                           EnumDisplayMonitors + GetMonitorInfoW (real physical
                           pixels - the process is DPI-aware FIRST, see below).
                           index: primary = 1, others ordered by (left, top).
  enumerate_windows()    -> [{hwnd, title, pid, process, rect:{l,t,w,h},
                           monitorIndex, foreground, minimized}] via EnumWindows
                           (visible + non-empty title + non-zero rect; cloaked
                           and shell-chrome windows skipped; process name via
                           QueryFullProcessImageNameW). Sorted foreground-first.
  capture_window(hwnd)   -> PrintWindow(PW_RENDERFULLCONTENT) into a memory DC
                           (works WITHOUT focusing/activating the window),
                           GDI HALFTONE downscale, JPEG via Pillow (stdlib PNG
                           encoder fallback when Pillow is absent).
  capture_monitor(idx)   -> BitBlt over the monitor rect from the screen DC
                           (negative coordinates / multi-monitor safe).
  resolve_target(ref)    -> "monitor 2" / "second monitor" / "left screen" ->
                           a monitor; otherwise fuzzy window-title/process
                           matching (normalized substring exact wins,
                           difflib ratio >= 0.5); ambiguous -> top candidates
                           so the model can pick/ask; nothing -> {ok:false}
                           WITH the window list so the model can ask.
                           ref omitted -> the FOREGROUND window.
  activate(ref)          -> restore (SW_RESTORE) + bring to front via
                           AttachThreadInput + SetForegroundWindow +
                           BringWindowToTop, VERIFIED with GetForegroundWindow;
                           ALT-tap fallback. NOTE: the companion's overlay is
                           TopMost - an activated window lands BENEATH it in
                           Z-order (expected; the user can still see/interact).
  open_app(name)         -> (1) a running window matching the name -> ACTIVATE
                           it instead; (2) URL -> ShellExecuteW; (3) registry
                           App Paths (HKLM + HKCU); (4) Start Menu .lnk search
                           (fuzzy); (5) PATH executables. Returns
                           {ok, how, target, pid?} (pid best-effort).

DPI AWARENESS IS SET AT MODULE IMPORT (SetProcessDpiAwarenessContext
PER_MONITOR_AWARE_V2, guarded): without it the monitor rects / BitBlt /
GetWindowRect results are VIRTUALIZED on scaled displays and every capture
would be wrong. The sidecar is a fresh process, so this always succeeds; if
the call fails we degrade to SetProcessDPIAware and then to nothing.

Every public function returns a structured dict ({"ok": False, "error": ...}
on any failure) and NEVER raises into the HTTP layer.

Standalone diagnostics (pattern: voice\\sessions.py CLI):
  python screens.py monitors
  python screens.py windows
  python screens.py look [<ref>] [--save <path>] [--max-side N]
  python screens.py activate <ref>
  python screens.py open <name>
  python screens.py foreground
"""

import base64
import ctypes
import ctypes.wintypes as wt
import difflib
import io
import os
import re
import sys
import time

# ---------- DPI awareness FIRST (before any rect query) ----------
def _set_dpi_awareness():
    """PER_MONITOR_AWARE_V2 (-4); fall back to system DPI awareness.

    This Windows build's shcore.dll does NOT export the name
    SetProcessDpiAwarenessContext (only ordinals; probed 2026-12-15), but
    user32.dll re-exports it - try user32 first, then shcore by name.
    """
    for dll_name in ("user32", "shcore"):
        try:
            fn = getattr(ctypes.windll[dll_name],
                         "SetProcessDpiAwarenessContext", None)
            if fn is None:
                continue
            fn.argtypes = [ctypes.c_void_p]
            fn.restype = ctypes.c_long
            if fn(ctypes.c_void_p(-4).value):
                return "per-monitor-v2"
        except Exception:
            pass
    try:
        if ctypes.windll.user32.SetProcessDPIAware():
            return "system"
    except Exception:
        pass
    return "none"

DPI_AWARENESS = _set_dpi_awareness()

user32 = ctypes.windll.user32
gdi32 = ctypes.windll.gdi32
kernel32 = ctypes.windll.kernel32
shell32 = ctypes.windll.shell32
try:
    dwmapi = ctypes.windll.dwmapi
except Exception:                                     # pragma: no cover
    dwmapi = None


def _configure_api():
    """64-bit-safe restypes/argtypes (default c_int truncates handles)."""
    H, HDC, HBITMAP, HWND = wt.HANDLE, wt.HDC, wt.HBITMAP, wt.HWND
    B, BOOL, DWORD = wt.BOOL, wt.BOOL, wt.DWORD
    for dll, specs in (
        (user32, [
            ("GetDC", [HWND], HDC), ("ReleaseDC", [HWND, HDC], B),
            ("GetWindowDC", [HWND], HDC), ("PrintWindow", [HWND, HDC, DWORD], B),
            ("GetForegroundWindow", [], HWND),
            ("IsWindowVisible", [HWND], BOOL), ("IsIconic", [HWND], BOOL),
            ("GetWindowRect", [HWND, ctypes.POINTER(wt.RECT)], BOOL),
            ("GetClientRect", [HWND, ctypes.POINTER(wt.RECT)], BOOL),
            ("ShowWindow", [HWND, ctypes.c_int], ctypes.c_int),
            ("SetForegroundWindow", [HWND], BOOL),
            ("BringWindowToTop", [HWND], BOOL),
            ("AttachThreadInput", [DWORD, DWORD, BOOL], BOOL),
            ("keybd_event", [ctypes.c_ubyte, ctypes.c_ubyte, DWORD,
                             ctypes.c_size_t], None),
            ("EnumWindows", [ctypes.c_void_p, ctypes.c_ssize_t], BOOL),
            ("EnumDisplayMonitors", [HDC, ctypes.c_void_p, ctypes.c_void_p,
                                     ctypes.c_ssize_t], BOOL),
            ("GetWindowTextW", [HWND, ctypes.c_wchar_p, ctypes.c_int], ctypes.c_int),
            ("GetWindowTextLengthW", [HWND], ctypes.c_int),
            ("GetClassNameW", [HWND, ctypes.c_wchar_p, ctypes.c_int], ctypes.c_int),
            ("GetWindowThreadProcessId", [HWND, ctypes.POINTER(DWORD)], DWORD),
            ("GetMonitorInfoW", [wt.HMONITOR, ctypes.c_void_p], BOOL),
        ]),
        (gdi32, [
            ("CreateCompatibleDC", [HDC], HDC), ("DeleteDC", [HDC], BOOL),
            ("CreateCompatibleBitmap", [HDC, ctypes.c_int, ctypes.c_int], HBITMAP),
            ("SelectObject", [HDC, HBITMAP], HBITMAP),
            ("BitBlt", [HDC, ctypes.c_int, ctypes.c_int, ctypes.c_int,
                        ctypes.c_int, HDC, ctypes.c_int, ctypes.c_int,
                        DWORD], BOOL),
            ("StretchBlt", [HDC, ctypes.c_int, ctypes.c_int, ctypes.c_int,
                            ctypes.c_int, HDC, ctypes.c_int, ctypes.c_int,
                            ctypes.c_int, ctypes.c_int, DWORD], BOOL),
            ("SetStretchBltMode", [HDC, ctypes.c_int], ctypes.c_int),
            ("GetDIBits", [HDC, HBITMAP, wt.UINT, ctypes.c_int,
                           ctypes.c_void_p, ctypes.c_void_p, wt.UINT],
             ctypes.c_int),
            ("DeleteObject", [HBITMAP], BOOL),
        ]),
        (kernel32, [
            ("OpenProcess", [DWORD, BOOL, DWORD], H),
            ("CloseHandle", [H], BOOL),
            ("QueryFullProcessImageNameW", [H, DWORD, ctypes.c_wchar_p,
                                            ctypes.POINTER(DWORD)], BOOL),
            ("GetCurrentThreadId", [], DWORD),
            ("CreateToolhelp32Snapshot", [DWORD, DWORD], H),
            ("Process32FirstW", [H, ctypes.c_void_p], BOOL),
            ("Process32NextW", [H, ctypes.c_void_p], BOOL),
        ]),
        (shell32, [("ShellExecuteW", [HWND, ctypes.c_wchar_p, ctypes.c_wchar_p,
                                      ctypes.c_wchar_p, ctypes.c_wchar_p,
                                      ctypes.c_int], wt.HINSTANCE)]),
    ):
        for name, argtypes, restype in specs:
            try:
                fn = getattr(dll, name)
                fn.argtypes = argtypes
                if restype is not None:
                    fn.restype = restype
            except Exception:
                pass
    if dwmapi is not None:
        try:
            dwmapi.DwmGetWindowAttribute.argtypes = [HWND, DWORD,
                                                     ctypes.c_void_p, DWORD]
            dwmapi.DwmGetWindowAttribute.restype = ctypes.c_long  # HRESULT
        except Exception:
            pass

_configure_api()

# ---------- constants ----------
PW_RENDERFULLCONTENT = 2
SW_RESTORE = 9
SW_SHOWNOACTIVATE = 7
VK_MENU = 0x12
KEYEVENTF_KEYUP = 0x0002
DWMWA_CLOAKED = 14
MONITORINFOF_PRIMARY = 1
SRCCOPY = 0x00CC0020
HALFTONE = 4
PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
TH32CS_SNAPPROCESS = 2

# Shell chrome to skip in enumerate_windows (class names / titles).
SKIP_CLASSES = {
    "Shell_TrayWnd", "Shell_SecondaryTrayWnd", "Program Manager",
    "MultitagingView", "XamlExplorerHostIslandWindow", "ForegroundStaging",
    "CoreShellDialog", "DockArrange", "DropWrapper", "GamerOverlayIcon",
}
SKIP_TITLES = {"Program Manager", "Windows default lock screen",
               "Windows Security", "Notification Chrome"}

# Window-list / candidate caps (tool-result budget friendliness).
WINDOW_LIST_CAP = 25
CANDIDATE_CAP = 5

_FUZZY_THRESHOLD = 0.5

# Monitor-reference parsing: words -> ordinal.
_ORDINALS = {
    "first": 1, "1": 1, "one": 1,
    "second": 2, "2": 2, "2nd": 2, "two": 2, "secondary": 2,
    "third": 3, "3": 3, "3rd": 3, "three": 3,
    "fourth": 4, "4": 4, "four": 4,
    "fifth": 5, "5": 5, "five": 5,
}

# ---------------------------------------------------------------- monitors
class _MONITORINFOEX(ctypes.Structure):
    _fields_ = [("cbSize", wt.DWORD), ("rcMonitor", wt.RECT),
                ("rcWork", wt.RECT), ("dwFlags", wt.DWORD),
                ("szDevice", ctypes.c_wchar * 32)]

_MONITORENUMPROC = ctypes.WINFUNCTYPE(
    wt.BOOL, wt.HMONITOR, wt.HDC, ctypes.POINTER(wt.RECT), wt.LPARAM)


def enumerate_monitors():
    """[{index, left, top, width, height, primary, label}] - physical pixels.

    index: primary = 1; the others ordered by (left, top) -> 2, 3, ...
    """
    try:
        found = []

        @ctypes.WINFUNCTYPE(wt.BOOL, wt.HMONITOR, wt.HDC,
                            ctypes.POINTER(wt.RECT), wt.LPARAM)
        def cb(hmon, _hdc, _lprect, _lparam):
            info = _MONITORINFOEX()
            info.cbSize = ctypes.sizeof(info)
            if user32.GetMonitorInfoW(wt.HMONITOR(hmon), ctypes.byref(info)):
                found.append({
                    "left": info.rcMonitor.left, "top": info.rcMonitor.top,
                    "width": info.rcMonitor.right - info.rcMonitor.left,
                    "height": info.rcMonitor.bottom - info.rcMonitor.top,
                    "primary": bool(info.dwFlags & MONITORINFOF_PRIMARY),
                    "device": info.szDevice,
                })
            return True

        user32.EnumDisplayMonitors(None, None, cb, 0)
        primary = [m for m in found if m["primary"]] or found[:1]
        others = sorted((m for m in found if not m["primary"]),
                        key=lambda m: (m["left"], m["top"]))
        # index: primary = 1, the others ordered by (left, top); de-duped.
        ordered = []
        seen_ids = set()
        for m in primary + others:
            key = (m["left"], m["top"], m["width"], m["height"])
            if key not in seen_ids:
                seen_ids.add(key)
                ordered.append(m)
        out = []
        for i, m in enumerate(ordered, 1):
            out.append({
                "index": i, "left": m["left"], "top": m["top"],
                "width": m["width"], "height": m["height"],
                "primary": m["primary"], "label": _monitor_label(i, m, out),
            })
        return out
    except Exception as exc:
        return {"ok": False, "error": f"{type(exc).__name__}: {exc}"}


def _monitor_label(index: int, mon: dict, all_mons) -> str:
    if mon.get("primary"):
        return f"monitor {index} (primary)"
    # position relative to the primary
    prim = next((m for m in all_mons if m.get("primary")), None)
    if prim is None:
        prim = all_mons[0] if all_mons else mon
    pl, pr = prim["left"], prim["left"] + prim["width"]
    ml, mr = mon["left"], mon["left"] + mon["width"]
    if mr <= pl + 40:                      # fully left of the primary
        return f"monitor {index} (left screen)"
    if ml >= pr - 40:                      # fully right of the primary
        return f"monitor {index} (right screen)"
    return f"monitor {index} (secondary)"


def _monitor_by_index(index):
    for m in enumerate_monitors():
        if isinstance(m, dict) and m.get("index") == index:
            return m
    return None


# ---------------------------------------------------------------- windows
PROC_NAME_CACHE = {}
_FOREGROUND_PID_CACHE = {"at": 0.0, "pid": None}


def _process_name(pid: int) -> str:
    name = PROC_NAME_CACHE.get(pid)
    if name is not None:
        return name
    out = ""
    try:
        h = kernel32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, int(pid))
        if h:
            try:
                buf = ctypes.create_unicode_buffer(512)
                size = wt.DWORD(512)
                if kernel32.QueryFullProcessImageNameW(
                        wt.HANDLE(h), 0, buf, ctypes.byref(size)):
                    out = os.path.basename(buf.value)
            finally:
                kernel32.CloseHandle(wt.HANDLE(h))
    except Exception:
        pass
    if out:
        PROC_NAME_CACHE[pid] = out
    return out


def _is_cloaked(hwnd) -> bool:
    if dwmapi is None:
        return False
    try:
        val = wt.DWORD()
        hr = dwmapi.DwmGetWindowAttribute(wt.HWND(hwnd), DWMWA_CLOAKED,
                                          ctypes.byref(val), ctypes.sizeof(val))
        return hr == 0 and val.value != 0
    except Exception:
        return False


def _window_title(hwnd) -> str:
    try:
        n = user32.GetWindowTextLengthW(wt.HWND(hwnd))
        buf = ctypes.create_unicode_buffer(n + 1)
        user32.GetWindowTextW(wt.HWND(hwnd), buf, n + 1)
        return buf.value
    except Exception:
        return ""


def _window_class(hwnd) -> str:
    try:
        buf = ctypes.create_unicode_buffer(256)
        user32.GetClassNameW(wt.HWND(hwnd), buf, 256)
        return buf.value
    except Exception:
        return ""


def _window_rect(hwnd):
    r = wt.RECT()
    user32.GetWindowRect(wt.HWND(hwnd), ctypes.byref(r))
    return {"l": r.left, "t": r.top,
            "w": r.right - r.left, "h": r.bottom - r.top}


def _rect_overlap(a, b) -> int:
    ow = min(a["l"] + a["w"], b["l"] + b["w"]) - max(a["l"], b["l"])
    oh = min(a["t"] + a["h"], b["t"] + b["h"]) - max(a["t"], b["t"])
    return max(0, ow) * max(0, oh)


def enumerate_windows():
    """Visible, titled, non-cloaked, non-shell top-level windows.

    [{hwnd, title, pid, process, rect:{l,t,w,h}, monitorIndex, foreground,
      minimized}] sorted foreground-first, then by title. Never raises.
    """
    try:
        fg_hwnd = user32.GetForegroundWindow()
        mon_list = enumerate_monitors()
        mons = mon_list if isinstance(mon_list, list) else []
        out = []

        @ctypes.WINFUNCTYPE(wt.BOOL, wt.HWND, wt.LPARAM)
        def cb(hwnd, _lparam):
            try:
                if not user32.IsWindowVisible(wt.HWND(hwnd)):
                    return True
                if _is_cloaked(hwnd):
                    return True
                title = _window_title(hwnd)
                if not title.strip():
                    return True
                if title.strip() in SKIP_TITLES:
                    return True
                cls = _window_class(hwnd)
                if cls in SKIP_CLASSES:
                    return True
                rect = _window_rect(hwnd)
                if rect["w"] <= 0 or rect["h"] <= 0:
                    return True
                pid = wt.DWORD()
                user32.GetWindowThreadProcessId(wt.HWND(hwnd), ctypes.byref(pid))
                if not pid.value:
                    return True
                proc = _process_name(pid.value)
                # best-overlap monitor
                mon_index = None
                best = 0
                for m in mons:
                    ov = _rect_overlap(
                        rect, {"l": m["left"], "t": m["top"],
                               "w": m["width"], "h": m["height"]})
                    if ov > best:
                        best = ov
                        mon_index = m["index"]
                out.append({
                    "hwnd": int(hwnd), "title": title.strip(),
                    "pid": int(pid.value), "process": proc, "rect": rect,
                    "monitorIndex": mon_index,
                    "foreground": int(hwnd) == int(fg_hwnd),
                    "minimized": bool(user32.IsIconic(wt.HWND(hwnd))),
                })
            except Exception:
                pass
            return True

        user32.EnumWindows(cb, 0)
        out.sort(key=lambda w: (not w["foreground"], w["title"].lower()))
        return out
    except Exception as exc:
        return {"ok": False, "error": f"{type(exc).__name__}: {exc}"}


def foreground_window():
    """The foreground window record (or None) - cheap, no enumeration."""
    try:
        hwnd = user32.GetForegroundWindow()
        if not hwnd:
            return None
        title = _window_title(hwnd)
        pid = wt.DWORD()
        user32.GetWindowThreadProcessId(wt.HWND(hwnd), ctypes.byref(pid))
        proc = _process_name(pid.value) if pid.value else ""
        return {"hwnd": int(hwnd), "title": title, "pid": int(pid.value),
                "process": proc, "minimized": bool(user32.IsIconic(wt.HWND(hwnd)))}
    except Exception:
        return None


# ---------------------------------------------------------------- capture
class _BITMAPINFOHEADER(ctypes.Structure):
    _fields_ = [("biSize", wt.UINT), ("biWidth", wt.LONG),
                ("biHeight", wt.LONG), ("biPlanes", wt.USHORT),
                ("biBitCount", wt.USHORT), ("biCompression", wt.UINT),
                ("biSizeImage", wt.UINT), ("biXPelsPerMeter", wt.LONG),
                ("biYPelsPerMeter", wt.LONG), ("biClrUsed", wt.UINT),
                ("biClrImportant", wt.UINT)]


def _read_dib(hdc, hbmp, w, h):
    """Top-down 32-bit BGRA bytes of a memory-DC bitmap.

    biPlanes MUST be 1: GetDIBits silently fails (returns 0) otherwise and
    the buffer stays zeroed - the pre-existing server.py capture shipped
    with that bug (its PNGs were black) 2026-12-15.
    """
    bmi = _BITMAPINFOHEADER()
    bmi.biSize = ctypes.sizeof(bmi)
    bmi.biWidth = w
    bmi.biHeight = -h                   # top-down
    bmi.biPlanes = 1
    bmi.biBitCount = 32
    buf = ctypes.create_string_buffer(w * h * 4)
    n = gdi32.GetDIBits(wt.HDC(hdc), wt.HBITMAP(hbmp), 0, h, buf,
                        ctypes.byref(bmi), 0)   # DIB_RGB_COLORS
    if n <= 0:
        raise OSError(f"GetDIBits failed (n={n})")
    return buf.raw


def _stretch_downscale(hdc_ref_dc, w, h, cw, ch):
    """StretchBlt (HALFTONE) w x h -> cw x ch; returns (dc, bmp, cw, ch)."""
    hdc_small = gdi32.CreateCompatibleDC(wt.HDC(hdc_ref_dc))
    hbmp_small = gdi32.CreateCompatibleBitmap(wt.HDC(hdc_ref_dc), cw, ch)
    gdi32.SelectObject(wt.HDC(hdc_small), wt.HBITMAP(hbmp_small))
    gdi32.SetStretchBltMode(wt.HDC(hdc_small), HALFTONE)
    gdi32.StretchBlt(wt.HDC(hdc_small), 0, 0, cw, ch,
                     wt.HDC(hdc_ref_dc), 0, 0, w, h, SRCCOPY)
    return hdc_small, hbmp_small


def _encode_bgra(w: int, h: int, bgra: bytes, quality: int = 82):
    """(w,h,BGRA) -> {data, mime} - JPEG via Pillow, stdlib PNG fallback."""
    try:
        from PIL import Image
        import numpy as np
        arr = np.frombuffer(bgra, dtype=np.uint8).reshape(h, w, 4)[:, :, [2, 1, 0]]
        img = Image.fromarray(arr)          # RGB inferred (mode arg deprecated)
        bio = io.BytesIO()
        img.save(bio, "JPEG", quality=quality, optimize=True)
        return bio.getvalue(), "image/jpeg"
    except ImportError:
        pass
    except Exception:
        pass
    # stdlib fallback: PNG (no Pillow)
    try:
        import numpy as np
        arr = np.frombuffer(bgra, dtype=np.uint8).reshape(h, w, 4)[:, :, [2, 1, 0]]
        rgb = arr
    except ImportError:
        rgb = bytearray()
        for i in range(0, len(bgra), 4):        # BGRA -> RGB
            rgb += bgra[i + 2:i + 3] + bgra[i + 1:i + 2] + bgra[i:i + 1]
        rgb = bytes(rgb)
    return _png_encode(w, h, rgb), "image/png"


def _png_encode(w: int, h: int, rgb: bytes) -> bytes:
    """Minimal stdlib PNG encoder (RGB8, filter byte 0 rows, zlib)."""
    import struct
    import zlib

    def chunk(tag: bytes, data: bytes) -> bytes:
        c = tag + data
        return (struct.pack(">I", len(data)) + c
                + struct.pack(">I", zlib.crc32(c) & 0xFFFFFFFF))

    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    stride = 1 + w * 3
    raw = bytearray()
    for y in range(h):
        raw += b"\x00"
        raw += rgb[y * w * 3:(y + 1) * w * 3]
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr)
            + chunk(b"IDAT", __import__("zlib").compress(bytes(raw), 6))
            + chunk(b"IEND", b""))


def capture_window(hwnd=None, max_side: int = 1280, quality: int = 82) -> dict:
    """PrintWindow the window into a memory DC (NO focus change) -> image.

    hwnd omitted -> the foreground window. A minimized window is shown with
    SW_SHOWNOACTIVATE (visible again WITHOUT stealing focus). Downscaled so
    the long side <= max_side (GDI HALFTONE), then JPEG (Pillow) or PNG.
    Returns {ok, label, title, width, height, data, mime, scale} - data is
    the encoded bytes. Never raises.
    """
    try:
        if not hwnd:
            hwnd = user32.GetForegroundWindow()
        if not hwnd:
            return {"ok": False, "error": "no window to capture"}
        hwnd_i = int(hwnd)
        title = _window_title(hwnd)
        if user32.IsIconic(wt.HWND(hwnd_i)):
            user32.ShowWindow(wt.HWND(hwnd_i), SW_SHOWNOACTIVATE)
            time.sleep(0.12)
        rect = _window_rect(hwnd_i)
        w, h = rect["w"], rect["h"]
        if w <= 0 or h <= 0:
            return {"ok": False, "error": f"empty window rect {rect}",
                    "title": title}
        scale = min(1.0, max_side / float(max(w, h)))
        cw, ch = max(1, int(w * scale)), max(1, int(h * scale))
        hdc_win = user32.GetWindowDC(wt.HWND(hwnd_i))
        if not hdc_win:
            return {"ok": False, "error": "GetWindowDC failed", "title": title}
        try:
            hdc_full = gdi32.CreateCompatibleDC(wt.HDC(hdc_win))
            hbmp_full = gdi32.CreateCompatibleBitmap(wt.HDC(hdc_win), w, h)
            gdi32.SelectObject(wt.HDC(hdc_full), wt.HBITMAP(hbmp_full))
            user32.PrintWindow(wt.HWND(hwnd_i), wt.HDC(hdc_full),
                               PW_RENDERFULLCONTENT)
            if scale != 1.0:
                hdc_s, hbmp_s = _stretch_downscale(hdc_full, w, h, cw, ch)
            else:
                hdc_s, hbmp_s = hdc_full, hbmp_full
            bgra = _read_dib(hdc_s, hbmp_s, cw, ch)
            gdi32.DeleteObject(wt.HBITMAP(hbmp_s))
            gdi32.DeleteDC(wt.HDC(hdc_s))
            if (hdc_s, hbmp_s) != (hdc_full, hbmp_full):
                gdi32.DeleteObject(wt.HBITMAP(hbmp_full))
                gdi32.DeleteDC(wt.HDC(hdc_full))
        finally:
            user32.ReleaseDC(wt.HWND(hwnd_i), wt.HDC(hdc_win))
        data, mime = _encode_bgra(cw, ch, bgra, quality)
        proc = _process_name(_window_pid(hwnd_i))
        label = title if not proc else f"{title} ({proc})"
        return {"ok": True, "label": label, "title": title, "hwnd": hwnd_i,
                "width": cw, "height": ch, "scale": scale,
                "data": data, "mime": mime, "bytes": len(data)}
    except Exception as exc:
        return {"ok": False, "error": f"{type(exc).__name__}: {exc}"}


def _window_pid(hwnd) -> int:
    pid = wt.DWORD()
    user32.GetWindowThreadProcessId(wt.HWND(hwnd), ctypes.byref(pid))
    return int(pid.value)


def capture_monitor(monitor=None, max_side: int = 1280, quality: int = 82) -> dict:
    """BitBlt a monitor rect from the screen DC -> image (negative coords OK).

    monitor: an index from enumerate_monitors() or a dict with
    {left, top, width, height}. Never raises.
    """
    try:
        if isinstance(monitor, dict) and "left" in monitor:
            rect = {"left": monitor["left"], "top": monitor["top"],
                    "width": monitor["width"], "height": monitor["height"]}
            idx = monitor.get("index")
            label = monitor.get("label") or (
                f"monitor {idx}" if idx else "monitor")
        else:
            m = _monitor_by_index(int(monitor))
            if not m:
                return {"ok": False, "error": f"unknown monitor {monitor!r}"}
            rect = {"left": m["left"], "top": m["top"],
                    "width": m["width"], "height": m["height"]}
            idx, label = m["index"], m["label"]
        w, h = rect["width"], rect["height"]
        if w <= 0 or h <= 0:
            return {"ok": False, "error": f"empty monitor rect {rect}"}
        scale = min(1.0, max_side / float(max(w, h)))
        cw, ch = max(1, int(w * scale)), max(1, int(h * scale))
        screen_dc = user32.GetDC(None)
        if not screen_dc:
            return {"ok": False, "error": "GetDC(screen) failed"}
        try:
            hdc = gdi32.CreateCompatibleDC(wt.HDC(screen_dc))
            hbmp = gdi32.CreateCompatibleBitmap(wt.HDC(screen_dc), w, h)
            gdi32.SelectObject(wt.HDC(hdc), wt.HBITMAP(hbmp))
            gdi32.BitBlt(wt.HDC(hdc), 0, 0, w, h, wt.HDC(screen_dc),
                         rect["left"], rect["top"], SRCCOPY)
            if scale != 1.0:
                hdc_s, hbmp_s = _stretch_downscale(hdc, w, h, cw, ch)
            else:
                hdc_s, hbmp_s = hdc, hbmp
            bgra = _read_dib(hdc_s, hbmp_s, cw, ch)
            gdi32.DeleteObject(wt.HBITMAP(hbmp_s))
            gdi32.DeleteDC(wt.HDC(hdc_s))
            if (hdc_s, hbmp_s) != (hdc, hbmp):
                gdi32.DeleteObject(wt.HBITMAP(hbmp))
                gdi32.DeleteDC(wt.HDC(hdc))
        finally:
            user32.ReleaseDC(None, wt.HDC(screen_dc))
        data, mime = _encode_bgra(cw, ch, bgra, quality)
        return {"ok": True, "label": label, "monitorIndex": idx,
                "width": cw, "height": ch, "scale": scale,
                "data": data, "mime": mime, "bytes": len(data)}
    except Exception as exc:
        return {"ok": False, "error": f"{type(exc).__name__}: {exc}"}


def image_base64(cap: dict, max_side: int = 480, quality: int = 70) -> dict:
    """Smaller DISPLAY variant of a capture (for the SSE thumbnail).

    {ok, b64, mime, w, h} - Pillow JPEG thumbnail when available; otherwise
    the original bytes unchanged (still bounded by the capture's max_side).
    """
    try:
        if not cap.get("ok"):
            return {"ok": False, "error": cap.get("error", "capture failed")}
        if max(cap["width"], cap["height"]) <= max_side:
            return {"ok": True,
                    "b64": base64.b64encode(cap["data"]).decode(),
                    "mime": cap["mime"], "w": cap["width"], "h": cap["height"]}
        from PIL import Image
        img = Image.open(io.BytesIO(cap["data"]))
        scale = max_side / float(max(img.width, img.height))
        img = img.resize((max(1, int(img.width * scale)),
                          max(1, int(img.height * scale))), Image.LANCZOS)
        bio = io.BytesIO()
        fmt = "JPEG" if cap["mime"] == "image/jpeg" else "PNG"
        img.save(bio, fmt, quality=quality)
        return {"ok": True, "b64": base64.b64encode(bio.getvalue()).decode(),
                "mime": ("image/jpeg" if fmt == "JPEG" else "image/png"),
                "w": img.width, "h": img.height}
    except Exception as exc:
        return {"ok": False, "error": f"{type(exc).__name__}: {exc}"}


# ------------------------------------------------------- reference resolution
def _norm(s: str) -> str:
    s = (s or "").lower()
    s = re.sub(r"[^a-z0-9]+", " ", s)
    return " ".join(s.split())


_STOP_TOKENS = {"the", "my", "that", "this", "a", "an", "on", "in", "front",
                "window", "windows", "app", "application", "their", "of",
                "for", "with", "is", "are"}


def _fuzzy_score(needle: str, hay: str) -> float:
    """Normalized substring match wins (0.9/1.0); content-token subset 0.9;
    else difflib ratio GATED on token overlap.

    The gate (2026-12-15, found by the vision harness): a fuzzy hit with no
    substring relation and no shared >=3-char token is capped below the
    accept threshold - without it 'mspaint' matched the 'Playing ATM' window
    at 0.67 and 'wordpad' matched Notepad++ at 0.57.
    """
    n, h = _norm(needle), _norm(hay)
    if not n or not h:
        return 0.0
    if n == h:
        return 1.0
    if n in h or h in n:
        return 0.9
    ht = set(h.split())
    nt_c = {t for t in n.split() if t not in _STOP_TOKENS and len(t) >= 2}
    if nt_c and nt_c <= ht:
        return 0.9
    ratio = difflib.SequenceMatcher(None, n, h).ratio()
    nt = {t for t in n.split() if len(t) >= 3}
    ht3 = {t for t in ht if len(t) >= 3}
    if nt and ht3 and not (nt & ht3):
        return min(ratio, 0.49)
    return ratio


def _parse_monitor_ref(text: str):
    """'monitor 2' / 'second monitor' / 'left screen' / 'both monitors' ->
    a monitor selector dict, or None when the text is not a monitor ref."""
    t = _norm(text)
    if not t:
        return None
    words = t.split()
    if not any(w in ("monitor", "monitors", "screen", "screens", "display",
                     "displays") for w in words):
        return None
    if words[0] in ("both", "all", "every") or "both" in words or "all" in words:
        return {"kind": "all"}
    if "primary" in words or "main" in words or "first" in words:
        return {"kind": "index", "index": 1}
    # "Nth monitor" / "monitor N" / "screen N"
    for i, w in enumerate(words):
        if w in _ORDINALS:
            return {"kind": "index", "index": _ORDINALS[w]}
    # left/right relative to the primary
    if "left" in words:
        return {"kind": "side", "side": "left"}
    if "right" in words:
        return {"kind": "side", "side": "right"}
    return None


def resolve_target(ref=None) -> dict:
    """Resolve a user reference to a window or a monitor.

    ref omitted/empty -> the FOREGROUND window.
    Monitor syntax   -> {ok, kind:"monitor", monitorIndex, label, candidates}.
                         ("all" -> monitorIndex None + all=True)
    Otherwise fuzzy window matching (normalized substring wins; difflib
    ratio >= 0.5); ambiguous -> top candidates; none -> {ok:false} WITH the
    window list so the model can ask.
    """
    try:
        wins = enumerate_windows()
        if not isinstance(wins, list):
            return {"ok": False, "error": wins.get("error", "no windows")}
        ref_s = (str(ref) if ref is not None else "").strip()
        if not ref_s:
            fg = next((w for w in wins if w["foreground"]), None)
            if fg:
                return {"ok": True, "kind": "window", "hwnd": fg["hwnd"],
                        "title": fg["title"], "process": fg["process"],
                        "monitorIndex": fg["monitorIndex"],
                        "label": _window_label(fg), "candidates": []}
            return {"ok": False, "error": "no foreground window",
                    "windows": _brief_windows(wins)}
        mon_ref = _parse_monitor_ref(ref_s)
        if mon_ref is not None:
            return _resolve_monitor(mon_ref)
        # fuzzy window match
        scored = []
        for w in wins:
            s_t = _fuzzy_score(ref_s, w["title"])
            s_p = _fuzzy_score(ref_s, w["process"].rsplit(".", 1)[0]) * 0.95
            s = max(s_t, s_p)
            if s >= _FUZZY_THRESHOLD:
                scored.append((s, w))
        scored.sort(key=lambda t: -t[0])
        cands = [{"hwnd": w["hwnd"], "title": w["title"],
                  "process": w["process"], "score": round(s, 2)}
                 for s, w in scored[:CANDIDATE_CAP]]
        if not scored:
            return {"ok": False,
                    "error": f"no window matches {ref_s!r}",
                    "candidates": cands, "windows": _brief_windows(wins)}
        best_s, best_w = scored[0]
        second_s = scored[1][0] if len(scored) > 1 else 0.0
        exact = (best_s >= 0.9)
        ambiguous = (not exact) and (second_s >= best_s - 0.12)
        if ambiguous:
            return {"ok": False, "error": f"ambiguous reference {ref_s!r}",
                    "candidates": cands, "windows": _brief_windows(wins[:8])}
        return {"ok": True, "kind": "window", "hwnd": best_w["hwnd"],
                "title": best_w["title"], "process": best_w["process"],
                "monitorIndex": best_w["monitorIndex"],
                "label": _window_label(best_w), "candidates": cands}
    except Exception as exc:
        return {"ok": False, "error": f"{type(exc).__name__}: {exc}"}


def _window_label(w: dict) -> str:
    mi = w.get("monitorIndex")
    base = w["title"]
    if w.get("process"):
        base = f"{w['title']} ({w['process']})"
    if mi is not None:
        base += f" - monitor {mi}"
    return base


def _brief_windows(wins) -> list:
    return [{"title": w["title"][:80], "process": w["process"],
             "monitor": w.get("monitorIndex"),
             "foreground": w.get("foreground", False),
             "minimized": w.get("minimized", False)}
            for w in (wins or [])[:WINDOW_LIST_CAP]]


def _resolve_monitor(mon_ref: dict) -> dict:
    mons = enumerate_monitors()
    if not isinstance(mons, list) or not mons:
        return {"ok": False, "error": f"monitors unavailable: {mons}"}
    if mon_ref.get("kind") == "all":
        return {"ok": True, "kind": "monitor", "monitorIndex": None,
                "all": True, "label": "all monitors",
                "candidates": [{"index": m["index"], "label": m["label"]}
                               for m in mons]}
    if mon_ref.get("kind") == "index":
        idx = mon_ref["index"]
        m = next((x for x in mons if x["index"] == idx), None)
        if not m:
            return {"ok": False,
                    "error": f"no monitor {idx} ({len(mons)} present)",
                    "candidates": [{"index": x["index"], "label": x["label"]}
                                   for x in mons]}
        return {"ok": True, "kind": "monitor", "monitorIndex": idx,
                "label": m["label"],
                "candidates": [{"index": m["index"], "label": m["label"]}]}
    # side
    side = mon_ref["side"]
    prim = next((m for m in mons if m["primary"]), mons[0])
    pl, pr = prim["left"], prim["left"] + prim["width"]
    pool = [m for m in mons if not m["primary"]]
    if side == "left":
        cands = [m for m in pool if m["left"] + m["width"] <= pl + 40]
        pick = max(cands, key=lambda m: m["left"] + m["width"]) if cands else None
        if pick is None and pool:
            pick = min(pool, key=lambda m: m["left"])
    else:
        cands = [m for m in pool if m["left"] >= pr - 40]
        pick = min(cands, key=lambda m: m["left"]) if cands else None
        if pick is None and pool:
            pick = max(pool, key=lambda m: m["left"])
    if pick is None:
        return {"ok": False, "error": f"no {side} screen next to the primary",
                "candidates": [{"index": m["index"], "label": m["label"]}
                               for m in mons]}
    return {"ok": True, "kind": "monitor", "monitorIndex": pick["index"],
            "label": pick["label"],
            "candidates": [{"index": pick["index"], "label": pick["label"]}]}


# ---------------------------------------------------------------- activate
def _activate_hwnd(hwnd) -> dict:
    """Restore + bring to front, verified. Never raises."""
    try:
        hwnd_i = int(hwnd)
        title = _window_title(hwnd_i)
        if not title:
            return {"ok": False, "error": "window has no title (dead?)"}
        restored = False
        if user32.IsIconic(wt.HWND(hwnd_i)):
            user32.ShowWindow(wt.HWND(hwnd_i), SW_RESTORE)
            restored = True
            time.sleep(0.15)
        method = "setforegroundwindow"
        cur_thread = kernel32.GetCurrentThreadId()
        fg = user32.GetForegroundWindow()
        attached = False
        if fg and int(fg) != hwnd_i:
            fg_pid = wt.DWORD()
            fg_thread = user32.GetWindowThreadProcessId(wt.HWND(fg),
                                                        ctypes.byref(fg_pid))
            if fg_thread and fg_thread != cur_thread:
                try:
                    attached = bool(user32.AttachThreadInput(
                        cur_thread, fg_thread, True))
                except Exception:
                    attached = False
        try:
            user32.SetForegroundWindow(wt.HWND(hwnd_i))
            user32.BringWindowToTop(wt.HWND(hwnd_i))
        finally:
            if attached:
                try:
                    user32.AttachThreadInput(cur_thread, fg_thread, False)
                except Exception:
                    pass
        verified = int(user32.GetForegroundWindow()) == hwnd_i
        if not verified:
            # ALT-tap trick (a synthetic input event unlocks SetForegroundWindow)
            user32.keybd_event(VK_MENU, 0, 0, 0)
            user32.keybd_event(VK_MENU, 0, KEYEVENTF_KEYUP, 0)
            user32.SetForegroundWindow(wt.HWND(hwnd_i))
            verified = int(user32.GetForegroundWindow()) == hwnd_i
            method = "alt-tap+setforegroundwindow"
        return {"ok": True, "title": title, "hwnd": hwnd_i,
                "verified": verified, "method": method, "restored": restored}
    except Exception as exc:
        return {"ok": False, "error": f"{type(exc).__name__}: {exc}"}


def activate(ref=None) -> dict:
    """Bring the referenced window (or the front window of a monitor) to front.

    NOTE: the companion overlay is TopMost - the activated window lands
    beneath it in Z-order; that is expected (the overlay stays visible).
    """
    try:
        res = resolve_target(ref)
        if not res.get("ok"):
            return res
        if res.get("kind") == "window":
            return _activate_hwnd(res["hwnd"])
        # monitor: the front window of that monitor
        wins = enumerate_windows()
        if not isinstance(wins, list):
            return {"ok": False, "error": "window enumeration failed"}
        mi = res.get("monitorIndex")
        on_mon = [w for w in wins if w["monitorIndex"] == mi
                  and not w["minimized"]]
        if not on_mon:
            on_mon = [w for w in wins if w["monitorIndex"] == mi]
        if not on_mon:
            return {"ok": False,
                    "error": f"no window on monitor {mi}",
                    "windows": _brief_windows(wins)}
        on_mon.sort(key=lambda w: (not w["foreground"],
                                   -(w["rect"]["w"] * w["rect"]["h"])))
        return _activate_hwnd(on_mon[0]["hwnd"])
    except Exception as exc:
        return {"ok": False, "error": f"{type(exc).__name__}: {exc}"}


# ---------------------------------------------------------------- open_app
def _snapshot_processes() -> dict:
    """{pid: process-name-lower} via Toolhelp32 (never raises)."""
    class PROCESSENTRY32W(ctypes.Structure):
        _fields_ = [("dwSize", wt.DWORD), ("cntUsage", wt.DWORD),
                    ("th32ProcessID", wt.DWORD),
                    ("th32DefaultHeapID", ctypes.c_void_p),
                    ("th32ModuleID", wt.DWORD), ("cntThreads", wt.DWORD),
                    ("th32ParentProcessID", wt.DWORD),
                    ("pcPriClassBase", wt.LONG), ("dwFlags", wt.DWORD),
                    ("szExeFile", ctypes.c_wchar * 260)]

    out = {}
    try:
        snap = kernel32.CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0)
        if not snap or snap == -1:
            return out
        try:
            entry = PROCESSENTRY32W()
            entry.dwSize = ctypes.sizeof(entry)
            ok = kernel32.Process32FirstW(wt.HANDLE(snap), ctypes.byref(entry))
            while ok:
                out[int(entry.th32ProcessID)] = entry.szExeFile.lower()
                ok = kernel32.Process32NextW(wt.HANDLE(snap), ctypes.byref(entry))
        finally:
            kernel32.CloseHandle(wt.HANDLE(snap))
    except Exception:
        pass
    return out


def _start_menu_roots():
    roots = []
    for var in ("APPDATA", "ProgramData", "LocalAppData"):
        base = os.environ.get(var)
        if base:
            p = os.path.join(base, "Microsoft", "Windows", "Start Menu")
            if os.path.isdir(p):
                roots.append(p)
    return roots


def _find_start_menu_lnk(name: str):
    """Fuzzy *.lnk search under the Start Menu folders. Best candidate or None."""
    n = _norm(name)
    if not n:
        return None
    best = (0.0, None)
    for root in _start_menu_roots():
        for dirpath, _dirnames, filenames in os.walk(root):
            for fn in filenames:
                if not fn.lower().endswith(".lnk"):
                    continue
                stem = fn[:-4]
                s = _fuzzy_score(name, stem)
                if s > best[0]:
                    best = (s, os.path.join(dirpath, fn))
    return best[1] if best[0] >= _FUZZY_THRESHOLD else None


def _app_paths_lookup(name: str):
    """Registry App Paths (HKLM + HKCU): exact/substring/fuzzy on the key stem."""
    import winreg
    n = _norm(name)
    if not n:
        return None
    best = (0.0, None)
    roots = [(winreg.HKEY_LOCAL_MACHINE, "Software\\Microsoft\\Windows\\"
             "CurrentVersion\\App Paths"),
             (winreg.HKEY_CURRENT_USER, "Software\\Microsoft\\Windows\\"
             "CurrentVersion\\App Paths")]
    for hive, path in roots:
        try:
            base = winreg.OpenKey(hive, path, 0, winreg.KEY_READ)
        except OSError:
            continue
        try:
            count = winreg.QueryInfoKey(base)[0]
            for i in range(count):
                try:
                    sub = winreg.EnumKey(base, i)
                except OSError:
                    continue
                stem = _norm(sub.rsplit(".", 1)[0])
                s = _fuzzy_score(name, stem)
                if s >= _FUZZY_THRESHOLD and s > best[0]:
                    exe = None
                    try:
                        sk = winreg.OpenKey(base, sub, 0, winreg.KEY_READ)
                        try:
                            exe, _ = winreg.QueryValueEx(sk, None)
                        except OSError:
                            exe = None
                        if not exe:
                            # no default value: the "Path" value names a
                            # directory - join the key's own exe name onto it.
                            try:
                                d, _ = winreg.QueryValueEx(sk, "Path")
                            except OSError:
                                d = None
                            if d and isinstance(d, str) and os.path.isdir(d):
                                cand = os.path.join(d, sub)
                                if os.path.isfile(cand):
                                    exe = cand
                        winreg.CloseKey(sk)
                    except OSError:
                        exe = None
                    best = (s, exe)
        finally:
            winreg.CloseKey(base)
    return best[1] if best[0] > 0 else None


def _path_lookup(name: str):
    """PATH executables: exact stem first, then fuzzy-ish prefix match."""
    n = _norm(name)
    if not n:
        return None
    name_l = n.replace(" ", "")
    exts = ("", ".exe", ".bat", ".cmd", ".com", ".msc", ".lnk")
    for d in os.environ.get("PATH", "").split(os.pathsep):
        if not d or not os.path.isdir(d):
            continue
        for ext in exts:
            cand = os.path.join(d, name + ext)
            if os.path.isfile(cand):
                return cand
        # case-insensitive sweep (rare on Windows, cheap enough)
        try:
            entries = os.listdir(d)
        except OSError:
            continue
        for fn in entries:
            stem = _norm(fn.rsplit(".", 1)[0]).replace(" ", "")
            if stem == name_l and fn.lower().endswith(exts):
                return os.path.join(d, fn)
    return None


def open_app(name: str) -> dict:
    """Open an application by name, a URL, or activate an already-running one.

    Resolution order: (1) running window -> activate; (2) URL -> ShellExecuteW;
    (3) registry App Paths; (4) Start Menu .lnk (fuzzy); (5) PATH executables.
    Returns {ok, how: activated|url|app, target, pid?} (pid best-effort).
    """
    try:
        name = (name or "").strip()
        if not name:
            return {"ok": False, "error": "name required"}
        # (1) already running?
        running = resolve_target(name)
        if running.get("ok") and running.get("kind") == "window":
            act = activate(running["hwnd"])
            out = {"ok": True, "how": "activated", "target": running["title"],
                   "hwnd": running["hwnd"],
                   "verified": bool(act.get("verified"))}
            if act.get("ok") and act.get("verified"):
                out["pid"] = _window_pid(running["hwnd"])
            return out
        # (2) URL
        low = name.lower()
        is_url = (low.startswith("http://") or low.startswith("https://")
                  or ("." in name and " " not in name
                      and "\\" not in name and "/" not in name))
        if is_url:
            target = name if low.startswith("http") else "https://" + name
            _shell_execute(target)
            return {"ok": True, "how": "url", "target": target}
        before = _snapshot_processes()
        # (3) App Paths
        target = _app_paths_lookup(name)
        how = "app"
        if target:
            _shell_execute(target)
            return _finish_open(how, target, before)
        # (4) Start Menu shortcuts
        target = _find_start_menu_lnk(name)
        if target:
            _shell_execute(target)
            return _finish_open(how, target, before)
        # (5) PATH
        target = _path_lookup(name)
        if target:
            _shell_execute(target)
            return _finish_open(how, target, before)
        return {"ok": False,
                "error": f"no app, shortcut or URL matches {name!r}",
                "hint": "tried: running windows, App Paths registry, "
                        "Start Menu shortcuts, PATH"}
    except Exception as exc:
        return {"ok": False, "error": f"{type(exc).__name__}: {exc}"}


def _shell_execute(target: str) -> bool:
    try:
        res = shell32.ShellExecuteW(None, "open", target, None, None, 1)
        return int(res) > 32
    except Exception:
        return False


def _finish_open(how: str, target: str, before: dict) -> dict:
    """Post-launch bookkeeping: best-effort pid from the process diff."""
    out = {"ok": True, "how": how, "target": target}
    stem = _norm(os.path.basename(target).rsplit(".", 1)[0]).replace(" ", "")
    pid = None
    deadline = time.monotonic() + 1.3
    while time.monotonic() < deadline:
        try:
            now = _snapshot_processes()
        except Exception:
            break
        new = {p: n for p, n in now.items() if p not in before}
        if new:
            named = [p for p, n in new.items()
                     if stem and (n.lower().startswith(stem[:4])
                                  or stem.startswith(n.lower()[:4]))]
            pid = named[0] if named else (next(iter(new)) if len(new) == 1
                                          else None)
            if pid:
                break
        time.sleep(0.25)
    if pid:
        out["pid"] = int(pid)
    return out


# ---------------------------------------------------------------- CLI
def main(argv):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    cmd = (argv[0] if argv else "").lower()
    args = argv[1:]

    def out(obj):
        print(__import__("json").dumps(obj, indent=1, ensure_ascii=False))

    if cmd == "monitors":
        out({"dpi": DPI_AWARENESS, "monitors": enumerate_monitors()})
    elif cmd == "windows":
        wins = enumerate_windows()
        if isinstance(wins, list):
            out({"count": len(wins), "windows": wins})
        else:
            out(wins)
    elif cmd == "foreground":
        out(foreground_window())
    elif cmd == "look":
        save = None
        max_side = 1280
        ref = None
        i = 0
        while i < len(args):
            if args[i] == "--save" and i + 1 < len(args):
                save = args[i + 1]; i += 2
            elif args[i] == "--max-side" and i + 1 < len(args):
                max_side = int(args[i + 1]); i += 2
            else:
                ref = args[i]; i += 1
        res = resolve_target(ref)
        if not res.get("ok"):
            out(res)
            sys.exit(1)
        if res["kind"] == "window":
            cap = capture_window(res.get("hwnd"), max_side=max_side)
        else:
            if res.get("all"):
                cap = None
                caps = []
                for m in enumerate_monitors():
                    c = capture_monitor(m["index"], max_side=max_side)
                    if c.get("ok"):
                        caps.append(c)
                cap = caps[0] if caps else {"ok": False, "error": "no monitors captured"}
                cap["allCaptures"] = len(caps)
            else:
                cap = capture_monitor(res.get("monitorIndex"), max_side=max_side)
        if save and cap.get("ok"):
            with open(save, "wb") as f:
                f.write(cap["data"])
            cap["saved"] = save
        cap.pop("data", None)
        out(cap)
    elif cmd == "activate":
        out(activate(" ".join(args) or None))
    elif cmd == "open":
        out(open_app(" ".join(args)))
    else:
        print("usage: screens.py monitors | windows | foreground | "
              "look [<ref>] [--save PATH] [--max-side N] | "
              "activate <ref> | open <name>")
        sys.exit(2 if cmd else 0)


if __name__ == "__main__":
    main(sys.argv[1:])
