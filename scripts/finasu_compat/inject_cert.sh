#!/usr/bin/env bash
# 将 FinaSU 官方管理器签名证书注入内核第二信任槽（EXPECTED_SIZE2 / EXPECTED_HASH2）。
# 不注入时内核仅信任上游 KernelSU 默认槽，FinaSU 管理器会显示"未安装"。
#
# 用法：inject_cert.sh [Kbuild 路径]
# 环境变量（可选）：
#   KSU_CERT_SIZE   get-manager 预提取的证书 DER 尺寸（0x 十六进制）
#   KSU_CERT_HASH   get-manager 预提取的证书 SHA256
#   GH_TOKEN        用于回退查询 GitHub Releases API（避免匿名限流）
set -euo pipefail

KBUILD="${1:-KernelSU/kernel/Kbuild}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

[ -f "$KBUILD" ] || { echo "::error::未找到 FinaSU Kbuild 文件: $KBUILD"; exit 1; }

CERT_SIZE="${KSU_CERT_SIZE:-}"
CERT_HASH="${KSU_CERT_HASH:-}"

if [ -n "$CERT_SIZE" ] && [ -n "$CERT_HASH" ]; then
  echo "使用 get-manager 提取的管理器签名证书: size=$CERT_SIZE sha256=$CERT_HASH"
else
  echo "管理器证书未由 get-manager 传入，回退到 FinaSU 最新 Release APK 提取..."
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT
  REL_APK="$TMP_DIR/manager.apk"

  CURL_AUTH=()
  [ -n "${GH_TOKEN:-}" ] && CURL_AUTH=(-H "Authorization: Bearer $GH_TOKEN")

  REL_JSON=""
  for ATTEMPT in 1 2 3; do
    REL_JSON=$(curl -s --fail --max-time 30 "${CURL_AUTH[@]}" \
      "https://api.github.com/repos/LyraVoid/FinaSU/releases/latest") \
      && [ -n "$REL_JSON" ] && break
    echo "获取 FinaSU Release 信息失败，重试 ($ATTEMPT/3)..."
    REL_JSON=""
    sleep 5
  done
  REL_URL=$(printf '%s' "$REL_JSON" | python3 -c \
    "import json,sys; d=json.load(sys.stdin); print(next(a['browser_download_url'] for a in d.get('assets',[]) if a['name'].endswith('.apk')))" 2>/dev/null || true)
  if [ -z "$REL_URL" ]; then
    echo "::error::无法获取 FinaSU 管理器签名证书：get-manager 未传入且最新 Release 中没有 APK 资产，FinaSU 管理器将无法被内核识别"
    exit 1
  fi
  curl -sL --fail --retry 3 --max-time 300 -o "$REL_APK" "$REL_URL" || {
    echo "::error::下载 FinaSU Release APK 失败，无法提取管理器签名证书"
    exit 1
  }
  CERT_INFO=$(python3 "$SCRIPT_DIR/extract_manager_cert.py" "$REL_APK" | head -n1)
  CERT_SIZE=$(echo "$CERT_INFO" | awk '{print $1}')
  CERT_HASH=$(echo "$CERT_INFO" | awk '{print $2}')
fi

if [ -z "$CERT_SIZE" ] || [ -z "$CERT_HASH" ]; then
  echo "::error::FinaSU 管理器签名证书提取失败，FinaSU 管理器将无法被内核识别"
  exit 1
fi

echo "注入 FinaSU 管理器签名证书到内核第二信任槽: size=$CERT_SIZE sha256=$CERT_HASH"
awk -v size="$CERT_SIZE" -v hash="$CERT_HASH" '
  !done && /^ccflags-y \+= -DEXPECTED_HASH=/ {
    print
    print "# injected for FinaSU manager signature: trust the official FinaSU manager via the second signature slot"
    print "KSU_EXPECTED_SIZE2 := " size
    print "KSU_EXPECTED_HASH2 := " hash
    print "KSU_SECOND_SIGNATURE_RELEASE := 1"
    done = 1
    next
  }
  { print }
' "$KBUILD" > "${KBUILD}.new" && mv "${KBUILD}.new" "$KBUILD"

grep -q "^KSU_EXPECTED_SIZE2 := " "$KBUILD" \
  && grep -q "^KSU_EXPECTED_HASH2 := " "$KBUILD" \
  && grep -q "^KSU_SECOND_SIGNATURE_RELEASE := 1" "$KBUILD" \
  || { echo "::error::Kbuild 注入失败（锚点行缺失，FinaSU 上游 Kbuild 结构可能已变化）"; exit 1; }
