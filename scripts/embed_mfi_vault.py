#!/usr/bin/env python3
"""Compile-time MFi-v3 credential validator and encrypted vault header generator.

Validates DER PKCS#7 certificate container + unencrypted DER PKCS#8 EC P-256
private key, mathematically verifies D * G == Q against exactly one non-CA
P-256 leaf certificate, and encrypts [u32_be(certLen) || certDER || scalarD]
using macOS CommonCrypto AES-256-CTR (BE) + HMAC-SHA256 with masked 3-segment
permuted key material.
"""

from __future__ import annotations

import argparse
import ctypes
import hashlib
import hmac
import os
import secrets
import struct
import sys
import tempfile
from typing import List, Optional, Tuple

MAX_IDENTITY_BYTES = 16 * 1024

OID_SIGNED_DATA = bytes([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x02])
OID_EC_PUBLIC_KEY = bytes([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01])
OID_PRIME256V1 = bytes([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07])
OID_BASIC_CONSTRAINTS = bytes([0x55, 0x1D, 0x13])

# Non-ASCII 4-byte domain separation tags (must match RLMFiSigner.m exactly).
DOMAIN_AES = bytes([0x01, 0xA3, 0x5C, 0x91])
DOMAIN_MAC = bytes([0x02, 0xB4, 0x6D, 0x82])
DOMAIN_IV = bytes([0x03, 0xC5, 0x7E, 0x73])

# NIST P-256 / secp256r1 curve parameters.
P256_P = 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF
P256_A = P256_P - 3
P256_B = 0x5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B
P256_N = 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551
P256_GX = 0x6B17D1F2E12C4247F8BCE6E563A440F277037D812DEB33A0F4A13945D898C296
P256_GY = 0x4FE342E2FE1A7F9B8EE7EB4A7C0F9E162BCE33576B315ECECBB6406837BF51F5

# CommonCrypto constants (macOS CommonCryptor.h).
K_CC_ENCRYPT = 0
K_CC_MODE_CTR = 4
K_CC_ALGORITHM_AES = 0
CC_NO_PADDING = 0
K_CC_MODE_OPTION_CTR_BE = 2
K_CC_SUCCESS = 0


def read_der_element(buf: bytes, limit: int, offset: int) -> Tuple[int, int, int, int]:
    """Reads one ASN.1 DER TLV element within [offset, limit)."""
    if offset > limit or limit - offset < 2:
        raise ValueError("Truncated ASN.1 DER element")
    tag = buf[offset]
    first_len = buf[offset + 1]
    cursor = offset + 2
    if (first_len & 0x80) == 0:
        val_len = first_len
    else:
        octets = first_len & 0x7F
        if octets == 0 or octets > 4 or limit - cursor < octets:
            raise ValueError("Unsupported or truncated DER length")
        val_len = 0
        for _ in range(octets):
            val_len = (val_len << 8) | buf[cursor]
            cursor += 1
    if val_len > limit - cursor:
        raise ValueError("DER element exceeds container bounds")
    return tag, cursor, val_len, cursor + val_len


def extract_pkcs7_certificates(pkcs7_bytes: bytes) -> List[bytes]:
    total = len(pkcs7_bytes)
    ci_tag, ci_voff, _, ci_end = read_der_element(pkcs7_bytes, total, 0)
    if ci_tag != 0x30 or ci_end != total:
        raise ValueError("PKCS#7 outer element is not a full-file DER SEQUENCE")

    ct_tag, ct_voff, ct_vlen, ct_end = read_der_element(pkcs7_bytes, ci_end, ci_voff)
    if ct_tag != 0x06 or pkcs7_bytes[ct_voff : ct_voff + ct_vlen] != OID_SIGNED_DATA:
        raise ValueError("PKCS#7 contentType is not SignedData (1.2.840.113549.1.7.2)")

    ex_tag, ex_voff, _, ex_end = read_der_element(pkcs7_bytes, ci_end, ct_end)
    if ex_tag != 0xA0:
        raise ValueError("Missing PKCS#7 SignedData [0] EXPLICIT wrapper")

    sd_tag, sd_voff, _, sd_end = read_der_element(pkcs7_bytes, ex_end, ex_voff)
    if sd_tag != 0x30:
        raise ValueError("Invalid PKCS#7 SignedData SEQUENCE")

    cur = sd_voff
    v_tag, _, _, cur = read_der_element(pkcs7_bytes, sd_end, cur)
    if v_tag != 0x02:
        raise ValueError("Missing SignedData version")
    da_tag, _, _, cur = read_der_element(pkcs7_bytes, sd_end, cur)
    if da_tag != 0x31:
        raise ValueError("Missing SignedData digestAlgorithms")
    ec_tag, _, _, cur = read_der_element(pkcs7_bytes, sd_end, cur)
    if ec_tag != 0x30:
        raise ValueError("Missing SignedData encapContentInfo")

    certs: List[bytes] = []
    while cur < sd_end:
        f_tag, f_voff, _, f_end = read_der_element(pkcs7_bytes, sd_end, cur)
        if f_tag == 0xA0:
            c_cur = f_voff
            while c_cur < f_end:
                c_tag, _, _, c_end = read_der_element(pkcs7_bytes, f_end, c_cur)
                if c_tag == 0x30:
                    certs.append(pkcs7_bytes[c_cur:c_end])
                c_cur = c_end
            break
        cur = f_end

    if not certs:
        raise ValueError("PKCS#7 container contains no X.509 certificates")
    return certs


