"""Minimal Forward protocol client.

in_http appends each element of a JSON array on its own. A PackedForward message
is appended as a single chunk, so use it to send several records to filters and
processors in one call.
"""

import socket
import struct
import time
import uuid


def _pack(value):
    if value is None:
        return b"\xc0"
    if isinstance(value, bool):
        return b"\xc3" if value else b"\xc2"
    if isinstance(value, int):
        return struct.pack(">Bq", 0xD3, value)
    if isinstance(value, float):
        return struct.pack(">Bd", 0xCB, value)
    if isinstance(value, str):
        data = value.encode()
        return struct.pack(">BI", 0xDB, len(data)) + data
    if isinstance(value, bytes):
        return struct.pack(">BI", 0xC6, len(value)) + value
    if isinstance(value, (list, tuple)):
        return struct.pack(">BI", 0xDD, len(value)) + b"".join(map(_pack, value))
    if isinstance(value, dict):
        items = b"".join(_pack(key) + _pack(item) for key, item in value.items())
        return struct.pack(">BI", 0xDF, len(value)) + items
    raise TypeError(f"cannot encode {type(value)}")


def send_batch(port, tag, records, *, host="127.0.0.1", timeout=10, timestamp=None):
    """Send the records as one chunk and wait until the server acknowledges it.

    They are sent with the current time unless a timestamp is given.
    """
    if timestamp is None:
        timestamp = int(time.time())
    entries = b"".join(_pack([timestamp, record]) for record in records)
    chunk = uuid.uuid4().hex
    with socket.create_connection((host, port), timeout=timeout) as connection:
        connection.sendall(_pack([tag, entries, {"size": len(records), "chunk": chunk}]))
        ack = b""
        while chunk.encode() not in ack:
            data = connection.recv(1024)
            if not data:
                raise ConnectionError("connection closed before the acknowledgement")
            ack += data
