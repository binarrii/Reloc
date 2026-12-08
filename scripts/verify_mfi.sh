#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Reloc MFi-v3 凭据校验脚本
# 校验 certificate.p7b (DER PKCS#7) 与 identity.pk8 (未加密 DER PKCS#8 EC P-256)
# 的 ASN.1 结构、证书链（含外部 --cafile 根/中间 CA、AKI↔SKI、pathlen 约束）、
# Apple MFi/iAP 专有扩展 OID、有效期与状态、吊销端点、公私钥匹配及 32B 挑战签名自检。
# 全程不打印任何私钥字节/标量，临时文件存放在 0700 临时目录并自动清理。
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DEFAULT_CERT="$REPO_ROOT/Reloc/Resources/MFi/certificate.p7b"
DEFAULT_KEY="$REPO_ROOT/Reloc/Resources/MFi/identity.pk8"

ENABLE_OCSP=0
EXTRA_CA_FILES=()
POSITIONAL_ARGS=()

usage() {
  cat <<'EOF'
用法: ./scripts/verify_mfi.sh [certificate.p7b] [identity.pk8] [--cafile <ca.pem|der|p7b>]... [--ocsp]

默认路径:
  certificate.p7b -> <repo_root>/Reloc/Resources/MFi/certificate.p7b
  identity.pk8    -> <repo_root>/Reloc/Resources/MFi/identity.pk8

选项:
  --cafile <path> 指定外部根 CA / 中间 CA 证书文件用于完整证书链验签（可重复传入多次；
                  支持单张/多张 PEM 证书束、单张 DER X.509 证书或 DER PKCS#7 .p7b）
  --ocsp          若证书包含 OCSP URI 且存在签发者证书（包内或 --cafile），尝试联网查询 OCSP 状态
  -h, --help      显示此帮助信息

退出码:
  0               所有必选校验项均通过
  1               存在格式、有效期、证书链验签、公私钥不匹配或签名自检失败项
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ocsp)
      ENABLE_OCSP=1
      shift
      ;;
    --cafile)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "错误: --cafile 需要指定证书文件路径" >&2
        usage >&2
        exit 1
      fi
      EXTRA_CA_FILES+=("$2")
      shift 2
      ;;
    --cafile=*)
      ca_val="${1#*=}"
      if [[ -z "$ca_val" ]]; then
        echo "错误: --cafile 需要指定证书文件路径" >&2
        usage >&2
        exit 1
      fi
      EXTRA_CA_FILES+=("$ca_val")
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      while [[ $# -gt 0 ]]; do
        POSITIONAL_ARGS+=("$1")
        shift
      done
      ;;
    -*)
      echo "错误: 未知选项 '$1'" >&2
      usage >&2
      exit 1
      ;;
    *)
      POSITIONAL_ARGS+=("$1")
      shift
      ;;
  esac
done

