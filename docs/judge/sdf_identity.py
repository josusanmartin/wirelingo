"""Identify the public OpenSTA delay file while ignoring its build date."""

import hashlib
import re


def verify_sdf(raw, expected):
    normalized, dates = re.subn(rb'(?m)^ \(DATE "[^"\r\n]*"\)$', b' (DATE "")', raw)
    if dates != 1:
        raise ValueError("expected one OpenSTA DATE record in the SDF")
    digest = hashlib.sha256(normalized).hexdigest()
    matching = [corner for corner, value in expected.items() if value == digest]
    if len(matching) != 1:
        raise ValueError("SDF digest does not match a supported public release corner")
    return matching[0], digest
