#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Reloc MFi-v3 凭据校验脚本
# 校验 certificate.p7b (DER PKCS#7) 与 identity.pk8 (未加密 DER PKCS#8 EC P-256)
# 的 ASN.1 结构、证书链、有效期与状态、吊销端点、公私钥匹配及 32B 挑战签名自检。
# 全程不打印任何私钥字节/标量，临时文件存放在 0700 临时目录并自动清理。
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DEFAULT_CERT="$REPO_ROOT/Reloc/Resources/MFi/certificate.p7b"
DEFAULT_KEY="$REPO_ROOT/Reloc/Resources/MFi/identity.pk8"

ENABLE_OCSP=0
POSITIONAL_ARGS=()

usage() {
  cat <<'EOF'
用法: ./scripts/verify_mfi.sh [certificate.p7b] [identity.pk8] [--ocsp]

默认路径:
  certificate.p7b -> <repo_root>/Reloc/Resources/MFi/certificate.p7b
  identity.pk8    -> <repo_root>/Reloc/Resources/MFi/identity.pk8

选项:
  --ocsp          若证书包含 OCSP URI 且包内存在签发者证书，尝试联网查询 OCSP 吊销状态
  -h, --help      显示此帮助信息

退出码:
  0               所有必选校验项均通过
  1               存在格式、有效期、公私钥不匹配或签名自检失败项
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ocsp)
      ENABLE_OCSP=1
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

if [[ "$file_ok" -ne 1 ]]; then
  section "4. 校验汇总"
  fail "基础文件检查未通过（错误数: $ERRORS）"
  exit 1
fi

# 使用 Python 严格复刻 RLASN1DER.m 的 DER 解析，提取 PKCS#7 证书并校验 PKCS#8 结构
ASN1_JSON="$TMP_DIR/asn1_report.json"
"$PYTHON_BIN" - "$CERT_PATH" "$KEY_PATH" "$TMP_DIR" > "$ASN1_JSON" <<'PY'
import json
import os
import sys

cert_path, key_path, tmp_dir = sys.argv[1], sys.argv[2], sys.argv[3]

OID_SIGNED_DATA = bytes([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x02])
OID_EC_PUBLIC_KEY = bytes([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01])
OID_PRIME256V1 = bytes([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07])
OID_BASIC_CONSTRAINTS = bytes([0x55, 0x1D, 0x13])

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

def is_cert_ca(cert_der: bytes) -> bool:
    try:
        total = len(cert_der)
        tag, voff, _, end = read_der(cert_der, total, 0)
        if tag != 0x30:
            return False
        t_tag, t_voff, _, t_end = read_der(cert_der, end, voff)
        if t_tag != 0x30:
            return False
        cursor = t_voff
        while cursor < t_end:
            f_tag, f_voff, _, f_end = read_der(cert_der, t_end, cursor)
            if f_tag == 0xA3:
                e_tag, e_voff, _, e_end = read_der(cert_der, f_end, f_voff)
                if e_tag != 0x30:
                    return False
                ec = e_voff
                while ec < e_end:
                    x_tag, x_voff, _, x_end = read_der(cert_der, e_end, ec)
                    if x_tag != 0x30:
                        break
                    o_tag, o_voff, o_vlen, o_end = read_der(cert_der, x_end, x_voff)
                    if o_tag == 0x06 and cert_der[o_voff:o_voff + o_vlen] == OID_BASIC_CONSTRAINTS:
                        n_tag, n_voff, n_vlen, n_end = read_der(cert_der, x_end, o_end)
                        if n_tag == 0x01:
                            n_tag, n_voff, n_vlen, n_end = read_der(cert_der, x_end, n_end)
                        if n_tag == 0x04:
                            bc_tag, bc_voff, bc_vlen, bc_end = read_der(cert_der, n_end, n_voff)
                            if bc_tag == 0x30 and bc_vlen > 0:
                                ca_tag, ca_voff, ca_vlen, _ = read_der(cert_der, bc_end, bc_voff)
                                if ca_tag == 0x01 and ca_vlen == 1:
                                    return cert_der[ca_voff] != 0
                        return False
                    ec = x_end
                return False
            cursor = f_end
    except Exception:
        return False
    return False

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
}

