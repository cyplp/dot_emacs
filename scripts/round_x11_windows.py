#!/usr/bin/env python3
"""Round the corners of X11 windows, following their size.

Usage: round_x11_windows.py RADIUS

Reads decimal window ids on stdin, one per line, and clips the corners of each
window with the SHAPE extension, again whenever it is resized. Ends with stdin.

It is a separate process on purpose: Xlib errors, such as a window destroyed
meanwhile, end a process by default. They must not be able to end Emacs.
"""

import ctypes
import math
import os
import select
import sys
from typing import Final

STRUCTURE_NOTIFY_MASK: Final[int] = 1 << 17
CONFIGURE_NOTIFY: Final[int] = 22
SHAPE_BOUNDING: Final[int] = 0
SHAPE_SET: Final[int] = 0
UNSORTED: Final[int] = 0
READ_SIZE: Final[int] = 4096


class XRectangle(ctypes.Structure):
    """Xlib XRectangle."""

    _fields_ = [
        ("x", ctypes.c_short),
        ("y", ctypes.c_short),
        ("width", ctypes.c_ushort),
        ("height", ctypes.c_ushort),
    ]


class XConfigureEvent(ctypes.Structure):
    """Xlib XConfigureEvent, up to the last field needed."""

    _fields_ = [
        ("type", ctypes.c_int),
        ("serial", ctypes.c_ulong),
        ("send_event", ctypes.c_int),
        ("display", ctypes.c_void_p),
        ("event", ctypes.c_ulong),
        ("window", ctypes.c_ulong),
        ("x", ctypes.c_int),
        ("y", ctypes.c_int),
        ("width", ctypes.c_int),
        ("height", ctypes.c_int),
    ]


class XEvent(ctypes.Union):
    """Xlib XEvent, padded to the size Xlib writes."""

    _fields_ = [
        ("type", ctypes.c_int),
        ("configure", XConfigureEvent),
        ("padding", ctypes.c_long * 24),
    ]


ErrorHandler = ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p)


@ErrorHandler
def ignore_error(_display: int, _error: int) -> int:
    """Ignore an X error: the window was destroyed before it was shaped.

    :param _display: display of the error
    :param _error: Xlib description of the error
    :return int: ignored by Xlib
    """
    return 0


def compute_rounded_rows(width: int, height: int, radius: int) -> list[XRectangle]:
    """Return the rectangles covering a rounded rectangle.

    :param width: width of the window, in pixels
    :param height: height of the window, in pixels
    :param radius: radius of the corners, reduced for a small window
    :return list[XRectangle]: one row per line of the corners, and the middle
    """
    radius = min(radius, width // 2, height // 2)
    rows = [XRectangle(0, radius, width, height - 2 * radius)]

    for row in range(radius):
        # Measured at the middle of the pixel row, hence the half pixel.
        distance = radius - row - 0.5
        inset = round(radius - math.sqrt(radius**2 - distance**2))
        rows.append(XRectangle(inset, row, width - 2 * inset, 1))
        rows.append(XRectangle(inset, height - 1 - row, width - 2 * inset, 1))

    return rows


class WindowRounder:
    """Keeps the corners of X11 windows rounded."""

    def __init__(self, radius: int) -> None:
        """Connect to the X server of DISPLAY.

        :param radius: radius of the corners, in pixels
        :raise ConnectionError: when the X server cannot be reached
        """
        self._radius = radius
        self._xlib = ctypes.CDLL("libX11.so.6")
        self._xext = ctypes.CDLL("libXext.so.6")
        self._declare_signatures()

        self._xlib.XSetErrorHandler(ignore_error)
        self._display = self._xlib.XOpenDisplay(None)
        if not self._display:
            raise ConnectionError("cannot open the X display")

    def _declare_signatures(self) -> None:
        """Declare the C signatures: pointers are cut to 32 bits otherwise."""
        display, window = ctypes.c_void_p, ctypes.c_ulong
        integer, pointer = ctypes.c_int, ctypes.c_void_p
        unsigned_pointer = ctypes.POINTER(ctypes.c_uint)

        self._xlib.XOpenDisplay.restype = display
        self._xlib.XOpenDisplay.argtypes = [ctypes.c_char_p]
        self._xlib.XSelectInput.argtypes = [display, window, ctypes.c_long]
        self._xlib.XPending.argtypes = [display]
        self._xlib.XNextEvent.argtypes = [display, pointer]
        self._xlib.XConnectionNumber.argtypes = [display]
        self._xlib.XFlush.argtypes = [display]
        self._xlib.XGetGeometry.argtypes = [
            display, window, pointer, pointer, pointer,
            unsigned_pointer, unsigned_pointer, unsigned_pointer, unsigned_pointer,
        ]
        self._xext.XShapeCombineRectangles.argtypes = [
            display, window, integer, integer, integer,
            pointer, integer, integer, integer,
        ]

    def follow(self, window: int) -> None:
        """Round WINDOW now and after each resize.

        :param window: X11 window id
        """
        self._xlib.XSelectInput(self._display, window, STRUCTURE_NOTIFY_MASK)

        root, left, top = ctypes.c_ulong(), ctypes.c_int(), ctypes.c_int()
        width, height, border, depth = (ctypes.c_uint() for _ in range(4))
        is_known = self._xlib.XGetGeometry(
            self._display, window,
            ctypes.byref(root), ctypes.byref(left), ctypes.byref(top),
            ctypes.byref(width), ctypes.byref(height),
            ctypes.byref(border), ctypes.byref(depth),
        )
        if is_known:
            self._round(window, width.value, height.value)

    def _round(self, window: int, width: int, height: int) -> None:
        """Clip the corners of WINDOW.

        :param window: X11 window id
        :param width: width of the window, in pixels
        :param height: height of the window, in pixels
        """
        rows = compute_rounded_rows(width, height, self._radius)
        self._xext.XShapeCombineRectangles(
            self._display, window, SHAPE_BOUNDING, 0, 0,
            (XRectangle * len(rows))(*rows), len(rows), SHAPE_SET, UNSORTED,
        )

    def _process_events(self) -> None:
        """Round again the windows resized since the last call."""
        event = XEvent()
        while self._xlib.XPending(self._display):
            self._xlib.XNextEvent(self._display, ctypes.byref(event))
            if event.type == CONFIGURE_NOTIFY:
                resized = event.configure
                self._round(resized.window, resized.width, resized.height)

        self._xlib.XFlush(self._display)

    def run(self, input_descriptor: int) -> None:
        """Follow the windows announced on INPUT_DESCRIPTOR until it closes.

        :param input_descriptor: file descriptor giving one window id per line
        """
        connection = self._xlib.XConnectionNumber(self._display)
        pending_input = b""

        while True:
            # Before waiting: Xlib may already have read events from its socket.
            self._process_events()
            readable, _, _ = select.select([input_descriptor, connection], [], [])
            if input_descriptor not in readable:
                continue

            received = os.read(input_descriptor, READ_SIZE)
            if not received:
                return

            *lines, pending_input = (pending_input + received).split(b"\n")
            for line in lines:
                self.follow(int(line))


if __name__ == "__main__":
    WindowRounder(int(sys.argv[1])).run(sys.stdin.fileno())