def parse_x509_ca_and_p256_pubkey(cert_der: bytes) -> Tuple[bool, Optional[Tuple[int, int]]]:
    """Returns (is_ca, (Qx, Qy) or None if not an uncompressed EC P-256 public key)."""
    total = len(cert_der)
    cert_tag, cert_voff, _, cert_end = read_der_element(cert_der, total, 0)
    if cert_tag != 0x30 or cert_end != total:
        raise ValueError("Invalid X.509 certificate SEQUENCE")

    tbs_tag, tbs_voff, _, tbs_end = read_der_element(cert_der, cert_end, cert_voff)
    if tbs_tag != 0x30:
        raise ValueError("Invalid TBSCertificate SEQUENCE")

    cur = tbs_voff
    # Optional version [0] EXPLICIT
    first_tag, _, _, first_end = read_der_element(cert_der, tbs_end, cur)
    if first_tag == 0xA0:
        cur = first_end
        # serialNumber
        sn_tag, _, _, cur = read_der_element(cert_der, tbs_end, cur)
        if sn_tag != 0x02:
            raise ValueError("Missing TBSCertificate serialNumber")
    elif first_tag == 0x02:
        cur = first_end
    else:
        raise ValueError("Unexpected first field in TBSCertificate")

    # signature (AlgorithmIdentifier), issuer (Name), validity (Validity), subject (Name)
    for expected_name in ("signature", "issuer", "validity", "subject"):
        f_tag, _, _, cur = read_der_element(cert_der, tbs_end, cur)
        if f_tag != 0x30:
            raise ValueError(f"Invalid TBSCertificate {expected_name}")

    # subjectPublicKeyInfo
    spki_tag, spki_voff, _, spki_end = read_der_element(cert_der, tbs_end, cur)
    if spki_tag != 0x30:
        raise ValueError("Invalid TBSCertificate SubjectPublicKeyInfo")
    cur = spki_end

    # Parse SPKI for EC P-256 uncompressed 65-byte point
    pub_point: Optional[Tuple[int, int]] = None
    alg_tag, alg_voff, _, alg_end = read_der_element(cert_der, spki_end, spki_voff)
    if alg_tag == 0x30:
        aoid_tag, aoid_voff, aoid_vlen, aoid_end = read_der_element(cert_der, alg_end, alg_voff)
        if (
            aoid_tag == 0x06
            and cert_der[aoid_voff : aoid_voff + aoid_vlen] == OID_EC_PUBLIC_KEY
            and aoid_end < alg_end
        ):
            poid_tag, poid_voff, poid_vlen, _ = read_der_element(cert_der, alg_end, aoid_end)
            if poid_tag == 0x06 and cert_der[poid_voff : poid_voff + poid_vlen] == OID_PRIME256V1:
                bs_tag, bs_voff, bs_vlen, _ = read_der_element(cert_der, spki_end, alg_end)
                if bs_tag == 0x03 and bs_vlen == 66 and cert_der[bs_voff] == 0x00 and cert_der[bs_voff + 1] == 0x04:
                    x = int.from_bytes(cert_der[bs_voff + 2 : bs_voff + 34], "big")
                    y = int.from_bytes(cert_der[bs_voff + 34 : bs_voff + 66], "big")
                    if is_on_p256(x, y):
                        pub_point = (x, y)

    # Walk remaining TBSCertificate fields for [3] EXPLICIT Extensions -> BasicConstraints
    is_ca = False
    while cur < tbs_end:
        f_tag, f_voff, _, f_end = read_der_element(cert_der, tbs_end, cur)
        if f_tag == 0xA3:
            ext_seq_tag, ext_seq_voff, _, ext_seq_end = read_der_element(cert_der, f_end, f_voff)
            if ext_seq_tag == 0x30:
                ec = ext_seq_voff
                while ec < ext_seq_end:
                    ex_tag, ex_voff, _, ex_end = read_der_element(cert_der, ext_seq_end, ec)
                    if ex_tag != 0x30:
                        break
                    o_tag, o_voff, o_vlen, o_end = read_der_element(cert_der, ex_end, ex_voff)
                    if o_tag == 0x06 and cert_der[o_voff : o_voff + o_vlen] == OID_BASIC_CONSTRAINTS:
                        n_tag, n_voff, n_vlen, n_end = read_der_element(cert_der, ex_end, o_end)
                        if n_tag == 0x01:
                            n_tag, n_voff, n_vlen, n_end = read_der_element(cert_der, ex_end, n_end)
                        if n_tag == 0x04:
                            bc_bytes = cert_der[n_voff : n_voff + n_vlen]
                            bc_tag, bc_voff, bc_vlen, bc_end = read_der_element(bc_bytes, len(bc_bytes), 0)
                            if bc_tag == 0x30 and bc_vlen > 0:
                                ca_tag, ca_voff, ca_vlen, _ = read_der_element(bc_bytes, bc_end, bc_voff)
                                if ca_tag == 0x01 and ca_vlen == 1 and bc_bytes[ca_voff] != 0:
                                    is_ca = True
                        break
                    ec = ex_end
            break
        cur = f_end

    return is_ca, pub_point


