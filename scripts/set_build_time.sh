#!/usr/bin/env bash
# 校验并设置内核构建时间，同步改写 scripts/mkcompile_h 固定 UTS_VERSION。
#
# 环境变量（可选）：
#   INPUT_TIME          用户输入时间串（留空或 N/n 时使用默认时间）
#   DEFAULT_TIME        留空时的默认 UTC 时间串；未传则取当前北京时间（build.yml）
#   KERNEL_VERSION      内核主次版本（如 5.10 / 5.15 / 6.1 / 6.6 / 6.12）
#   MKCOMPILE_H         mkcompile_h 路径（默认 ./common/scripts/mkcompile_h）
#   WITH_FAKETIME       设为 1 时额外导出 BUILD_TIME_LOG / FAKESTAT / FAKETIME（fastbuild）
#   GITHUB_ENV          GitHub Actions 环境文件路径
set -euo pipefail

RAW_TIME="${INPUT_TIME:-}"
DEFAULT_TIME="${DEFAULT_TIME:-}"
KERNEL_VER="${KERNEL_VERSION:-}"
MKCOMPILE_H="${MKCOMPILE_H:-./common/scripts/mkcompile_h}"
WITH_FAKETIME="${WITH_FAKETIME:-0}"

if [[ -z "$RAW_TIME" || "$RAW_TIME" == "N" || "$RAW_TIME" == "n" ]]; then
  if [[ -n "$DEFAULT_TIME" ]]; then
    RAW_TIME="$DEFAULT_TIME"
  fi
fi

if [[ -n "$RAW_TIME" && "$RAW_TIME" != "N" && "$RAW_TIME" != "n" ]]; then
  # 去除首尾空白并压缩连续空格，统一为单空格分隔（兼容 Dec 03 / Dec 3 / Dec  3 三种写法）
  RAW_TIME="$(printf '%s' "$RAW_TIME" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/[[:space:]][[:space:]]*/ /g')"

  TIME_REGEX='^(Mon|Tue|Wed|Thu|Fri|Sat|Sun) (Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) ( ?[1-9]|0[1-9]|[12][0-9]|3[01]) ([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9] UTC [0-9]{4}$'
  if [[ ! "$RAW_TIME" =~ $TIME_REGEX ]]; then
    echo "::error title=构建时间格式错误::自定义构建时间必须形如 Sun Dec  1 08:10:00 UTC 2026，请删除多余前缀并使用两位日期。"
    exit 1
  fi

  # 解析为标准 UTC 时间（可拒绝不存在的日期，如 2 月 30 日）
  NORMALIZED_TIME="$(LC_ALL=C TZ=UTC date -u -d "$RAW_TIME" +'%a %b %e %T UTC %Y' 2>/dev/null || true)"
  if [[ -z "$NORMALIZED_TIME" ]]; then
    echo "::error title=构建时间无效::自定义构建时间无法解析为真实 UTC 时间。"
    exit 1
  fi

  # GNU date 会忽略输入中的星期字段，去掉星期后单独解析出真实星期再比对
  TYPED_WD="${RAW_TIME%% *}"
  REAL_WD="$(LC_ALL=C TZ=UTC date -u -d "${RAW_TIME#* }" +%a 2>/dev/null || true)"
  if [[ -z "$REAL_WD" || "$TYPED_WD" != "$REAL_WD" ]]; then
    echo "::error title=星期与日期不匹配::输入的星期与日期不一致，实际应为 ${REAL_WD:-未知}（参考：$NORMALIZED_TIME）。"
    exit 1
  fi

  DATESTR="$NORMALIZED_TIME"
else
  DATESTR="$(TZ='CST-8' date +'%a %b %d %T UTC %Y')"
fi

echo "使用构建时间: $DATESTR"
if [[ -n "${GITHUB_ENV:-}" ]]; then
  {
    echo "KBUILD_BUILD_TIMESTAMP=$DATESTR"
    echo "KBUILD_BUILD_VERSION=1"
  } >> "$GITHUB_ENV"

  if [[ "$WITH_FAKETIME" == "1" ]]; then
    # 编译器侧 faketime 同步指向该日期，__DATE__/__TIME__ 与 UTS 日期保持一致
    BUILD_TIME_LOG="$(LC_ALL=C TZ=UTC date -u -d "$DATESTR" +'%Y-%m-%d %H:%M:%S UTC')"
    FAKE_DATE="$(LC_ALL=C TZ=UTC date -u -d "$DATESTR" +'%Y-%m-%d')"
    {
      echo "BUILD_TIME_LOG=$BUILD_TIME_LOG"
      echo "FAKESTAT=$FAKE_DATE 12:00:00"
      echo "FAKETIME=@$FAKE_DATE 13:00:00"
    } >> "$GITHUB_ENV"
  fi
fi

if [[ -f "$MKCOMPILE_H" ]]; then
  if [[ "$KERNEL_VER" == "5.10" || "$KERNEL_VER" == "5.15" ]]; then
    echo "应用 5.x 经典时间戳补丁: $MKCOMPILE_H"
    DATESTR="$DATESTR" perl -pi -e 's{UTS_VERSION="\$\(echo \$UTS_VERSION \$CONFIG_FLAGS \$TIMESTAMP \| cut -b -\$UTS_LEN\)"}{UTS_VERSION="#1 SMP PREEMPT $ENV{DATESTR}"}' "$MKCOMPILE_H"
  else
    echo "应用 6.x mkcompile_h 补丁: $MKCOMPILE_H"
    if grep -q 'UTS_VERSION=' "$MKCOMPILE_H"; then
      DATESTR="$DATESTR" perl -pi -e 's{UTS_VERSION="\$\(.*?\)"}{UTS_VERSION="#1 SMP PREEMPT $ENV{DATESTR}"}' "$MKCOMPILE_H"
    else
      DATESTR="$DATESTR" perl -0777 -pi -e 's{cat <<EOF}{cat <<EOF\n#undef UTS_VERSION\n#define UTS_VERSION "#1 SMP PREEMPT $ENV{DATESTR}" } unless /UTS_VERSION/' "$MKCOMPILE_H"
    fi
  fi
fi