# 1) Parse PKCS#7 DER
p7_bytes = open(cert_path, "rb").read()
if p7_bytes.lstrip().startswith(b"-----BEGIN"):
    report["p7b_is_pem"] = True
    report["p7b_error"] = "检测到 PEM 文本格式，Reloc 要求原始 DER 编码 PKCS#7（可用 openssl pkcs7 -inform PEM -outform DER 转换）"
else:
    try:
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
        for idx, cder in enumerate(extracted):
            out_der = os.path.join(tmp_dir, f"cert_{idx}.der")
            with open(out_der, "wb") as f:
                f.write(cder)
            report["certs"].append({
                "index": idx,
                "der_path": out_der,
                "size": len(cder),
                "is_ca": is_cert_ca(cder),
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

print(json.dumps(report, ensure_ascii=False))
PY

P7B_OK="$("$PYTHON_BIN" -c 'import json,sys; d=json.load(open(sys.argv[1])); print(1 if d["p7b_ok"] else 0)' "$ASN1_JSON")"
PK8_OK="$("$PYTHON_BIN" -c 'import json,sys; d=json.load(open(sys.argv[1])); print(1 if d["pk8_ok"] else 0)' "$ASN1_JSON")"
CERT_COUNT="$("$PYTHON_BIN" -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d["certs"]))' "$ASN1_JSON")"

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

# ==============================================================================
# 阶段 2：证书链、有效期与状态逐张解析
# ==============================================================================
section "2. 证书链详情、有效期与状态检查"

MATCHED_LEAF_INDICES=()
LEAF_VALIDITY_SUMMARY="未知"
ANY_APPLE_ISSUER=0

if [[ "$P7B_OK" -eq 1 && "$CERT_COUNT" -gt 0 ]]; then
  for ((i = 0; i < CERT_COUNT; i++)); do
    CERT_DER="$TMP_DIR/cert_${i}.der"
    CERT_PEM="$TMP_DIR/cert_${i}.pem"
    CERT_PUB_PEM="$TMP_DIR/cert_${i}_pub.pem"

    if ! "$OPENSSL_BIN" x509 -inform DER -in "$CERT_DER" -out "$CERT_PEM" 2>/dev/null; then
      fail "证书 #$((i + 1)) 无法被 OpenSSL 解析为 X.509 证书"
      continue
    fi

    IS_CA="$("$PYTHON_BIN" -c 'import json,sys; d=json.load(open(sys.argv[1])); print(1 if d["certs"][int(sys.argv[2])]["is_ca"] else 0)' "$ASN1_JSON" "$i")"
    if [[ "$IS_CA" -eq 1 ]]; then
      ROLE_LABEL="CA 证书 (BasicConstraints CA:TRUE)"
    else
      ROLE_LABEL="Leaf 叶子证书 (非 CA)"
    fi

    SUBJECT="$("$OPENSSL_BIN" x509 -in "$CERT_PEM" -noout -subject -nameopt RFC2253 2>/dev/null | sed 's/^subject= *//')"
    ISSUER="$("$OPENSSL_BIN" x509 -in "$CERT_PEM" -noout -issuer -nameopt RFC2253 2>/dev/null | sed 's/^issuer= *//')"
    SERIAL="$("$OPENSSL_BIN" x509 -in "$CERT_PEM" -noout -serial 2>/dev/null | sed 's/^serial=//')"
    FP256="$("$OPENSSL_BIN" x509 -in "$CERT_PEM" -noout -fingerprint -sha256 2>/dev/null | sed 's/^.*=//')"
    NOT_BEFORE="$("$OPENSSL_BIN" x509 -in "$CERT_PEM" -noout -startdate 2>/dev/null | sed 's/^notBefore=//')"
    NOT_AFTER="$("$OPENSSL_BIN" x509 -in "$CERT_PEM" -noout -enddate 2>/dev/null | sed 's/^notAfter=//')"
    CERT_TEXT="$("$OPENSSL_BIN" x509 -in "$CERT_PEM" -noout -text 2>/dev/null || true)"

    if [[ "$ISSUER" == *"Apple"* || "$ISSUER" == *"MFi"* || "$SUBJECT" == *"Apple"* || "$SUBJECT" == *"MFi"* ]]; then
      ANY_APPLE_ISSUER=1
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
# 检查最后 65 字节是否为未压缩 EC 点 0x04 || X || Y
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
    echo "  公钥    : $PUB_DESC"
    echo "  生效时间: $NOT_BEFORE"
    echo "  到期时间: $NOT_AFTER"

    # 精确有效期状态判断（支持 RFC 5280 9999-12-31 永久有效期）
    DATE_EVAL="$("$PYTHON_BIN" - "$NOT_BEFORE" "$NOT_AFTER" <<'PY'
import sys
from datetime import datetime, timezone

nb_raw, na_raw = sys.argv[1].strip(), sys.argv[2].strip()

def parse_ossl_date(s: str) -> datetime:
    # OpenSSL format: "Dec 31 23:59:59 9999 GMT" or "Nov  1 00:00:00 2025 GMT"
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
    if [[ -n "$KU_LINE" ]]; then
      echo "  KeyUsage: $KU_LINE"
    fi
    if [[ -n "$EKU_LINE" ]]; then
      echo "  ExtUsage: $EKU_LINE"
    fi

    # OCSP / CRL 吊销信息检查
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
          warn "已开启 --ocsp，但 .p7b 内未包含签发者证书，无法构造 OCSP 请求"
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

  # 证书链内部签发关系验证
  echo ""
  if [[ "$CERT_COUNT" -ge 2 ]]; then
    CHAIN_LINKS=0
    for ((i = 0; i < CERT_COUNT; i++)); do
      C_PEM="$TMP_DIR/cert_${i}.pem"
      [[ -f "$C_PEM" ]] || continue
      C_SUBJ="$("$OPENSSL_BIN" x509 -in "$C_PEM" -noout -subject -nameopt RFC2253 2>/dev/null | sed 's/^subject= *//')"
      C_ISS="$("$OPENSSL_BIN" x509 -in "$C_PEM" -noout -issuer -nameopt RFC2253 2>/dev/null | sed 's/^issuer= *//')"
      [[ "$C_SUBJ" == "$C_ISS" ]] && continue
      for ((j = 0; j < CERT_COUNT; j++)); do
        [[ "$j" -eq "$i" ]] && continue
        P_PEM="$TMP_DIR/cert_${j}.pem"
        [[ -f "$P_PEM" ]] || continue
        P_SUBJ="$("$OPENSSL_BIN" x509 -in "$P_PEM" -noout -subject -nameopt RFC2253 2>/dev/null | sed 's/^subject= *//')"
        if [[ "$P_SUBJ" == "$C_ISS" ]]; then
          CHAIN_LINKS=$((CHAIN_LINKS + 1))
          CHAIN_VERIFIED=0
          if "$OPENSSL_BIN" verify -no_check_time -partial_chain -trusted "$P_PEM" "$C_PEM" >/dev/null 2>&1; then
            CHAIN_VERIFIED=1
          else
            # 兼容 macOS LibreSSL（不支持 -partial_chain / -trusted）及仅含中间 CA 的部分证书链：
            # 直接提取 TBSCertificate 与 signatureValue，用上级证书公钥按签名算法验签
            if "$PYTHON_BIN" - "$TMP_DIR/cert_${i}.der" "$TMP_DIR/cert_${j}_pub.pem" "$TMP_DIR" "$OPENSSL_BIN" <<'PY'
import os, subprocess, sys
c_der_path, p_pub_pem, td, ossl = sys.argv[1:5]
buf = open(c_der_path, "rb").read()
def read_der(b, lim, off):
    tag, l = b[off], b[off + 1]
    c = off + 2
    if l & 0x80:
        n = l & 0x7F
        l = int.from_bytes(b[c:c + n], "big")
        c += n
    return tag, c, l, c + l
t, vo, _, end = read_der(buf, len(buf), 0)
assert t == 0x30
tbs_t, _, _, tbs_end = read_der(buf, end, vo)
assert tbs_t == 0x30
tbs_bytes = buf[vo:tbs_end]
alg_t, alg_vo, _, alg_end = read_der(buf, end, tbs_end)
assert alg_t == 0x30
oid_t, oid_vo, oid_vl, _ = read_der(buf, alg_end, alg_vo)
assert oid_t == 0x06
alg_oid = buf[oid_vo:oid_vo + oid_vl]
sig_t, sig_vo, sig_vl, _ = read_der(buf, end, alg_end)
assert sig_t == 0x03 and sig_vl > 1 and buf[sig_vo] == 0x00
sig_bytes = buf[sig_vo + 1:sig_vo + sig_vl]

OID_HASH = {
    bytes([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]): "-sha256", # ecdsa-with-SHA256
    bytes([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x03]): "-sha384", # ecdsa-with-SHA384
    bytes([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x04]): "-sha512", # ecdsa-with-SHA512
    bytes([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x01]): "-sha1",         # ecdsa-with-SHA1
    bytes([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B]): "-sha256", # sha256WithRSAEncryption
    bytes([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0C]): "-sha384", # sha384WithRSAEncryption
    bytes([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0D]): "-sha512", # sha512WithRSAEncryption
    bytes([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x05]): "-sha1",   # sha1WithRSAEncryption
}
hflag = OID_HASH.get(alg_oid)
if not hflag:
    sys.exit(2)
tbs_f = os.path.join(td, "tbs.bin")
sig_f = os.path.join(td, "cert_sig.bin")
open(tbs_f, "wb").write(tbs_bytes)
open(sig_f, "wb").write(sig_bytes)
r = subprocess.run([ossl, "dgst", hflag, "-verify", p_pub_pem, "-signature", sig_f, tbs_f],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
sys.exit(r.returncode)
PY
            then
              CHAIN_VERIFIED=1
            fi
          fi
          if [[ "$CHAIN_VERIFIED" -eq 1 ]]; then
            ok "证书链签名校验通过: 证书 #$((i + 1)) <- 由证书 #$((j + 1)) 签发"
          else
            fail "证书链签名校验失败: 证书 #$((i + 1)) 的签名无法通过证书 #$((j + 1)) 验证"
          fi
        fi
      done
    done
    if [[ "$CHAIN_LINKS" -eq 0 ]]; then
      warn "容器内有 ${CERT_COUNT} 张证书，但未检测到上下级签发关联"
    fi
  else
    info "容器内仅含 1 张证书（上级 Apple MFi 中间/根证书将在 iOS 握手阶段由系统信任库校验证书链）"
  fi

  if [[ "$ANY_APPLE_ISSUER" -eq 1 ]]; then
    ok "证书 Subject/Issuer 包含 Apple / MFi 标识信息"
  else
    warn "证书 Subject/Issuer 未包含 Apple / MFi 标识（若是自签测试证书，iOS 系统 iAP2 鉴权将会拒绝）"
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
        # 校验 DER ECDSA 签名可无损解码为 64 字节原始 r || s（对齐 RLDERDecodeECDSASignatureToRawRS）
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
echo "  证书数量      : ${CERT_COUNT}"
echo "  匹配叶子证书数: ${#MATCHED_LEAF_INDICES[@]}"
echo "  叶子有效期状态: ${LEAF_VALIDITY_SUMMARY}"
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