def extract_pkcs8_p256_scalar(pkcs8_bytes: bytes) -> bytes:
    total = len(pkcs8_bytes)
    r_tag, r_voff, _, r_end = read_der_element(pkcs8_bytes, total, 0)
    if r_tag != 0x30 or r_end != total:
        raise ValueError("Private key must be an unencrypted DER PKCS#8 PrivateKeyInfo SEQUENCE")

    v_tag, _, _, v_end = read_der_element(pkcs8_bytes, r_end, r_voff)
    if v_tag != 0x02:
        raise ValueError("Missing PKCS#8 version (encrypted PKCS#8 is not supported)")

    alg_tag, alg_voff, _, alg_end = read_der_element(pkcs8_bytes, r_end, v_end)
    if alg_tag != 0x30:
        raise ValueError("Missing PKCS#8 privateKeyAlgorithm SEQUENCE")

    ko_tag, ko_voff, ko_vlen, _ = read_der_element(pkcs8_bytes, r_end, alg_end)
    if ko_tag != 0x04:
        raise ValueError("Missing PKCS#8 privateKey OCTET STRING")

    aoid_tag, aoid_voff, aoid_vlen, aoid_end = read_der_element(pkcs8_bytes, alg_end, alg_voff)
    if aoid_tag != 0x06 or pkcs8_bytes[aoid_voff : aoid_voff + aoid_vlen] != OID_EC_PUBLIC_KEY:
        raise ValueError("Private key algorithm OID is not id-ecPublicKey (1.2.840.10045.2.1)")
    if aoid_end >= alg_end:
        raise ValueError("Private key is missing curve parameter OID (prime256v1)")

    poid_tag, poid_voff, poid_vlen, _ = read_der_element(pkcs8_bytes, alg_end, aoid_end)
    if poid_tag != 0x06 or pkcs8_bytes[poid_voff : poid_voff + poid_vlen] != OID_PRIME256V1:
        raise ValueError("Private key curve is not prime256v1 / P-256 (1.2.840.10045.3.1.7)")

    inner = pkcs8_bytes[ko_voff : ko_voff + ko_vlen]
    s_tag, s_voff, _, s_end = read_der_element(inner, len(inner), 0)
    if s_tag != 0x30 or s_end != len(inner):
        raise ValueError("Inner PKCS#8 key is not a valid SEC1 ECPrivateKey SEQUENCE")

    sv_tag, sv_voff, sv_vlen, sv_end = read_der_element(inner, s_end, s_voff)
    if sv_tag != 0x02 or sv_vlen != 1 or inner[sv_voff] != 1:
        raise ValueError("Unsupported SEC1 ECPrivateKey version (expected 1)")

    sc_tag, sc_voff, sc_vlen, _ = read_der_element(inner, s_end, sv_end)
    if sc_tag != 0x04 or sc_vlen == 0 or sc_vlen > 32:
        raise ValueError(f"Invalid EC P-256 private scalar length: {sc_vlen} bytes")

    scalar_bytes = (b"\x00" * (32 - sc_vlen)) + inner[sc_voff : sc_voff + sc_vlen]
    d = int.from_bytes(scalar_bytes, "big")
    if d < 1 or d >= P256_N:
        raise ValueError("EC P-256 private scalar out of valid range [1, n-1]")
    return scalar_bytes


