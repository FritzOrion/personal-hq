"""An independent implementation of Atrium's sealed-value format, its recovery code, its locked copy of the keys, its
edit times and its signatures, written from docs/privacy/encryption-format.md.

It produced the known answers in SealingTests (KeyringTests.swift, RecoveryCodeTests.swift, LockedKeysTests.swift,
EditTimeTests.swift and FieldSignatureTests.swift in Packages/AtriumKit/Tests/SealingTests). It uses pyca/cryptography
(OpenSSL) and Python's own HMAC rather than Apple's CryptoKit, so the two implementations share no code.

Run it in a throwaway virtual environment; `make` doesn't need it:

    python3 -m venv <folder> && <folder>/bin/pip install cryptography
    <folder>/bin/python -I scripts/sealing-reference.py > vectors.json
"""
import base64
import hashlib
import hmac
import json
import struct
import sys

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

VERSION = "hq1"
TAGS = {"null": 0x00, "integer": 0x01, "real": 0x02, "text": 0x03, "blob": 0x04}
MARKER = 0x80


# Keys

def hkdf(key: bytes, info: bytes, length: int) -> bytes:
    return HKDF(algorithm=hashes.SHA256(), length=length, salt=None, info=info).derive(key)


def key_id(key: bytes) -> str:
    return hkdf(key, b"HQ key ID v1", 4).hex()


def value_key(key: bytes) -> bytes:
    return hkdf(key, b"HQ sealed values v1", 32)


# Plaintext