if [[ ${#POSITIONAL_ARGS[@]} -gt 2 ]]; then
  echo "错误: 参数过多（最多指定 certificate.p7b 与 identity.pk8 两个路径）" >&2
  usage >&2
  exit 1
fi

CERT_PATH="${POSITIONAL_ARGS[0]:-$DEFAULT_CERT}"
KEY_PATH="${POSITIONAL_ARGS[1]:-$DEFAULT_KEY}"

# 终端配色（非 TTY 自动关闭）
if [[ -t 1 ]]; then
  C_RESET=$'\033[0m'
  C_BOLD=$'\033[1m'
  C_DIM=$'\033[2m'
  C_RED=$'\033[31m'
  C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'
  C_CYAN=$'\033[36m'
else
  C_RESET="" C_BOLD="" C_DIM="" C_RED="" C_GREEN="" C_YELLOW="" C_CYAN=""
fi

ERRORS=0
WARNINGS=0

ok()   { echo "${C_GREEN}[PASS]${C_RESET} $*"; }
warn() { echo "${C_YELLOW}[WARN]${C_RESET} $*"; WARNINGS=$((WARNINGS + 1)); }
fail() { echo "${C_RED}[FAIL]${C_RESET} $*"; ERRORS=$((ERRORS + 1)); }
info() { echo "${C_CYAN}[INFO]${C_RESET} $*"; }
section() {
  echo ""
  echo "${C_BOLD}=== $* ===${C_RESET}"
}

# 依赖检查
OPENSSL_BIN="$(command -v openssl || true)"
if [[ -z "$OPENSSL_BIN" && -x /usr/bin/openssl ]]; then
  OPENSSL_BIN="/usr/bin/openssl"
fi
if [[ -z "$OPENSSL_BIN" ]]; then
  echo "错误: 未找到 openssl 命令" >&2
  exit 1
fi

PYTHON_BIN="$(command -v python3 || true)"
if [[ -z "$PYTHON_BIN" ]]; then
  echo "错误: 未找到 python3 命令" >&2
  exit 1
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/reloc-mfi-verify.XXXXXX")"
chmod 700 "$TMP_DIR"
trap 'rm -rf "$TMP_DIR"' EXIT INT TERM

echo "${C_BOLD}Reloc MFi-v3 凭据校验工具${C_RESET}"
echo "${C_DIM}OpenSSL: $("$OPENSSL_BIN" version)${C_RESET}"
echo "证书文件: $CERT_PATH"
echo "私钥文件: $KEY_PATH"
if [[ ${#EXTRA_CA_FILES[@]} -gt 0 ]]; then
  for ca_f in "${EXTRA_CA_FILES[@]}"; do
    echo "外部 CA : $ca_f"
  done
fi

# ==============================================================================
# 阶段 1：文件基础检查 & ASN.1 DER 容器合规校验（对齐 RLASN1DER / RLMFiSigner）
# ==============================================================================
section "1. 文件与 ASN.1 DER 容器校验"

file_ok=1
for pair in "certificate.p7b|$CERT_PATH" "identity.pk8|$KEY_PATH"; do
  label="${pair%%|*}"
  fpath="${pair#*|}"
  if [[ ! -f "$fpath" || ! -r "$fpath" ]]; then
    fail "$label 不存在或不可读: $fpath"
    file_ok=0
    continue
  fi
  fsize="$(wc -c < "$fpath" | tr -d '[:space:]')"
  if [[ "$fsize" -lt 1 || "$fsize" -gt 16384 ]]; then
    fail "$label 大小异常 (${fsize} 字节，Reloc 要求 1..16384 字节)"
    file_ok=0
  else
    ok "$label 文件可读，大小 ${fsize} 字节（符合 1..16384 字节限制）"
  fi
done

if [[ ${#EXTRA_CA_FILES[@]} -gt 0 ]]; then
  for ca_f in "${EXTRA_CA_FILES[@]}"; do
    if [[ ! -f "$ca_f" || ! -r "$ca_f" ]]; then
      fail "外部 CA 文件不存在或不可读: $ca_f"
      file_ok=0
    fi
  done
fi

if [[ "$file_ok" -ne 1 ]]; then
  section "4. 校验汇总"
  fail "基础文件检查未通过（错误数: $ERRORS）"
  exit 1
fi

# 使用 Python 严格复刻 RLASN1DER.m 的 DER 解析，提取 PKCS#7 证书、X.509 扩展、外部 CA 并校验 PKCS#8 结构
ASN1_JSON="$TMP_DIR/asn1_report.json"
PY_ARGS=("$CERT_PATH" "$KEY_PATH" "$TMP_DIR")
if [[ ${#EXTRA_CA_FILES[@]} -gt 0 ]]; then
  PY_ARGS+=("${EXTRA_CA_FILES[@]}")
fi

"$PYTHON_BIN" - "${PY_ARGS[@]}" > "$ASN1_JSON" <<'PY'
import base64
import json
import os
import re
import sys

cert_path, key_path, tmp_dir = sys.argv[1], sys.argv[2], sys.argv[3]
extra_ca_paths = sys.argv[4:]

OID_SIGNED_DATA = bytes([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x02])
OID_EC_PUBLIC_KEY = bytes([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01])
OID_PRIME256V1 = bytes([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07])

def read_der(buf: bytes, limit: int, offset: int):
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

def decode_oid(oid_bytes: bytes) -> str:
    if not oid_bytes:
        return ""
    first = oid_bytes[0]
    arcs = [first // 40, first % 40]
    val = 0
    for b in oid_bytes[1:]:
        val = (val << 7) | (b & 0x7F)
        if not (b & 0x80):
            arcs.append(val)
            val = 0
    return ".".join(str(a) for a in arcs)

def format_colon_hex(data: bytes) -> str:
    return ":".join(f"{b:02X}" for b in data)

def describe_apple_oid(oid: str) -> str:
    if oid == "1.2.840.113635.100.6.59.1":
        return "Apple iAP SW Auth General Capabilities"
    if oid == "1.2.840.113635.100.6.36" or oid.startswith("1.2.840.113635.100.6.36."):
        return "Apple MFi Accessory Auth Capabilities"
    if oid.startswith("1.2.840.113635.100.6."):
        return "Apple Custom Certificate Extension"
    return "Apple PKI Extension"

def parse_cert_extensions(cert_der: bytes) -> dict:
    info = {
        "is_ca": False,
        "pathlen": None,
        "ski": None,
        "aki": None,
        "apple_exts": [],
    }
    try:
        total = len(cert_der)
        tag, voff, _, end = read_der(cert_der, total, 0)
        if tag != 0x30:
            return info
        t_tag, t_voff, _, t_end = read_der(cert_der, end, voff)
        if t_tag != 0x30:
            return info
        cursor = t_voff
        while cursor < t_end:
            f_tag, f_voff, _, f_end = read_der(cert_der, t_end, cursor)
            if f_tag == 0xA3:
                e_tag, e_voff, _, e_end = read_der(cert_der, f_end, f_voff)
                if e_tag != 0x30:
                    return info
                ec = e_voff
                while ec < e_end:
                    x_tag, x_voff, _, x_end = read_der(cert_der, e_end, ec)
                    if x_tag != 0x30:
                        break
                    o_tag, o_voff, o_vlen, o_end = read_der(cert_der, x_end, x_voff)
                    if o_tag == 0x06:
                        oid_str = decode_oid(cert_der[o_voff:o_voff + o_vlen])
                        n_tag, n_voff, n_vlen, n_end = read_der(cert_der, x_end, o_end)
                        critical = False
                        if n_tag == 0x01:
                            critical = (n_vlen == 1 and cert_der[n_voff] != 0)
                            n_tag, n_voff, n_vlen, n_end = read_der(cert_der, x_end, n_end)
                        if n_tag == 0x04:
                            val_bytes = cert_der[n_voff:n_voff + n_vlen]
                            if oid_str == "2.5.29.19":
                                # BasicConstraints ::= SEQUENCE { cA BOOLEAN DEFAULT FALSE, pathLenConstraint INTEGER OPTIONAL }
                                bc_tag, bc_voff, bc_vlen, bc_end = read_der(val_bytes, len(val_bytes), 0)
                                if bc_tag == 0x30 and bc_vlen > 0:
                                    bcur = bc_voff
                                    el_tag, el_voff, el_vlen, el_end = read_der(val_bytes, bc_end, bcur)
                                    if el_tag == 0x01 and el_vlen == 1:
                                        info["is_ca"] = (val_bytes[el_voff] != 0)
                                        bcur = el_end
                                        if bcur < bc_end:
                                            pl_tag, pl_voff, pl_vlen, _ = read_der(val_bytes, bc_end, bcur)
                                            if pl_tag == 0x02 and pl_vlen > 0:
                                                info["pathlen"] = int.from_bytes(val_bytes[pl_voff:pl_voff + pl_vlen], "big", signed=False)
                                    elif el_tag == 0x02 and el_vlen > 0:
                                        info["pathlen"] = int.from_bytes(val_bytes[el_voff:el_voff + el_vlen], "big", signed=False)
                            elif oid_str == "2.5.29.14":
                                # SubjectKeyIdentifier ::= KeyIdentifier (OCTET STRING)
                                s_tag, s_voff, s_vlen, _ = read_der(val_bytes, len(val_bytes), 0)
                                if s_tag == 0x04 and s_vlen > 0:
                                    info["ski"] = format_colon_hex(val_bytes[s_voff:s_voff + s_vlen])
                            elif oid_str == "2.5.29.35":
                                # AuthorityKeyIdentifier ::= SEQUENCE { keyIdentifier [0] IMPLICIT OCTET STRING OPTIONAL, ... }
                                a_tag, a_voff, _, a_end = read_der(val_bytes, len(val_bytes), 0)
                                if a_tag == 0x30:
                                    acur = a_voff
                                    while acur < a_end:
                                        af_tag, af_voff, af_vlen, af_end = read_der(val_bytes, a_end, acur)
                                        if af_tag == 0x80 and af_vlen > 0:
                                            info["aki"] = format_colon_hex(val_bytes[af_voff:af_voff + af_vlen])
                                            break
                                        acur = af_end
                            elif oid_str.startswith("1.2.840.113635."):
                                info["apple_exts"].append({
                                    "oid": oid_str,
                                    "label": describe_apple_oid(oid_str),
                                    "critical": critical,
                                    "value_len": len(val_bytes),
                                })
                    ec = x_end
                return info
            cursor = f_end
    except Exception:
        return info
    return info

def extract_pkcs7_certs_der(p7_bytes: bytes):
    total = len(p7_bytes)
    ci_tag, ci_voff, _, ci_end = read_der(p7_bytes, total, 0)
    if ci_tag != 0x30 or ci_end != total:
        raise ValueError("外层不是覆盖全文件的 ASN.1 SEQUENCE (ContentInfo)")
    ct_tag, ct_voff, ct_vlen, ct_end = read_der(p7_bytes, ci_end, ci_voff)
    if ct_tag != 0x06 or p7_bytes[ct_voff:ct_voff + ct_vlen] != OID_SIGNED_DATA:
        raise ValueError("PKCS#7 contentType 不是 SignedData (1.2.840.113549.1.7.2)")
    ex_tag, ex_voff, _, ex_end = read_der(p7_bytes, ci_end, ct_end)
    if ex_tag != 0xA0:
        raise ValueError("缺少 PKCS#7 SignedData [0] EXPLICIT 包装")
    sd_tag, sd_voff, _, sd_end = read_der(p7_bytes, ex_end, ex_voff)
    if sd_tag != 0x30:
        raise ValueError("SignedData 不是合法 SEQUENCE")
    cur = sd_voff
    v_tag, _, _, cur = read_der(p7_bytes, sd_end, cur)
    if v_tag != 0x02:
        raise ValueError("缺少 SignedData version")
    da_tag, _, _, cur = read_der(p7_bytes, sd_end, cur)
    if da_tag != 0x31:
        raise ValueError("缺少 SignedData digestAlgorithms")
    ec_tag, _, _, cur = read_der(p7_bytes, sd_end, cur)
    if ec_tag != 0x30:
        raise ValueError("缺少 SignedData encapContentInfo")
    extracted = []
    while cur < sd_end:
        f_tag, f_voff, _, f_end = read_der(p7_bytes, sd_end, cur)
        if f_tag == 0xA0:
            cc = f_voff
            while cc < f_end:
                c_tag, _, _, c_end = read_der(p7_bytes, f_end, cc)
                if c_tag == 0x30:
                    extracted.append(p7_bytes[cc:c_end])
                cc = c_end
            break
        cur = f_end
    if not extracted:
        raise ValueError("PKCS#7 容器中不包含任何 X.509 证书")
    return extracted

report = {
    "p7b_is_pem": False,
    "p7b_ok": False,
    "p7b_error": None,
    "certs": [],
    "pk8_is_pem": False,
    "pk8_ok": False,
    "pk8_error": None,
    "pk8_scalar_len": 0,
    "pk8_has_embedded_pub": False,
    "extra_cas": [],
    "extra_ca_errors": [],
}

# 1) Parse PKCS#7 DER
p7_bytes = open(cert_path, "rb").read()
if p7_bytes.lstrip().startswith(b"-----BEGIN"):
    report["p7b_is_pem"] = True
    report["p7b_error"] = "检测到 PEM 文本格式，Reloc 要求原始 DER 编码 PKCS#7（可用 openssl pkcs7 -inform PEM -outform DER 转换）"
else:
    try:
        extracted = extract_pkcs7_certs_der(p7_bytes)
        for idx, cder in enumerate(extracted):
            out_der = os.path.join(tmp_dir, f"cert_{idx}.der")
            with open(out_der, "wb") as f:
                f.write(cder)
            ext = parse_cert_extensions(cder)
            report["certs"].append({
                "index": idx,
                "der_path": out_der,
                "size": len(cder),
                "is_ca": ext["is_ca"],
                "pathlen": ext["pathlen"],
                "ski": ext["ski"],
                "aki": ext["aki"],
                "apple_exts": ext["apple_exts"],
            })
        report["p7b_ok"] = True
    except Exception as e:
        report["p7b_error"] = str(e)

# 2) Parse PKCS#8 DER (strictly without printing private scalar)
k_bytes = open(key_path, "rb").read()
if k_bytes.lstrip().startswith(b"-----BEGIN"):
    report["pk8_is_pem"] = True
    report["pk8_error"] = "检测到 PEM 文本格式，Reloc 要求未加密 DER 编码 PKCS#8（可用 openssl pkcs8 -topk8 -nocrypt -outform DER 转换）"
else:
    try:
        total = len(k_bytes)
        r_tag, r_voff, _, r_end = read_der(k_bytes, total, 0)
        if r_tag != 0x30 or r_end != total:
            raise ValueError("外层不是覆盖全文件的 ASN.1 SEQUENCE (PrivateKeyInfo)")
        v_tag, v_voff, v_vlen, v_end = read_der(k_bytes, r_end, r_voff)
        if v_tag != 0x02:
            raise ValueError("缺少 PKCS#8 version（可能为加密 PKCS#8 或非 PKCS#8 格式）")
        alg_tag, alg_voff, _, alg_end = read_der(k_bytes, r_end, v_end)
        if alg_tag != 0x30:
            raise ValueError("缺少 PKCS#8 privateKeyAlgorithm")
        ko_tag, ko_voff, ko_vlen, _ = read_der(k_bytes, r_end, alg_end)
        if ko_tag != 0x04:
            raise ValueError("缺少 PKCS#8 privateKey OCTET STRING")

        aoid_tag, aoid_voff, aoid_vlen, aoid_end = read_der(k_bytes, alg_end, alg_voff)
        if aoid_tag != 0x06 or k_bytes[aoid_voff:aoid_voff + aoid_vlen] != OID_EC_PUBLIC_KEY:
            raise ValueError("私钥算法 OID 不是 id-ecPublicKey (1.2.840.10045.2.1)")
        if aoid_end >= alg_end:
            raise ValueError("私钥缺少曲线参数 OID（必须为 prime256v1）")
        poid_tag, poid_voff, poid_vlen, _ = read_der(k_bytes, alg_end, aoid_end)
        if poid_tag != 0x06 or k_bytes[poid_voff:poid_voff + poid_vlen] != OID_PRIME256V1:
            raise ValueError("私钥椭圆曲线不是 P-256 / prime256v1 (1.2.840.10045.3.1.7)")

        inner = k_bytes[ko_voff:ko_voff + ko_vlen]
        s_tag, s_voff, _, s_end = read_der(inner, len(inner), 0)
        if s_tag != 0x30 or s_end != len(inner):
            raise ValueError("内层不是合法 SEC1 ECPrivateKey SEQUENCE")
        sv_tag, sv_voff, sv_vlen, sv_end = read_der(inner, s_end, s_voff)
        if sv_tag != 0x02 or sv_vlen != 1 or inner[sv_voff] != 1:
            raise ValueError("不支持的 SEC1 ECPrivateKey version（应为 1）")
        sc_tag, _, sc_vlen, sc_end = read_der(inner, s_end, sv_end)
        if sc_tag != 0x04 or sc_vlen == 0 or sc_vlen > 32:
            raise ValueError(f"EC P-256 私钥标量长度异常: {sc_vlen} 字节（应为 1..32）")
        has_pub = False
        cur = sc_end
        while cur < s_end:
            opt_tag, _, _, cur = read_der(inner, s_end, cur)
            if opt_tag == 0xA1:
                has_pub = True
        report["pk8_scalar_len"] = sc_vlen
        report["pk8_has_embedded_pub"] = has_pub
        report["pk8_ok"] = True
    except Exception as e:
        report["pk8_error"] = str(e)

# 3) Parse optional --cafile inputs (PEM bundle, DER PKCS#7, or single DER X.509)
ext_idx = 0
pem_cert_re = re.compile(rb"-----BEGIN CERTIFICATE-----(.*?)-----END CERTIFICATE-----", re.DOTALL)
pem_p7_re = re.compile(rb"-----BEGIN PKCS7-----(.*?)-----END PKCS7-----", re.DOTALL)

for ca_path in extra_ca_paths:
    try:
        raw = open(ca_path, "rb").read()
        ders = []
        pem_matches = pem_cert_re.findall(raw)
        if pem_matches:
            for m in pem_matches:
                ders.append(base64.b64decode(b"".join(m.split())))
        elif pem_p7_re.search(raw):
            for m in pem_p7_re.findall(raw):
                p7_der = base64.b64decode(b"".join(m.split()))
                ders.extend(extract_pkcs7_certs_der(p7_der))
        else:
            # Try DER PKCS#7 first, then fallback to single DER X.509 certificate
            try:
                ders.extend(extract_pkcs7_certs_der(raw))
            except Exception:
                t, _, _, end = read_der(raw, len(raw), 0)
                if t == 0x30 and end == len(raw):
                    ders.append(raw)
                else:
                    raise ValueError("无法识别为 PEM 证书束、DER X.509 或 DER PKCS#7")
        if not ders:
            raise ValueError("未提取到任何 X.509 证书")
        for cder in ders:
            out_der = os.path.join(tmp_dir, f"ext_ca_{ext_idx}.der")
            with open(out_der, "wb") as f:
                f.write(cder)
            ext = parse_cert_extensions(cder)
            report["extra_cas"].append({
                "index": ext_idx,
                "source_file": ca_path,
                "der_path": out_der,
                "size": len(cder),
                "is_ca": ext["is_ca"],
                "pathlen": ext["pathlen"],
                "ski": ext["ski"],
                "aki": ext["aki"],
                "apple_exts": ext["apple_exts"],
            })
            ext_idx += 1
    except Exception as e:
        report["extra_ca_errors"].append(f"{ca_path}: {e}")

print(json.dumps(report, ensure_ascii=False))
PY

P7B_OK="$("$PYTHON_BIN" -c 'import json,sys; d=json.load(open(sys.argv[1])); print(1 if d["p7b_ok"] else 0)' "$ASN1_JSON")"
PK8_OK="$("$PYTHON_BIN" -c 'import json,sys; d=json.load(open(sys.argv[1])); print(1 if d["pk8_ok"] else 0)' "$ASN1_JSON")"
CERT_COUNT="$("$PYTHON_BIN" -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d["certs"]))' "$ASN1_JSON")"
EXTRA_CA_COUNT="$("$PYTHON_BIN" -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d["extra_cas"]))' "$ASN1_JSON")"

if [[ "$P7B_OK" -eq 1 ]]; then
  if "$OPENSSL_BIN" pkcs7 -inform DER -in "$CERT_PATH" -print_certs > "$TMP_DIR/p7b_certs.pem" 2>/dev/null; then
    ok "certificate.p7b 为合法 DER PKCS#7 SignedData 容器（共提取 ${CERT_COUNT} 张 X.509 证书）"
  else
    warn "ASN.1 解析提取到 ${CERT_COUNT} 张证书，但 openssl pkcs7 命令返回非零"
  fi
else
  P7B_ERR="$("$PYTHON_BIN" -c 'import json,sys; print(json.load(open(sys.argv[1]))["p7b_error"])' "$ASN1_JSON")"
  fail "certificate.p7b 格式校验失败: $P7B_ERR"
fi

# 检查外部 --cafile 解析结果
EXTRA_CA_ERR_LINES="$("$PYTHON_BIN" -c 'import json,sys
for e in json.load(open(sys.argv[1]))["extra_ca_errors"]:
    print(e)' "$ASN1_JSON")"
if [[ -n "$EXTRA_CA_ERR_LINES" ]]; then
  while IFS= read -r err_line; do
    [[ -n "$err_line" ]] && fail "外部 CA 文件解析失败: $err_line"
  done <<< "$EXTRA_CA_ERR_LINES"
elif [[ "$EXTRA_CA_COUNT" -gt 0 ]]; then
  ok "已从 --cafile 加载 ${EXTRA_CA_COUNT} 张外部 CA 证书用于链校验"
fi

KEY_PEM="$TMP_DIR/key.pem"
KEY_PUB_PEM="$TMP_DIR/key_pub.pem"
KEY_PUB_SHA256=""

if [[ "$PK8_OK" -eq 1 ]]; then
  SCALAR_LEN="$("$PYTHON_BIN" -c 'import json,sys; print(json.load(open(sys.argv[1]))["pk8_scalar_len"])' "$ASN1_JSON")"
  HAS_EMB_PUB="$("$PYTHON_BIN" -c 'import json,sys; print("含内嵌公钥" if json.load(open(sys.argv[1]))["pk8_has_embedded_pub"] else "精简格式/不含内嵌公钥")' "$ASN1_JSON")"
  if (umask 077 && "$OPENSSL_BIN" pkey -inform DER -in "$KEY_PATH" -out "$KEY_PEM" 2>/dev/null) \
     && "$OPENSSL_BIN" pkey -in "$KEY_PEM" -pubout -out "$KEY_PUB_PEM" 2>/dev/null; then
    KEY_PUB_SHA256="$("$OPENSSL_BIN" pkey -pubin -in "$KEY_PUB_PEM" -outform DER 2>/dev/null | "$OPENSSL_BIN" dgst -sha256 | awk '{print $NF}')"
    ok "identity.pk8 为未加密 DER PKCS#8 EC P-256 (prime256v1) 私钥（标量 ${SCALAR_LEN}B，${HAS_EMB_PUB}）"
    info "私钥推导公钥 SPKI SHA-256: $KEY_PUB_SHA256"
  else
    fail "identity.pk8 无法被 OpenSSL 载入为有效 EC P-256 私钥"
    PK8_OK=0
  fi
else
  PK8_ERR="$("$PYTHON_BIN" -c 'import json,sys; print(json.load(open(sys.argv[1]))["pk8_error"])' "$ASN1_JSON")"
  fail "identity.pk8 格式校验失败: $PK8_ERR"
fi

# 预先转换所有 --cafile 外部证书为 PEM 与公钥 PEM（供 OCSP 及完整证书链验签使用）
if [[ "$EXTRA_CA_COUNT" -gt 0 ]]; then
  for ((k = 0; k < EXTRA_CA_COUNT; k++)); do
    ECA_DER="$TMP_DIR/ext_ca_${k}.der"
    ECA_PEM="$TMP_DIR/ext_ca_${k}.pem"
    ECA_PUB="$TMP_DIR/ext_ca_${k}_pub.pem"
    if "$OPENSSL_BIN" x509 -inform DER -in "$ECA_DER" -out "$ECA_PEM" 2>/dev/null; then
      "$OPENSSL_BIN" x509 -in "$ECA_PEM" -noout -pubkey > "$ECA_PUB" 2>/dev/null || true
    else
      fail "外部 CA 证书 #$((k + 1)) 无法被 OpenSSL 解析为 X.509 证书"
    fi
  done
fi

# ==============================================================================
# 阶段 2：证书详情、有效期、Apple 扩展与完整证书链检查
# ==============================================================================
section "2. 证书链详情、有效期与状态检查"

MATCHED_LEAF_INDICES=()
LEAF_VALIDITY_SUMMARY="未知"
CHAIN_STATUS_SUMMARY="未执行"
APPLE_EXT_SUMMARY="未检测到"
ANY_APPLE_MARKER=0
APPLE_OID_COUNT=0

if [[ "$P7B_OK" -eq 1 && "$CERT_COUNT" -gt 0 ]]; then
  for ((i = 0; i < CERT_COUNT; i++)); do
    CERT_DER="$TMP_DIR/cert_${i}.der"
    CERT_PEM="$TMP_DIR/cert_${i}.pem"
    CERT_PUB_PEM="$TMP_DIR/cert_${i}_pub.pem"

    if ! "$OPENSSL_BIN" x509 -inform DER -in "$CERT_DER" -out "$CERT_PEM" 2>/dev/null; then
      fail "证书 #$((i + 1)) 无法被 OpenSSL 解析为 X.509 证书"
      continue
    fi

    META_LINE="$("$PYTHON_BIN" -c 'import json,sys
c = json.load(open(sys.argv[1]))["certs"][int(sys.argv[2])]
pl = "" if c["pathlen"] is None else str(c["pathlen"])
is_ca = 1 if c["is_ca"] else 0
ski = c["ski"] or ""
aki = c["aki"] or ""
acnt = len(c["apple_exts"])
print(f"{is_ca}|{pl}|{ski}|{aki}|{acnt}")' "$ASN1_JSON" "$i")"
    IFS='|' read -r IS_CA PATHLEN CERT_SKI CERT_AKI CERT_APPLE_CNT <<< "$META_LINE"

    if [[ "$IS_CA" -eq 1 ]]; then
      if [[ -n "$PATHLEN" ]]; then
        ROLE_LABEL="CA 证书 (BasicConstraints CA:TRUE, pathlen=${PATHLEN})"
        BC_DESC="CA:TRUE, pathlen=${PATHLEN}"
      else
        ROLE_LABEL="CA 证书 (BasicConstraints CA:TRUE)"
        BC_DESC="CA:TRUE"
      fi
    else
      ROLE_LABEL="Leaf 叶子证书 (非 CA)"
      BC_DESC="CA:FALSE"
    fi

    SUBJECT="$("$OPENSSL_BIN" x509 -in "$CERT_PEM" -noout -subject -nameopt RFC2253 2>/dev/null | sed 's/^subject= *//')"
    ISSUER="$("$OPENSSL_BIN" x509 -in "$CERT_PEM" -noout -issuer -nameopt RFC2253 2>/dev/null | sed 's/^issuer= *//')"
    SERIAL="$("$OPENSSL_BIN" x509 -in "$CERT_PEM" -noout -serial 2>/dev/null | sed 's/^serial=//')"
    FP256="$("$OPENSSL_BIN" x509 -in "$CERT_PEM" -noout -fingerprint -sha256 2>/dev/null | sed 's/^.*=//')"
    NOT_BEFORE="$("$OPENSSL_BIN" x509 -in "$CERT_PEM" -noout -startdate 2>/dev/null | sed 's/^notBefore=//')"
    NOT_AFTER="$("$OPENSSL_BIN" x509 -in "$CERT_PEM" -noout -enddate 2>/dev/null | sed 's/^notAfter=//')"
    CERT_TEXT="$("$OPENSSL_BIN" x509 -in "$CERT_PEM" -noout -text 2>/dev/null || true)"

    if [[ "$ISSUER" == *"Apple"* || "$ISSUER" == *"MFi"* || "$SUBJECT" == *"Apple"* || "$SUBJECT" == *"MFi"* ]]; then
      ANY_APPLE_MARKER=1
    fi

    # 检查公钥算法、曲线和未压缩 P-256 点格式
    IS_P256=0
    PUB_DESC="未知"
    if "$OPENSSL_BIN" x509 -in "$CERT_PEM" -noout -pubkey > "$CERT_PUB_PEM" 2>/dev/null; then
      CERT_PUB_SHA256="$("$OPENSSL_BIN" pkey -pubin -in "$CERT_PUB_PEM" -outform DER 2>/dev/null | "$OPENSSL_BIN" dgst -sha256 | awk '{print $NF}')"
      PUB_CHECK="$("$PYTHON_BIN" - "$CERT_PUB_PEM" "$OPENSSL_BIN" <<'PY'
import subprocess, sys
pub_pem, openssl_bin = sys.argv[1], sys.argv[2]
der = subprocess.check_output([openssl_bin, "pkey", "-pubin", "-in", pub_pem, "-outform", "DER"], stderr=subprocess.DEVNULL)
txt = subprocess.check_output([openssl_bin, "pkey", "-pubin", "-in", pub_pem, "-text", "-noout"], stderr=subprocess.DEVNULL).decode("utf-8", errors="replace")
oid_ec = bytes([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01])
oid_p256 = bytes([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07])
is_p256 = (oid_ec in der) and (oid_p256 in der)
is_uncompressed = len(der) >= 65 and der[-65] == 0x04
if is_p256 and is_uncompressed:
    print("1|EC P-256 (prime256v1, 65B uncompressed)")
elif is_p256:
    print("0|EC P-256 (非未压缩点格式)")
else:
    first_line = next((l.strip() for l in txt.splitlines() if "Public-Key" in l or "Algorithm" in l), "非 EC P-256")
    print(f"0|{first_line}")
PY
)"
      IS_P256="${PUB_CHECK%%|*}"
      PUB_DESC="${PUB_CHECK#*|}"
    else
      CERT_PUB_SHA256=""
    fi

    echo ""
    echo "${C_BOLD}--- 证书 #$((i + 1)) / ${CERT_COUNT}: ${ROLE_LABEL} ---${C_RESET}"
    echo "  Subject : $SUBJECT"
    echo "  Issuer  : $ISSUER"
    echo "  Serial  : $SERIAL"
    echo "  SHA-256 : $FP256"
    echo "  约束    : BasicConstraints ${BC_DESC}"
    [[ -n "$CERT_SKI" ]] && echo "  SKI     : $CERT_SKI"
    [[ -n "$CERT_AKI" ]] && echo "  AKI     : $CERT_AKI"
    echo "  公钥    : $PUB_DESC"
    echo "  生效时间: $NOT_BEFORE"
    echo "  到期时间: $NOT_AFTER"

    # Apple MFi / iAP 专有扩展 OID 展示
    if [[ "$CERT_APPLE_CNT" -gt 0 ]]; then
      ANY_APPLE_MARKER=1
      APPLE_OID_COUNT=$((APPLE_OID_COUNT + CERT_APPLE_CNT))
      APPLE_LINES="$("$PYTHON_BIN" -c 'import json,sys
c = json.load(open(sys.argv[1]))["certs"][int(sys.argv[2])]
for e in c["apple_exts"]:
    crit = "critical" if e["critical"] else "non-critical"
    oid, lbl, vlen = e["oid"], e["label"], e["value_len"]
    print(f"{oid} ({lbl}, {crit}, {vlen}B)")' "$ASN1_JSON" "$i")"
      while IFS= read -r a_line; do
        [[ -n "$a_line" ]] && echo "  Apple扩展: $a_line"
      done <<< "$APPLE_LINES"
    fi

    # 精确有效期状态判断（支持 RFC 5280 9999-12-31 永久有效期）
    DATE_EVAL="$("$PYTHON_BIN" - "$NOT_BEFORE" "$NOT_AFTER" <<'PY'
import sys
from datetime import datetime, timezone

nb_raw, na_raw = sys.argv[1].strip(), sys.argv[2].strip()

def parse_ossl_date(s: str) -> datetime:
    cleaned = " ".join(s.split())
    for fmt in ("%b %d %H:%M:%S %Y %Z", "%b %d %H:%M:%S %Y GMT"):
        try:
            dt = datetime.strptime(cleaned, fmt)
            return dt.replace(tzinfo=timezone.utc)
        except ValueError:
            pass
    raise ValueError(f"无法解析时间格式: {s}")

try:
    nb = parse_ossl_date(nb_raw)
    na = parse_ossl_date(na_raw)
    now = datetime.now(timezone.utc)
    nb_local = nb.astimezone().strftime("%Y-%m-%d %H:%M:%S %Z")
    na_local = na.astimezone().strftime("%Y-%m-%d %H:%M:%S %Z")
    is_indefinite = (na.year >= 9999)

    if now < nb:
        diff_days = (nb - now).total_seconds() / 86400.0
        print(f"NOT_YET_VALID|尚未生效（距离生效还差 {diff_days:.1f} 天；本地生效时间: {nb_local}）")
    elif now > na:
        diff_days = (now - na).total_seconds() / 86400.0
        print(f"EXPIRED|已过期（已过期 {diff_days:.1f} 天；本地到期时间: {na_local}）")
    else:
        if is_indefinite:
            print(f"INDEFINITE|有效期内 · 长期/永久有效（RFC 5280 9999-12-31；本地生效时间: {nb_local}）")
        else:
            rem_days = (na - now).total_seconds() / 86400.0
            if rem_days < 30.0:
                print(f"EXPIRING_SOON|有效期内但即将过期（剩余 {rem_days:.1f} 天；本地到期时间: {na_local}）")
            else:
                print(f"VALID|有效期内（剩余 {rem_days:.1f} 天；本地到期时间: {na_local}）")
except Exception as e:
    print(f"PARSE_ERROR|{e}")
PY
)"
    DATE_STATE="${DATE_EVAL%%|*}"
    DATE_MSG="${DATE_EVAL#*|}"

    case "$DATE_STATE" in
      VALID|INDEFINITE)
        ok "证书 #$((i + 1)) 有效期状态: $DATE_MSG"
        ;;
      EXPIRING_SOON)
        warn "证书 #$((i + 1)) 有效期状态: $DATE_MSG"
        ;;
      EXPIRED|NOT_YET_VALID|PARSE_ERROR)
        fail "证书 #$((i + 1)) 有效期状态: $DATE_MSG"
        ;;
    esac

    # Key Usage / Extended Key Usage
    KU_LINE="$(printf '%s\n' "$CERT_TEXT" | awk '/X509v3 Key Usage:/{getline; gsub(/^[ \t]+/,""); print; exit}')"
    EKU_LINE="$(printf '%s\n' "$CERT_TEXT" | awk '/X509v3 Extended Key Usage:/{getline; gsub(/^[ \t]+/,""); print; exit}')"
    [[ -n "$KU_LINE" ]] && echo "  KeyUsage: $KU_LINE"
    [[ -n "$EKU_LINE" ]] && echo "  ExtUsage: $EKU_LINE"

    # OCSP / CRL 吊销信息检查（签发者支持在 .p7b 与 --cafile 中共同查找）
    OCSP_URI="$("$OPENSSL_BIN" x509 -in "$CERT_PEM" -noout -ocsp_uri 2>/dev/null || true)"
    CRL_URI="$(printf '%s\n' "$CERT_TEXT" | awk '/Full Name:/{getline; gsub(/^[ \t]+/,""); if ($0 ~ /URI:/) {print; exit}}')"
    if [[ -n "$OCSP_URI" ]]; then
      info "OCSP URI: $OCSP_URI"
      if [[ "$ENABLE_OCSP" -eq 1 ]]; then
        ISSUER_PEM=""
        for ((j = 0; j < CERT_COUNT; j++)); do
          [[ "$j" -eq "$i" ]] && continue
          CAND_PEM="$TMP_DIR/cert_${j}.pem"
          [[ -f "$CAND_PEM" ]] || "$OPENSSL_BIN" x509 -inform DER -in "$TMP_DIR/cert_${j}.der" -out "$CAND_PEM" 2>/dev/null || continue
          CAND_SUBJ="$("$OPENSSL_BIN" x509 -in "$CAND_PEM" -noout -subject -nameopt RFC2253 2>/dev/null | sed 's/^subject= *//')"
          if [[ "$CAND_SUBJ" == "$ISSUER" ]]; then
            ISSUER_PEM="$CAND_PEM"
            break
          fi
        done
        if [[ -z "$ISSUER_PEM" && "$EXTRA_CA_COUNT" -gt 0 ]]; then
          for ((k = 0; k < EXTRA_CA_COUNT; k++)); do
            CAND_PEM="$TMP_DIR/ext_ca_${k}.pem"
            [[ -f "$CAND_PEM" ]] || continue
            CAND_SUBJ="$("$OPENSSL_BIN" x509 -in "$CAND_PEM" -noout -subject -nameopt RFC2253 2>/dev/null | sed 's/^subject= *//')"
            if [[ "$CAND_SUBJ" == "$ISSUER" ]]; then
              ISSUER_PEM="$CAND_PEM"
              break
            fi
          done
        fi
        if [[ -n "$ISSUER_PEM" ]]; then
          OCSP_OUT="$("$OPENSSL_BIN" ocsp -issuer "$ISSUER_PEM" -cert "$CERT_PEM" -url "$OCSP_URI" -noverify -timeout 8 2>&1 || true)"
          if printf '%s\n' "$OCSP_OUT" | grep -qi ": good"; then
            ok "证书 #$((i + 1)) OCSP 在线状态: good（未吊销）"
          elif printf '%s\n' "$OCSP_OUT" | grep -qi ": revoked"; then
            fail "证书 #$((i + 1)) OCSP 在线状态: REVOKED（已吊销！）"
          else
            warn "证书 #$((i + 1)) OCSP 查询未获得明确状态: $(printf '%s' "$OCSP_OUT" | tr '\n' ' ' | cut -c1-160)"
          fi
        else
          warn "已开启 --ocsp，但 .p7b 与 --cafile 中均未找到签发者证书，无法构造 OCSP 请求"
        fi
      fi
    elif [[ -n "$CRL_URI" ]]; then
      info "CRL 分发点: $CRL_URI"
    else
      info "吊销端点: 无公开 OCSP/CRL URI（MFi 凭据由 iOS 内置 Apple MFi Root CA 与系统安全资产离线校验吊销状态）"
    fi

    # 记录与私钥匹配的 Leaf 证书（对齐 RLMFiSigner.m: 非 CA 且 P-256）
    if [[ "$IS_CA" -eq 0 && "$IS_P256" -eq 1 && -n "$KEY_PUB_SHA256" && "$CERT_PUB_SHA256" == "$KEY_PUB_SHA256" ]]; then
      MATCHED_LEAF_INDICES+=("$i")
      LEAF_VALIDITY_SUMMARY="$DATE_STATE ($DATE_MSG)"
    fi
  done

  # ----------------------------------------------------------------------------
  # 证书链拓扑构建与完整签发链校验（包内 + 外部 --cafile + AKI↔SKI + pathlen）
  # ----------------------------------------------------------------------------
  echo ""
  echo "${C_BOLD}--- 证书链构建与签发关系校验 ---${C_RESET}"

  CHAIN_START_IDX=0
  if [[ ${#MATCHED_LEAF_INDICES[@]} -ge 1 ]]; then
    CHAIN_START_IDX="${MATCHED_LEAF_INDICES[0]}"
  fi

  CHAIN_REPORT="$TMP_DIR/chain_report.json"
  "$PYTHON_BIN" - "$ASN1_JSON" "$TMP_DIR" "$OPENSSL_BIN" "$CHAIN_START_IDX" "${#EXTRA_CA_FILES[@]}" > "$CHAIN_REPORT" <<'PY'
import json
import os
import subprocess
import sys
from datetime import datetime, timezone

asn1_json_path, td, ossl, start_idx_s, cafile_arg_cnt_s = sys.argv[1:6]
start_idx = int(start_idx_s)
cafile_arg_cnt = int(cafile_arg_cnt_s)
asn1_data = json.load(open(asn1_json_path))

OID_HASH = {
    bytes([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]): "-sha256",
    bytes([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x03]): "-sha384",
    bytes([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x04]): "-sha512",
    bytes([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x01]): "-sha1",
    bytes([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B]): "-sha256",
    bytes([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0C]): "-sha384",
    bytes([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0D]): "-sha512",
    bytes([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x05]): "-sha1",
}

def read_der(b, lim, off):
    tag, l = b[off], b[off + 1]
    c = off + 2
    if l & 0x80:
        n = l & 0x7F
        l = int.from_bytes(b[c:c + n], "big")
        c += n
    return tag, c, l, c + l

def verify_tbs_signature(child_der_path: str, issuer_pub_pem: str) -> bool:
    try:
        buf = open(child_der_path, "rb").read()
        t, vo, _, end = read_der(buf, len(buf), 0)
        if t != 0x30:
            return False
        tbs_t, _, _, tbs_end = read_der(buf, end, vo)
        if tbs_t != 0x30:
            return False
        tbs_bytes = buf[vo:tbs_end]
        alg_t, alg_vo, _, alg_end = read_der(buf, end, tbs_end)
        if alg_t != 0x30:
            return False
        oid_t, oid_vo, oid_vl, _ = read_der(buf, alg_end, alg_vo)
        if oid_t != 0x06:
            return False
        hflag = OID_HASH.get(buf[oid_vo:oid_vo + oid_vl])
        if not hflag:
            return False
        sig_t, sig_vo, sig_vl, _ = read_der(buf, end, alg_end)
        if sig_t != 0x03 or sig_vl <= 1 or buf[sig_vo] != 0x00:
            return False
        sig_bytes = buf[sig_vo + 1:sig_vo + sig_vl]
        tbs_f = os.path.join(td, "chain_tbs.bin")
        sig_f = os.path.join(td, "chain_sig.bin")
        open(tbs_f, "wb").write(tbs_bytes)
        open(sig_f, "wb").write(sig_bytes)
        r = subprocess.run([ossl, "dgst", hflag, "-verify", issuer_pub_pem, "-signature", sig_f, tbs_f],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return r.returncode == 0
    except Exception:
        return False

def parse_ossl_date(s: str) -> datetime:
    cleaned = " ".join(s.strip().split())
    for fmt in ("%b %d %H:%M:%S %Y %Z", "%b %d %H:%M:%S %Y GMT"):
        try:
            return datetime.strptime(cleaned, fmt).replace(tzinfo=timezone.utc)
        except ValueError:
            pass
    raise ValueError(s)

def inspect_pem_fields(pem_path: str):
    def q(*args):
        return subprocess.check_output([ossl, "x509", "-in", pem_path, "-noout", *args],
                                       stderr=subprocess.DEVNULL).decode("utf-8", errors="replace").strip()
    subj = q("-subject", "-nameopt", "RFC2253").split("=", 1)[1].strip()
    iss = q("-issuer", "-nameopt", "RFC2253").split("=", 1)[1].strip()
    nb = q("-startdate").split("=", 1)[1].strip()
    na = q("-enddate").split("=", 1)[1].strip()
    now = datetime.now(timezone.utc)
    nb_dt, na_dt = parse_ossl_date(nb), parse_ossl_date(na)
    if now < nb_dt:
        date_state = "NOT_YET_VALID"
    elif now > na_dt:
        date_state = "EXPIRED"
    else:
        date_state = "VALID"
    return subj, iss, nb, na, date_state

pool = []
for c in asn1_data["certs"]:
    idx = c["index"]
    pem = os.path.join(td, f"cert_{idx}.pem")
    pub = os.path.join(td, f"cert_{idx}_pub.pem")
    if not (os.path.exists(pem) and os.path.exists(pub)):
        continue
    subj, iss, nb, na, dstate = inspect_pem_fields(pem)
    pool.append({
        "uid": f"p7b:{idx}",
        "source": "p7b",
        "label": f"包内证书 #{idx + 1}",
        "der": c["der_path"],
        "pem": pem,
        "pub": pub,
        "subject": subj,
        "issuer": iss,
        "is_ca": c["is_ca"],
        "pathlen": c["pathlen"],
        "ski": c["ski"],
        "aki": c["aki"],
        "not_before": nb,
        "not_after": na,
        "date_state": dstate,
    })

for c in asn1_data["extra_cas"]:
    idx = c["index"]
    pem = os.path.join(td, f"ext_ca_{idx}.pem")
    pub = os.path.join(td, f"ext_ca_{idx}_pub.pem")
    if not (os.path.exists(pem) and os.path.exists(pub)):
        continue
    subj, iss, nb, na, dstate = inspect_pem_fields(pem)
    pool.append({
        "uid": f"cafile:{idx}",
        "source": "cafile",
        "label": f"外部CA #{idx + 1}",
        "der": c["der_path"],
        "pem": pem,
        "pub": pub,
        "subject": subj,
        "issuer": iss,
        "is_ca": c["is_ca"],
        "pathlen": c["pathlen"],
        "ski": c["ski"],
        "aki": c["aki"],
        "not_before": nb,
        "not_after": na,
        "date_state": dstate,
    })

events = [] # list of (level, message)
chain = []
start_node = next((n for n in pool if n["uid"] == f"p7b:{start_idx}"), pool[0] if pool else None)

if start_node:
    visited = set()
    cur = start_node
    while cur and cur["uid"] not in visited:
        chain.append(cur)
        visited.add(cur["uid"])
        if cur["subject"] == cur["issuer"]:
            break
        # 优先匹配 Subject==Issuer 且 SKI==AKI 的上级；其次匹配 Subject==Issuer 且验签通过者；再次仅 Subject==Issuer（用于报错）
        cands = [n for n in pool if n["uid"] not in visited and n["subject"] == cur["issuer"]]
        if not cands:
            break
        chosen = None
        if cur["aki"]:
            ski_matches = [n for n in cands if n["ski"] == cur["aki"]]
            if ski_matches:
                chosen = next((n for n in ski_matches if verify_tbs_signature(cur["der"], n["pub"])), ski_matches[0])
        if chosen is None:
            chosen = next((n for n in cands if verify_tbs_signature(cur["der"], n["pub"])), cands[0])
        cur = chosen

# 构建拓扑展示字符串
topo_parts = []
for pos, node in enumerate(chain):
    role = "Leaf" if (pos == 0 and not node["is_ca"]) else ("Root CA" if node["subject"] == node["issuer"] else ("CA" if node["is_ca"] else "非CA"))
    topo_parts.append(f"{node['label']} [{role}: {node['subject']}]")

top_node = chain[-1] if chain else None
top_is_self_signed = bool(top_node and top_node["subject"] == top_node["issuer"])
if top_node and not top_is_self_signed:
    aki_hint = f", AKI={top_node['aki']}" if top_node["aki"] else ""
    topo_parts.append(f"[上级未包含: Issuer={top_node['issuer']}{aki_hint}]")

topology = "  -->  ".join(topo_parts)

# 逐跳校验（签名 + CA资格 + pathlen + AKI↔SKI + 外部CA有效期）
all_hops_ok = True
used_cafile = any(n["source"] == "cafile" for n in chain)

for pos in range(len(chain) - 1):
    child = chain[pos]
    parent = chain[pos + 1]
    sig_ok = verify_tbs_signature(child["der"], parent["pub"])
    if sig_ok:
        events.append(("PASS", f"链签名校验通过: {child['label']} <-- 由 {parent['label']} ({parent['subject']}) 签发"))
    else:
        events.append(("FAIL", f"链签名校验失败: {child['label']} 的签名无法通过 {parent['label']} 公钥验证"))
        all_hops_ok = False

    if not parent["is_ca"]:
        events.append(("FAIL", f"CA 约束违规: 签发者 {parent['label']} 缺少 BasicConstraints CA:TRUE"))
        all_hops_ok = False

    # RFC 5280 pathlen: parent 位于 pos+1，其下方与叶子之间的中间 CA 数量为 pos
    if parent["pathlen"] is not None:
        inter_below = pos
        if inter_below <= parent["pathlen"]:
            events.append(("PASS", f"pathlen 约束通过: {parent['label']} 允许 pathlen={parent['pathlen']}，下级中间 CA 数={inter_below}"))
        else:
            events.append(("FAIL", f"pathlen 约束违规: {parent['label']} 限制 pathlen={parent['pathlen']}，但下级存在 {inter_below} 个中间 CA"))
            all_hops_ok = False

    if child["aki"] and parent["ski"]:
        if child["aki"] == parent["ski"]:
            events.append(("PASS", f"AKI ↔ SKI 匹配: {child['label']}.AKI == {parent['label']}.SKI ({child['aki']})"))
        else:
            events.append(("FAIL", f"AKI ↔ SKI 不一致: {child['label']}.AKI={child['aki']} != {parent['label']}.SKI={parent['ski']}"))
            all_hops_ok = False
    elif child["aki"] and not parent["ski"]:
        events.append(("WARN", f"{child['label']} 包含 AKI ({child['aki']})，但 {parent['label']} 未携带 SKI 扩展"))

    if parent["source"] == "cafile" and parent["date_state"] != "VALID":
        events.append(("FAIL", f"外部 CA 证书 {parent['label']} 有效期异常: {parent['date_state']} ({parent['not_before']} ~ {parent['not_after']})"))
        all_hops_ok = False

# 校验自签根证书自签名
root_self_sig_ok = False
if top_is_self_signed and top_node:
    root_self_sig_ok = verify_tbs_signature(top_node["der"], top_node["pub"])
    if root_self_sig_ok and top_node["is_ca"]:
        events.append(("PASS", f"根证书自签名校验通过: {top_node['label']} ({top_node['subject']})"))
    elif not top_node["is_ca"]:
        events.append(("FAIL", f"顶层自签证书 {top_node['label']} 未声明 BasicConstraints CA:TRUE"))
        all_hops_ok = False
    else:
        events.append(("FAIL", f"根证书自签名校验失败: {top_node['label']} ({top_node['subject']})"))
        all_hops_ok = False

# 尝试在 macOS 系统根证书库做辅助探测（仅在未传 --cafile 且未自签闭环时）
macos_sys_verified = False
if cafile_arg_cnt == 0 and not top_is_self_signed and chain and os.path.exists("/usr/bin/security"):
    sys_kc = "/System/Library/Keychains/SystemRootCertificates.keychain"
    if os.path.exists(sys_kc):
        cmd = ["/usr/bin/security", "verify-cert", "-L", "-q", "-k", sys_kc]
        for node in chain:
            cmd.extend(["-c", node["pem"]])
        r = subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if r.returncode == 0:
            macos_sys_verified = True

# 综合链锚点判定
summary = "未知"
if cafile_arg_cnt > 0:
    if not used_cafile:
        events.append(("FAIL", f"已指定 --cafile，但未能将 {start_node['label']} 关联到任何外部 CA 证书（请核对 Issuer={top_node['issuer']}）"))
        summary = "外部 CA 链校验失败（未匹配签发者）"
    elif not all_hops_ok:
        summary = "外部 CA 链校验失败（签名/约束异常）"
    elif top_is_self_signed and root_self_sig_ok:
        events.append(("PASS", f"完整证书链闭环校验通过（共 {len(chain)} 级，已锚定至外部自签根 CA）"))
        summary = f"完整闭环通过 ({len(chain)} 级 -> 外部自签根 CA)"
    elif top_node and top_node["source"] == "cafile":
        events.append(("PASS", f"外部 CA 链校验通过（共 {len(chain)} 级，已锚定至用户提供的 {top_node['label']}）"))
        summary = f"通过 ({len(chain)} 级 -> 外部受信任 CA)"
    else:
        events.append(("FAIL", "已指定 --cafile，但证书链未终止于受信任的外部 CA 锚点"))
        summary = "外部 CA 链校验失败"
else:
    if top_is_self_signed and root_self_sig_ok and all_hops_ok:
        events.append(("PASS", f"容器内完整证书链闭环校验通过（共 {len(chain)} 级，含自签根 CA）"))
        summary = f"完整闭环通过 ({len(chain)} 级)"
    elif macos_sys_verified and all_hops_ok:
        events.append(("PASS", "已通过 macOS 系统根证书库 (SystemRootCertificates.keychain) 完整链验证"))
        summary = f"已通过 macOS 系统根信任库验证 ({len(chain)} 级)"
    else:
        if len(chain) >= 2 and all_hops_ok:
            summary = f"包内 {len(chain)} 级签发通过（上级根 CA 未在包内）"
        elif not all_hops_ok:
            summary = "包内证书链校验失败"
        else:
            summary = "仅单张叶子证书（上级 MFi CA 由 iOS 系统内置）"
        if top_node and not top_is_self_signed:
            aki_info = f"，AKI={top_node['aki']}" if top_node["aki"] else ""
            events.append(("INFO", f"上级 CA 未包含在 .p7b 中（Issuer={top_node['issuer']}{aki_info}）；Apple MFi 专用 Root/Sub-CA 内置于 iOS CoreTrust，若有本地 CA 证书可传 --cafile <ca.pem> 进行离线完整链校验"))

print(json.dumps({
    "topology": topology,
    "events": events,
    "summary": summary,
}, ensure_ascii=False))
PY

  CHAIN_TOPO="$("$PYTHON_BIN" -c 'import json,sys; print(json.load(open(sys.argv[1]))["topology"])' "$CHAIN_REPORT")"
  CHAIN_STATUS_SUMMARY="$("$PYTHON_BIN" -c 'import json,sys; print(json.load(open(sys.argv[1]))["summary"])' "$CHAIN_REPORT")"
  info "证书链拓扑: $CHAIN_TOPO"

  CHAIN_EVENTS="$("$PYTHON_BIN" -c 'import json,sys
for lvl, msg in json.load(open(sys.argv[1]))["events"]:
    print(f"{lvl}|{msg}")' "$CHAIN_REPORT")"
  while IFS='|' read -r ev_lvl ev_msg; do
    [[ -z "$ev_lvl" ]] && continue
    case "$ev_lvl" in
      PASS) ok "$ev_msg" ;;
      WARN) warn "$ev_msg" ;;
      FAIL) fail "$ev_msg" ;;
      INFO) info "$ev_msg" ;;
    esac
  done <<< "$CHAIN_EVENTS"

  if [[ "$APPLE_OID_COUNT" -gt 0 ]]; then
    ok "检测到 ${APPLE_OID_COUNT} 个 Apple 专有证书扩展 OID（1.2.840.113635.*）"
    APPLE_EXT_SUMMARY="检测到 ${APPLE_OID_COUNT} 个 Apple 专有扩展"
  elif [[ "$ANY_APPLE_MARKER" -eq 1 ]]; then
    ok "证书 Subject/Issuer 包含 Apple / MFi 标识信息"
    APPLE_EXT_SUMMARY="Subject/Issuer 含 Apple/MFi 标识（无 1.2.840.113635.* 扩展）"
  else
    warn "证书未检测到 Apple 专有扩展或 Apple/MFi 签发标识（若是自签测试证书，iOS 系统 iAP2 鉴权将会拒绝）"
    APPLE_EXT_SUMMARY="未检测到（疑似非 Apple 签发）"
  fi
fi

# ==============================================================================
# 阶段 3：公私钥唯一匹配与 MFi-v3 32B 挑战签名自检（模拟 0xAA02 -> 0xAA03）
# ==============================================================================
section "3. 公私钥配对与 MFi-v3 挑战签名自检"

SIG_SELF_TEST="未执行"

if [[ "$P7B_OK" -eq 1 && "$PK8_OK" -eq 1 ]]; then
  MATCH_COUNT="${#MATCHED_LEAF_INDICES[@]}"
  if [[ "$MATCH_COUNT" -eq 1 ]]; then
    LEAF_IDX="${MATCHED_LEAF_INDICES[0]}"
    LEAF_PUB_PEM="$TMP_DIR/cert_${LEAF_IDX}_pub.pem"
    ok "identity.pk8 与非 CA P-256 叶子证书唯一匹配（证书 #$((LEAF_IDX + 1))）"

    # 生成与 RLMFiSigner.m 相同的 32 字节预哈希挑战 (0xA5 ^ i)
    CHAL_BIN="$TMP_DIR/challenge.bin"
    SIG_DER="$TMP_DIR/sig.der"
    "$PYTHON_BIN" - "$CHAL_BIN" <<'PY'
import sys
with open(sys.argv[1], "wb") as f:
    f.write(bytes(0xA5 ^ i for i in range(32)))
PY

    if "$OPENSSL_BIN" pkeyutl -sign -inkey "$KEY_PEM" -in "$CHAL_BIN" -out "$SIG_DER" 2>/dev/null; then
      if "$OPENSSL_BIN" pkeyutl -verify -pubin -inkey "$LEAF_PUB_PEM" -in "$CHAL_BIN" -sigfile "$SIG_DER" >/dev/null 2>&1; then
        RAW_RS_CHECK="$("$PYTHON_BIN" - "$SIG_DER" <<'PY'
import sys
buf = open(sys.argv[1], "rb").read()
def read_der(b, lim, off):
    tag, l = b[off], b[off+1]
    c = off + 2
    if l & 0x80:
        n = l & 0x7F
        l = int.from_bytes(b[c:c+n], "big")
        c += n
    return tag, c, l, c + l
def to32(val: bytes) -> bool:
    while len(val) > 0 and val[0] == 0:
        val = val[1:]
    return 0 < len(val) <= 32
try:
    t, vo, _, end = read_der(buf, len(buf), 0)
    assert t == 0x30 and end == len(buf)
    rt, rvo, rvl, rend = read_der(buf, end, vo)
    st, svo, svl, send = read_der(buf, end, rend)
    assert rt == 0x02 and st == 0x02 and send == end
    assert to32(buf[rvo:rvo+rvl]) and to32(buf[svo:svo+svl])
    print("OK")
except Exception as e:
    print(f"ERR:{e}")
PY
)"
        if [[ "$RAW_RS_CHECK" == "OK" ]]; then
          ok "MFi-v3 32 字节预哈希挑战 ECDSA P-256 签名 + 验签 + 64B (r||s) 转换自检通过"
          SIG_SELF_TEST="通过 (64B raw r||s)"
        else
          fail "DER 签名转换为 64B raw r||s 失败: $RAW_RS_CHECK"
          SIG_SELF_TEST="失败"
        fi
      else
        fail "叶子证书公钥验证私钥签名失败"
        SIG_SELF_TEST="失败"
      fi
    else
      fail "私钥执行 ECDSA P-256 预哈希签名失败"
      SIG_SELF_TEST="失败"
    fi
  elif [[ "$MATCH_COUNT" -eq 0 ]]; then
    fail "identity.pk8 未能匹配 PKCS#7 中的任何非 CA P-256 叶子证书（公私钥不匹配或叶子证书被误标为 CA:TRUE）"
  else
    fail "identity.pk8 匹配了 ${MATCH_COUNT} 张非 CA 叶子证书（Reloc 要求严格唯一匹配 1 张）"
  fi
else
  fail "由于阶段 1 格式校验未通过，跳过公私钥配对与签名自检"
fi

# ==============================================================================
# 阶段 4：校验汇总
# ==============================================================================
section "4. 校验汇总"
echo "  证书数量      : ${CERT_COUNT}（外部 CA: ${EXTRA_CA_COUNT}）"
echo "  匹配叶子证书数: ${#MATCHED_LEAF_INDICES[@]}"
echo "  叶子有效期状态: ${LEAF_VALIDITY_SUMMARY}"
echo "  证书链状态    : ${CHAIN_STATUS_SUMMARY}"
echo "  Apple 专有扩展: ${APPLE_EXT_SUMMARY}"
echo "  MFi-v3 签名自检: ${SIG_SELF_TEST}"
echo "  告警数 / 错误数: ${WARNINGS} / ${ERRORS}"
echo ""

if [[ "$ERRORS" -eq 0 ]]; then
  ok "全部必选校验项通过！该凭据满足 Reloc 本地 MFi-v3 加载与签名要求。"
  exit 0
else
  fail "校验未通过（共 ${ERRORS} 项错误，${WARNINGS} 项告警），请根据上方日志排查。"
  exit 1
fi