# --- Pure-Python NIST P-256 point arithmetic for build-time keypair validation ---


def is_on_p256(x: int, y: int) -> bool:
    if not (0 <= x < P256_P and 0 <= y < P256_P):
        return False
    return (y * y - (x * x * x + P256_A * x + P256_B)) % P256_P == 0


def _point_add(
    p1: Optional[Tuple[int, int]], p2: Optional[Tuple[int, int]]
) -> Optional[Tuple[int, int]]:
    if p1 is None:
        return p2
    if p2 is None:
        return p1
    x1, y1 = p1
    x2, y2 = p2
    if x1 == x2:
        if (y1 + y2) % P256_P == 0:
            return None
        lam = ((3 * x1 * x1 + P256_A) * pow((2 * y1) % P256_P, P256_P - 2, P256_P)) % P256_P
    else:
        lam = ((y2 - y1) * pow((x2 - x1) % P256_P, P256_P - 2, P256_P)) % P256_P
    x3 = (lam * lam - x1 - x2) % P256_P
    y3 = (lam * (x1 - x3) - y1) % P256_P
    return (x3, y3)


def p256_scalar_mult_base(d: int) -> Tuple[int, int]:
    result: Optional[Tuple[int, int]] = None
    addend: Optional[Tuple[int, int]] = (P256_GX, P256_GY)
    k = d
    while k > 0:
        if k & 1:
            result = _point_add(result, addend)
        addend = _point_add(addend, addend)
        k >>= 1
    if result is None:
        raise ValueError("Point at infinity produced during P-256 scalar multiplication")
    return result


# --- macOS CommonCrypto AES-256-CTR encryption via ctypes (zero CLI key exposure) ---