def padded_length(n: int) -> int:
    if n <= 64:
        return 64
    e = n.bit_length() - 1        # E = floor(log2 n)
    s = (e.bit_length() - 1) + 1  # S = floor(log2 E) + 1
    step = 1 << (e - s)
    return -(-n // step) * step   # n rounded up to a multiple of 2^(E - S)


def encode(kind: str, value) -> bytes:
    tag = bytes([TAGS[kind]])
    if kind == "integer":
        return tag + struct.pack(">q", value)
    if kind == "real":
        return tag + struct.pack(">d", value)
    if kind == "null":
        payload = b""
    elif kind == "text":
        payload = value.encode("utf-8")
    else:
        payload = bytes.fromhex(value)
    unpadded = tag + payload + bytes([MARKER])
    return unpadded + bytes(padded_length(len(unpadded)) - len(unpadded))


def decode(plaintext: bytes):
    kind = {tag: kind for kind, tag in TAGS.items()}[plaintext[0]]
    if kind in ("integer", "real"):
        assert len(plaintext) == 9
        return kind, struct.unpack(">q" if kind == "integer" else ">d", plaintext[1:])[0]
    marker = len(plaintext.rstrip(b"\x00")) - 1
    assert marker > 0 and plaintext[marker] == MARKER and len(plaintext) == padded_length(marker + 1)
    payload = plaintext[1:marker]
    if kind == "null":
        assert payload == b""
        return kind, None
    return kind, payload.decode("utf-8") if kind == "text" else payload.hex()


# Sealed values

def additional_data(kid: str, table: str, column: str, row: str) -> bytes:
    return b"\x00".join(part.encode() for part in [VERSION, kid, table, column, row.lower()])


def seal(key: bytes, nonce: bytes, kind: str, value, table: str, column: str, row: str) -> str:
    kid = key_id(key)
    box = nonce + AESGCM(value_key(key)).encrypt(nonce, encode(kind, value), additional_data(kid, table, column, row))
    return f"{VERSION}.{kid}.{base64.b64encode(box).decode()}"


def open_sealed(key: bytes, sealed: str, table: str, column: str, row: str):
    version, kid, encoded = sealed.split(".")
    assert version == VERSION and kid == key_id(key)
    box = base64.b64decode(encoded, validate=True)
    plaintext = AESGCM(value_key(key)).decrypt(box[:12], box[12:], additional_data(kid, table, column, row))
    return decode(plaintext)


# The recovery code

ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
MODULUS = 0b100101  # x^5 + x^2 + 1


def gf_multiply(a: int, b: int) -> int:
    """Multiplies in GF(32): multiply the polynomials over GF(2), then reduce modulo x^5 + x^2 + 1."""
    product = 0
    for bit in range(5):
        if (b >> bit) & 1:
            product ^= a << bit
    for degree in range(8, 4, -1):
        if (product >> degree) & 1:
            product ^= MODULUS << (degree - 5)
    return product


def gf_alpha_power(exponent: int) -> int:
    result = 1
    for _ in range(exponent):
        result = gf_multiply(result, 2)
    return result


def gf_divide(a: int, b: int) -> int:
    """a / b, found by trying every value: the one c with b * c = a."""
    matches = [c for c in range(32) if gf_multiply(b, c) == a]
    assert len(matches) == 1
    return matches[0]


def check_values(values: list) -> list:
    assert len(values) == 26 and all(0 <= v < 32 for v in values)
    a = 0
    b = 0
    for i, value in enumerate(values):
        a ^= value
        b ^= gf_multiply(gf_alpha_power(i), value)
    c26 = gf_divide(b ^ gf_multiply(gf_alpha_power(27), a), gf_alpha_power(26) ^ gf_alpha_power(27))
    return [c26, a ^ c26]


def sums(values: list) -> tuple:
    first = 0
    second = 0
    for i, value in enumerate(values):
        first ^= value
        second ^= gf_multiply(gf_alpha_power(i), value)
    return first, second


def code_from(values: list) -> str:
    code = "".join(ALPHABET[v] for v in values + check_values(values))
    assert sums([ALPHABET.index(c) for c in code]) == (0, 0)
    return code


def formatted(code: str) -> str:
    return "-".join(code[i:i + 4] for i in range(0, 28, 4))


def read_typed(text: str) -> str:
    """The code a person typed, in capitals without hyphens, or an error name."""
    characters = []
    for character in text:
        if not (character.isascii() and character.isalnum()):
            continue
        character = {"O": "0", "I": "1", "L": "1"}.get(character.upper(), character.upper())
        if character not in ALPHABET:
            return "invalidCharacter"
        characters.append(character)
    if len(characters) != 28:
        return "wrongLength"
    if sums([ALPHABET.index(c) for c in characters]) != (0, 0):
        return "typo"
    return "".join(characters)


def recovery_key(code: str) -> bytes:
    return hkdf(code.encode("ascii"), b"HQ recovery code v1", 32)


# The locked copy of the keys

def lock_keys(keys: list, code: str, nonce: bytes) -> str:
    header = "hqr1." + "+".join(key_id(key) for key in keys)
    box = nonce + AESGCM(recovery_key(code)).encrypt(nonce, b"".join(keys), header.encode("ascii"))
    return f"{header}.{base64.b64encode(box).decode()}"


def unlock_keys(text: str, code: str) -> list:
    header, encoded = text.rsplit(".", 1)
    version, ids = header.split(".")
    assert version == "hqr1"
    box = base64.b64decode(encoded, validate=True)
    assert base64.b64encode(box).decode() == encoded
    plaintext = AESGCM(recovery_key(code)).decrypt(box[:12], box[12:], header.encode("ascii"))
    keys = [plaintext[i:i + 32] for i in range(0, len(plaintext), 32)]
    assert [key_id(key) for key in keys] == ids.split("+") and 1 <= len(keys) <= 16
    return keys


# Edit times

def edit_time(clock: int, random: str, replaced: str = None):
    """The time of a change made at `clock` milliseconds, or None if nothing comes after `replaced`."""
    milliseconds, counter = min(max(clock, 0), 9999999999999), 0
    if replaced is not None:
        replaced_milliseconds, replaced_counter = (int(part) for part in replaced.split("-")[:2])
        if milliseconds <= replaced_milliseconds:
            milliseconds, counter = replaced_milliseconds, replaced_counter + 1
        if counter > 999999:
            milliseconds, counter = milliseconds + 1, 0
    if milliseconds > 9999999999999:
        return None
    return f"{milliseconds:013d}-{counter:06d}-{random}"


# Signatures

def sign(key: bytes, table: str, row: str, column: str, time: str, value) -> str:
    """Signs a field's value, or an erase, whose column is empty and whose value lists what its author had seen."""
    parts = [key_id(key), table, row.lower(), column, time, "n" if value is None else "v" + value]
    signing_key = hkdf(key, b"Atrium sync signature v1", 32)
    code = hmac.digest(signing_key, b"\x00".join(part.encode() for part in parts), hashlib.sha256)
    return f"as1.{key_id(key)}.{base64.b64encode(code).decode()}"


# Test vectors

def colliding_keys():
    """Two keys with the same key ID, from trying the keys SHA-256("HQ key ID collision " + i) in turn."""
    seen = {}
    for i in range(10_000_000):
        key = hashlib.sha256(b"HQ key ID collision " + struct.pack(">Q", i)).digest()
        kid = key_id(key)
        if kid in seen:
            return seen[kid], key, kid, i + 1
        seen[kid] = key
    raise RuntimeError("no collision found")


def main():
    key = bytes(range(32))
    nonce = bytes(range(0xA0, 0xAC))
    field = ("sealedNotes", "title", "6F9619FF-8B86-D011-B42D-00C04FC964FF")
    cases = [
        ("text", "Hello, HQ"),
        ("text", ""),
        ("text", "Café ☕"),
        ("text", "x" * 62),   # n = 64: the longest text that pads to 64
        ("text", "x" * 63),   # n = 65: the first that pads past 64, to 72
        ("text", "y" * 300),  # n = 302, which pads to 304
        ("integer", 42),
        ("integer", -1),
        ("integer", -(2**63)),
        ("real", 3.25),
        ("real", -0.0),
        ("null", None),
        ("blob", "008000"),
        ("blob", ""),
    ]
    vectors = []
    for kind, value in cases:
        sealed = seal(key, nonce, kind, value, *field)
        opened_kind, opened = open_sealed(key, sealed, *field)
        assert opened_kind == kind and (opened == value or (kind == "real" and str(opened) == str(value)))
        vectors.append({"kind": kind, "value": value, "sealed": sealed, "plaintextLength": len(encode(kind, value))})

    code = code_from(list(range(26)))
    second_key = bytes(range(0x20, 0x40))
    locked_one = lock_keys([key], code, nonce)
    locked_two = lock_keys([key, second_key], code, nonce)
    assert unlock_keys(locked_one, code) == [key] and unlock_keys(locked_two, code) == [key, second_key]
    shown = formatted(code)
    swapped = code[:5] + code[6] + code[5] + code[7:]
    typed = [
        shown.lower(),
        " ".join(shown.split("-")),
        " ".join(shown.lower().split("-")),
        "\n".join(shown.split("-")),
        shown.replace("0", "O").replace("1", "l"),
        shown.replace("0", "o").replace("1", "i"),
        shown.replace("1", "I"),
        "  " + shown + "  ",
        shown.replace("-", "\u2013"),
        code[:3] + ("2" if code[3] != "2" else "3") + code[4:],
        swapped,
        code[:27],
        code + "0",
        "",
        code[:10] + "U" + code[11:],
        code[:10] + "u" + code[11:],
        code[:10] + "\u00e9" + code[11:],   # é in place of a character: skipped, so one is missing
        code[:10] + "\u00e9" + code[10:],   # é added: skipped
        code[:11] + "\u0301" + code[11:],   # an accent typed as its own code point: skipped
        "\uff10" + code[1:],                # a full-width 0 isn't ASCII: skipped
    ]
    recovery = {
        "code": code,
        "formatted": shown,
        "recoveryKey": recovery_key(code).hex(),
        "otherCodes": {",".join(map(str, values)): code_from(values)
                       for values in [[0] * 26, [31] * 26, [i % 32 for i in range(5, 31)]]},
        "typed": [{"input": text, "result": read_typed(text)} for text in typed],
        "locked": [
            {"keys": [key.hex()], "text": locked_one},
            {"keys": [key.hex(), second_key.hex()], "keyIDs": [key_id(key), key_id(second_key)], "text": locked_two},
        ],
    }

    now = 1798156800123  # 25 December 2026, 00:00:00.123 UTC
    random = "0123456789abcdef"
    edit_times = [{"clock": clock, "replaces": replaced, "time": edit_time(clock, random, replaced)}
                  for clock, replaced in [
                      (now, None),
                      (now, "1798156800122-000005-ffffffffffffffff"),
                      (now, "1798156800123-000000-ffffffffffffffff"),
                      (now, "1798160400000-000041-ffffffffffffffff"),
                      (now, "1798160400000-999999-ffffffffffffffff"),
                      (now, "9999999999999-999998-ffffffffffffffff"),
                      (now, "9999999999999-999999-0000000000000000"),
                      (-1, None),
                      (10**13, None),
                  ]]
    time = edit_time(now, random)
    table, title, row = field
    signatures = [{"column": column, "value": value, "signature": sign(key, table, row, column, time, value)}
                  for column, value in [
                      (title, vectors[0]["sealed"]),
                      (title, None),
                      (title, ""),
                      (title, "\"Café ☕\" n'est pas {\"sealed\"}"),
                      ("folderID", "0f8fad5b-d9cb-469f-a165-70867728950e"),
                      ("", '{"title":"1798156800122-000005-ffffffffffffffff","body":""}'),
                  ]]

    a, b, kid, tries = colliding_keys()
    json.dump({
        "recovery": recovery,
        "keyID": key_id(key),
        "vectors": vectors,
        "collision": {"keyA": a.hex(), "keyB": b.hex(), "keyID": kid, "tries": tries,
                      "sealedWithB": seal(b, nonce, "text", "From the other key", *field)},
        "paddedLengths": {n: padded_length(n) for n in
                          [0, 1, 2, 5, 63, 64, 65, 72, 73, 100, 127, 128, 129, 255, 256, 300, 1200, 5000,
                           65535, 65536, 65537, 524287, 524288]},
        "editTimes": edit_times,
        "signatures": {"time": time, "changes": signatures},
    }, sys.stdout, indent=2, ensure_ascii=False)
    print()


main()