def aes256_ctr_encrypt_commoncrypto(key: bytes, iv: bytes, plaintext: bytes) -> bytes:
    if len(key) != 32 or len(iv) != 16:
        raise ValueError("AES-256-CTR requires 32-byte key and 16-byte IV")

    lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib")

    CCCryptorCreateWithMode = lib.CCCryptorCreateWithMode
    CCCryptorCreateWithMode.argtypes = [
        ctypes.c_uint32,  # op
        ctypes.c_uint32,  # mode
        ctypes.c_uint32,  # alg
        ctypes.c_uint32,  # padding
        ctypes.c_void_p,  # iv
        ctypes.c_void_p,  # key
        ctypes.c_size_t,  # keyLength
        ctypes.c_void_p,  # tweak
        ctypes.c_size_t,  # tweakLength
        ctypes.c_int,  # numRounds
        ctypes.c_uint32,  # options
        ctypes.POINTER(ctypes.c_void_p),  # cryptorRef
    ]
    CCCryptorCreateWithMode.restype = ctypes.c_int32

    CCCryptorUpdate = lib.CCCryptorUpdate
    CCCryptorUpdate.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_size_t,
        ctypes.c_void_p,
        ctypes.c_size_t,
        ctypes.POINTER(ctypes.c_size_t),
    ]
    CCCryptorUpdate.restype = ctypes.c_int32

    CCCryptorFinal = lib.CCCryptorFinal
    CCCryptorFinal.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_size_t,
        ctypes.POINTER(ctypes.c_size_t),
    ]
    CCCryptorFinal.restype = ctypes.c_int32

    CCCryptorRelease = lib.CCCryptorRelease
    CCCryptorRelease.argtypes = [ctypes.c_void_p]
    CCCryptorRelease.restype = ctypes.c_int32

    cryptor = ctypes.c_void_p(None)
    status = CCCryptorCreateWithMode(
        K_CC_ENCRYPT,
        K_CC_MODE_CTR,
        K_CC_ALGORITHM_AES,
        CC_NO_PADDING,
        iv,
        key,
        len(key),
        None,
        0,
        0,
        K_CC_MODE_OPTION_CTR_BE,
        ctypes.byref(cryptor),
    )
    if status != K_CC_SUCCESS or not cryptor.value:
        raise RuntimeError(f"CCCryptorCreateWithMode failed with status {status}")

    try:
        out_buf = ctypes.create_string_buffer(len(plaintext))
        moved = ctypes.c_size_t(0)
        status = CCCryptorUpdate(
            cryptor,
            plaintext,
            len(plaintext),
            out_buf,
            len(plaintext),
            ctypes.byref(moved),
        )
        if status != K_CC_SUCCESS:
            raise RuntimeError(f"CCCryptorUpdate failed with status {status}")

        final_moved = ctypes.c_size_t(0)
        remaining = len(plaintext) - moved.value
        out_tail = ctypes.c_void_p(ctypes.addressof(out_buf) + moved.value)
        status = CCCryptorFinal(
            cryptor,
            out_tail,
            remaining,
            ctypes.byref(final_moved),
        )
        if status != K_CC_SUCCESS:
            raise RuntimeError(f"CCCryptorFinal failed with status {status}")

        total_moved = moved.value + final_moved.value
        if total_moved != len(plaintext):
            raise RuntimeError(f"Unexpected CTR output length: {total_moved} != {len(plaintext)}")
        return out_buf.raw[:total_moved]
    finally:
        CCCryptorRelease(cryptor)


def format_c_array(name: str, data: bytes, per_line: int = 16) -> str:
    lines = [f"static const uint8_t {name}[{len(data)}] = {{"]
    for i in range(0, len(data), per_line):
        chunk = ", ".join(f"0x{b:02X}" for b in data[i : i + per_line])
        lines.append(f"    {chunk},")
    lines.append("};")
    return "\n".join(lines)


def write_atomic(path: str, content: str) -> None:
    out_dir = os.path.dirname(os.path.abspath(path))
    os.makedirs(out_dir, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".rl_mfi_vault_", suffix=".tmp", dir=out_dir)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(content)
        os.replace(tmp_path, path)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


def build_empty_header() -> str:
    return (
        "/* Auto-generated by embed_mfi_vault.py — do not edit. */\n"
        "#ifndef RL_MFI_VAULT_DATA_H\n"
        "#define RL_MFI_VAULT_DATA_H\n\n"
        "#include <stdint.h>\n\n"
        "#define RL_MFI_VAULT_PRESENT 0\n\n"
        "#endif /* RL_MFI_VAULT_DATA_H */\n"
    )


def build_vault_header(cert_der: bytes, scalar_d: bytes) -> str:
    seed = os.urandom(96)
    aes_key = hashlib.sha256(seed[0:32] + DOMAIN_AES + seed[32:64]).digest()
    mac_key = hashlib.sha256(seed[32:64] + DOMAIN_MAC + seed[64:96]).digest()
    iv = hashlib.sha256(seed[64:96] + DOMAIN_IV + seed[0:32]).digest()[:16]

    plaintext = struct.pack(">I", len(cert_der)) + cert_der + scalar_d
    ciphertext = aes256_ctr_encrypt_commoncrypto(aes_key, iv, plaintext)
    tag = hmac.new(mac_key, iv + ciphertext, hashlib.sha256).digest()

    perm = list(range(96))
    secrets.SystemRandom().shuffle(perm)
    flat = bytearray(96)
    for logical_idx, slot in enumerate(perm):
        flat[slot] = seed[logical_idx] ^ ((slot * 0x5D + 0xA7) & 0xFF)

    seg0 = bytes(flat[0:32])
    seg1 = bytes(flat[32:64])
    seg2 = bytes(flat[64:96])
    perm_bytes = bytes(perm)

    parts = [
        "/* Auto-generated by embed_mfi_vault.py — do not edit. */",
        "#ifndef RL_MFI_VAULT_DATA_H",
        "#define RL_MFI_VAULT_DATA_H",
        "",
        "#include <stdint.h>",
        "",
        "#define RL_MFI_VAULT_PRESENT 1",
        "",
        format_c_array("kRLVSeg0", seg0),
        "",
        format_c_array("kRLVSeg1", seg1),
        "",
        format_c_array("kRLVSeg2", seg2),
        "",
        format_c_array("kRLVPerm", perm_bytes),
        "",
        format_c_array("kRLVTag", tag),
        "",
        format_c_array("kRLVBlob", ciphertext),
        "",
        "#endif /* RL_MFI_VAULT_DATA_H */",
        "",
    ]
    return "\n".join(parts)


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate compile-time encrypted MFi vault header.")
    parser.add_argument("--cert", required=True, help="Path to DER PKCS#7 certificate.p7b")
    parser.add_argument("--key", required=True, help="Path to unencrypted DER PKCS#8 identity.pk8")
    parser.add_argument("--out", required=True, help="Output header path (RLMFiVaultData.h)")
    parser.add_argument("--config", required=True, help="Xcode CONFIGURATION (Debug/Release)")
    args = parser.parse_args()

    cert_exists = os.path.isfile(args.cert)
    key_exists = os.path.isfile(args.key)

    if cert_exists != key_exists:
        missing = args.key if cert_exists else args.cert
        present = args.cert if cert_exists else args.key
        print(
            f"error: Incomplete MFi-v3 credential pair — found '{present}' but missing '{missing}'.",
            file=sys.stderr,
        )
        return 1

    if not cert_exists and not key_exists:
        is_debug = args.config.strip().lower() == "debug"
        allow_empty = os.environ.get("ALLOW_EMPTY_MFI_VAULT", "") == "1"
        if not is_debug and not allow_empty:
            print(
                f"error: {args.config} build requires valid MFi-v3 credentials at "
                f"'{args.cert}' and '{args.key}' (set ALLOW_EMPTY_MFI_VAULT=1 only for CI smoke builds).",
                file=sys.stderr,
            )
            return 1
        write_atomic(args.out, build_empty_header())
        mode_note = args.config if is_debug else f"{args.config}, ALLOW_EMPTY_MFI_VAULT=1"
        print(f"note: MFi-v3 credentials not found ({mode_note}); generated empty vault header.")
        return 0

    try:
        with open(args.cert, "rb") as f:
            cert_der = f.read()
        with open(args.key, "rb") as f:
            key_der = f.read()

        if not (1 <= len(cert_der) <= MAX_IDENTITY_BYTES):
            raise ValueError(
                f"certificate.p7b size {len(cert_der)} out of bounds (expected 1..{MAX_IDENTITY_BYTES})"
            )
        if not (1 <= len(key_der) <= MAX_IDENTITY_BYTES):
            raise ValueError(
                f"identity.pk8 size {len(key_der)} out of bounds (expected 1..{MAX_IDENTITY_BYTES})"
            )
        if cert_der.lstrip().startswith(b"-----BEGIN"):
            raise ValueError("certificate.p7b is PEM text; expected raw DER PKCS#7")
        if key_der.lstrip().startswith(b"-----BEGIN"):
            raise ValueError("identity.pk8 is PEM text; expected unencrypted raw DER PKCS#8")

        certs = extract_pkcs7_certificates(cert_der)
        scalar_d = extract_pkcs8_p256_scalar(key_der)
        derived_pub = p256_scalar_mult_base(int.from_bytes(scalar_d, "big"))

        matching_leaves = 0
        for cert in certs:
            is_ca, pub_point = parse_x509_ca_and_p256_pubkey(cert)
            if not is_ca and pub_point is not None and pub_point == derived_pub:
                matching_leaves += 1

        if matching_leaves != 1:
            raise ValueError(
                f"Private key must match exactly one non-CA P-256 leaf certificate (matched {matching_leaves})"
            )

        header = build_vault_header(cert_der, scalar_d)
        write_atomic(args.out, header)
        print(
            f"note: Embedded encrypted MFi-v3 vault ({len(certs)} cert(s) in container, "
            f"{len(cert_der)}B container) for {args.config}."
        )
        return 0
    except Exception as exc:
        print(f"error: MFi-v3 vault generation failed: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
