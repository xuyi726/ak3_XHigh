#!/usr/bin/env bash
# 「添加 KernelSU」步骤的完整逻辑。独立成文件是因为 GitHub 对单个 run 模板的
# 内部计数（UTF-8 膨胀后）上限为 21000，内联到 YAML 后会超限导致 workflow
# 直接判无效（Exceeded max expression length 21000）。
#
# 由 get-manager.yml 调用，环境变量：
#   KSU_VARIANT         = inputs.kernelsu_variant
#   BUILD_CHANNEL_INPUT = inputs.build_channel
#   GH_TOKEN            = secrets.GITHUB_TOKEN
# 输出写入 GITHUB_ENV / GITHUB_OUTPUT，与原先内联时保持一致。
set -e

VARIANT="${KSU_VARIANT:-}"

# SukiSU-Nova 的官方源码仓库在 git.nya.shirkneko.top:20003/shirkneko/SukiSU（2026-12-17 起），
# 发行物 APK（正式版与滚动 manager-ci）统一发布在 codeberg.org/zako_nya/SukiSU。
case "$VARIANT" in
  "SukiSU-Nova")
    REPO="shirkneko/SukiSU";           EXPECTED_BRANCH="main"
    API_BASE="https://git.nya.shirkneko.top:20003/api/v1/repos/shirkneko/SukiSU"
    GIT_URL="https://git.nya.shirkneko.top:20003/shirkneko/SukiSU.git"
    ;;
  "BakaSU")
    REPO="Baka-SU/BakaSU";             EXPECTED_BRANCH="main"
    API_BASE="https://api.github.com/repos/$REPO"
    GIT_URL="https://github.com/$REPO.git"
    ;;
  "FinaSU")
    REPO="LyraVoid/FinaSU";            EXPECTED_BRANCH="master"
    API_BASE="https://api.github.com/repos/$REPO"
    GIT_URL="https://github.com/$REPO.git"
    ;;
  *) echo "::error::未知变体: $VARIANT"; exit 1 ;;
esac

# ==================== 版本号计算 ====================
# 内核实际版本由 KernelSU 源码里的公式决定（VERSION_BASE/OFFSET 与加减号会随
# 上游发布调整），这里统一读源码求值，避免写死常量后与管理器 versionCode 错位。
ksu_version_of() {
  local ref="$1"
  case "$VARIANT" in
    SukiSU-Nova) bash "$(dirname "${BASH_SOURCE[0]}")/ksu-version.sh" KernelSU "$ref" ;;
    BakaSU) echo $((30700 + $(git -C KernelSU rev-list --count "$ref"))) ;;
    FinaSU) echo $((30000 + $(git -C KernelSU rev-list --count "$ref"))) ;;
  esac
}

# 在 $1 之后（默认分支上）最多找 $3 笔提交，返回版本号等于 $2 的第一笔。
# 用于管理器 APK 由 Release 标签之后若干提交构建的情况。
match_version_commit() {
  local from="$1" want="$2" limit="${3:-40}" sha
  for sha in $(git -C KernelSU rev-list --reverse "${from}..origin/${EXPECTED_BRANCH}" 2>/dev/null | head -n "$limit"); do
    if [ "$(ksu_version_of "$sha")" = "$want" ]; then
      echo "$sha"
      return 0
    fi
  done
  return 1
}

# 在默认分支上反解版本号等于 $1 的提交。
# 版本 = BASE + 提交数 ± OFFSET：提交数每多一笔版本就变一，所以先用 HEAD 的版本差
# 算出目标提交数，再按位置取候选。只用一次 rev-list 列出提交，不再逐个 git show
# （blob:none 的克隆下每次 show 都要单独拉一个 blob，几十次会把时间全耗在网络上）。
nova_version_commit() {
  local want="$1" total head_version target pos sha delta
  total=$(git -C KernelSU rev-list --count "origin/${EXPECTED_BRANCH}" 2>/dev/null) || return 1
  head_version=$(ksu_version_of "origin/${EXPECTED_BRANCH}" 2>/dev/null) || return 1
  case "$head_version" in ''|*[!0-9]*) return 1 ;; esac
  target=$(( total + want - head_version ))
  [ "$target" -ge 1 ] && [ "$target" -le "$total" ] || return 1
  # 合并提交会让位置与 rev-list 计数略有偏差，就近再多试两个位置
  for delta in 0 -1 1 -2 2; do
    pos=$(( target + delta ))
    [ "$pos" -ge 1 ] && [ "$pos" -le "$total" ] || continue
    sha=$(git -C KernelSU rev-list --reverse "origin/${EXPECTED_BRANCH}" 2>/dev/null | sed -n "${pos}p")
    [ -n "$sha" ] || continue
    if [ "$(ksu_version_of "$sha" 2>/dev/null)" = "$want" ]; then
      echo "$sha"
      return 0
    fi
  done
  return 1
}

# 通道兜底解析（选择步骤异常时仍能按输入判断）
CHANNEL_KIND="${CHANNEL_KIND:-}"
if [ -z "$CHANNEL_KIND" ]; then
  case "${BUILD_CHANNEL_INPUT:-}" in
    最新*|latest*|HEAD*) CHANNEL_KIND="latest" ;;
    *)                   CHANNEL_KIND="release" ;;
  esac
fi

mkdir -p manager-artifacts

# SukiSU-Nova 正式版没有可用 APK 时，管理器改用最新测试版，
# 内核按该测试版管理器的构建提交对齐（否则 AK3 版本会随上游 HEAD 多走一号，
# 出现管理器 35112 / 产物 35113 这种错位）。
if [ "$VARIANT" = "SukiSU-Nova" ] && [ "${MANAGER_SOURCE:-ci}" = "release" ] \
  && [ "${PIN_MODE:-pin}" != "head" ] && [ -z "${REL_APK_URL:-}" ]; then
  echo "::notice title=正式版管理器回退::Release $REL_TAG 没有可下载的 APK 附件，管理器改用最新测试版，内核按该测试版构建提交对齐"
  MANAGER_SOURCE=ci
  CHANNEL_KIND=latest
  PIN_MODE=head
  echo "CHANNEL_KIND=latest" >> "$GITHUB_ENV"
fi

# ==================== A. 正式通道：官方 Release 管理器 ====================
if [ "${MANAGER_SOURCE:-ci}" = "release" ] && [ -n "${REL_APK_URL:-}" ]; then
  echo "正式通道：下载 Release $REL_TAG 的管理器（$REL_APK_NAME）..."
  REL_APK="manager-artifacts/$(basename "$REL_APK_NAME")"
  if curl -sL --fail --retry 3 --max-time 300 -o "$REL_APK" "$REL_APK_URL"; then
    # 先剥离 ABI 段再提取版本，避免 x86_64 的 "_64" 等数字尾巴被误当成 versionCode
    CLEAN_NAME=$(basename "$REL_APK" | sed -E 's/-(arm64-v8a|armeabi-v7a|armv7|riscv64|x86_64|x86|universal)-release\.apk$/.apk/')
    MANAGER_VERSION=$(echo "$CLEAN_NAME" | grep -oE '_[0-9]+' | tail -n 1 | tr -d '_')
    if [[ "${MANAGER_VERSION:-}" =~ ^[0-9]+$ ]]; then
      echo "Release 管理器版本: $MANAGER_VERSION（标签 $REL_TAG，提交 ${REL_COMMIT:0:8}）"

      # 版本一致性：管理器 APK 可能由标签之后的提交构建（上游只在发布时才调整
      # 版本常量），此时按源码公式在标签之后找版本号相同的那一笔，内核锁到它，
      # 保证内核与管理器同源同版本。
      REL_KSU_VERSION=$(ksu_version_of "$REL_COMMIT")
      if [ "$MANAGER_VERSION" != "$REL_KSU_VERSION" ]; then
        MATCHED=""
        if [ "$VARIANT" = "SukiSU-Nova" ]; then
          MATCHED=$(match_version_commit "$REL_COMMIT" "$MANAGER_VERSION" 40 || true)
        fi
        if [ -n "$MATCHED" ]; then
          echo "标签 $REL_TAG 对应版本 $REL_KSU_VERSION，管理器版本 $MANAGER_VERSION 来自其后提交 ${MATCHED:0:8}，内核改锁该提交"
          REL_COMMIT="$MATCHED"
        else
          echo "::warning::Release 管理器版本 $MANAGER_VERSION 与标签提交对应的 KSU 版本 $REL_KSU_VERSION 不一致"
        fi
      fi

      echo "MANAGER_VERSION=$MANAGER_VERSION" >> $GITHUB_ENV
      {
        echo "managerVer=$MANAGER_VERSION"
        echo "ksuCommit=$REL_COMMIT"
        echo "channelTag=$REL_TAG"
      } >> $GITHUB_OUTPUT

      if [ "$VARIANT" == "FinaSU" ]; then
        echo "从 Release 管理器 APK 提取签名证书..."
        CERT_INFO=$(python3 "$GITHUB_WORKSPACE/scripts/finasu_compat/extract_manager_cert.py" "$REL_APK" | head -n1)
        if [ -n "$CERT_INFO" ]; then
          CERT_SIZE=$(echo "$CERT_INFO" | awk '{print $1}')
          CERT_HASH=$(echo "$CERT_INFO" | awk '{print $2}')
          echo "managerCertSize=$CERT_SIZE" >> $GITHUB_OUTPUT
          echo "managerCertHash=$CERT_HASH" >> $GITHUB_OUTPUT
          echo "Release 管理器证书 size=$CERT_SIZE sha256=$CERT_HASH"
        else
          echo "::warning title=证书缺失::无法从 Release 管理器 APK 提取签名证书，内核侧将回退提取"
        fi
      fi
      exit 0
    fi
    echo "::warning title=正式通道回退::无法从 Release 管理器文件名解析版本（$(basename "$REL_APK")），回退到最新通道"
  else
    echo "::warning title=正式通道回退::Release 管理器下载失败，回退到最新通道"
  fi
  rm -rf manager-artifacts && mkdir -p manager-artifacts
  if [ "$VARIANT" = "SukiSU-Nova" ]; then
    PIN_MODE=head
  fi
fi

# ==================== B. FinaSU：正式通道 Release 管理器 ====================
if [ "$VARIANT" == "FinaSU" ] && [ "${PIN_MODE:-pin}" != "head" ]; then
  # 正式通道（含正式 Release 不可用时的回退）：
  #   管理器/证书取最新 Release APK，内核锁定 Release 标签提交
  #   最新通道改走下方 build-manager.yml 的 CI 管理器产物
  echo "FinaSU：管理器取最新 Release APK..."
  REL_JSON=""
  for ATTEMPT in 1 2 3; do
    REL_JSON=$(curl -s --fail --max-time 30 \
      -H "Authorization: token $GH_TOKEN" \
      "https://api.github.com/repos/LyraVoid/FinaSU/releases/latest") \
      && [ -n "$REL_JSON" ] && break
    echo "获取 Release 信息失败，重试 ($ATTEMPT/3)..."
    REL_JSON=""
    sleep 5
  done
  if [ -z "$REL_JSON" ]; then
    echo "::warning::无法获取 FinaSU 最新 Release 信息，本次跳过管理器与证书对齐（内核跟随 master）"
    echo "ksuCommit=" >> $GITHUB_OUTPUT
    exit 0
  fi
  REL_TAG=$(printf '%s' "$REL_JSON" | jq -r '.tag_name')
  REL_APK_URL=$(printf '%s' "$REL_JSON" | jq -r '.assets[] | select(.name | endswith(".apk")) | .browser_download_url' | head -n1)
  if [ -z "$REL_APK_URL" ] || [ "$REL_APK_URL" = "null" ]; then
    echo "::warning::Release $REL_TAG 中没有 APK 资产，本次跳过管理器与证书对齐"
    echo "ksuCommit=" >> $GITHUB_OUTPUT
    exit 0
  fi
  echo "下载 Release 管理器: $REL_TAG"
  REL_APK="manager-artifacts/$(basename "$REL_APK_URL")"
  if ! curl -sL --fail --retry 3 --max-time 300 -o "$REL_APK" "$REL_APK_URL"; then
    echo "::warning::下载 Release 管理器失败，本次跳过管理器与证书对齐"
    echo "ksuCommit=" >> $GITHUB_OUTPUT
    exit 0
  fi
  CLEAN_NAME=$(basename "$REL_APK" | sed -E 's/-(arm64-v8a|armeabi-v7a|armv7|riscv64|x86_64|x86|universal)-release\.apk$/.apk/')
  MANAGER_VERSION=$(echo "$CLEAN_NAME" | grep -oE '_[0-9]+' | tail -n 1 | tr -d '_')
  if ! [[ "${MANAGER_VERSION:-}" =~ ^[0-9]+$ ]]; then
    echo "::warning::无法从 Release APK 文件名解析版本 ($(basename "$REL_APK"))，本次跳过管理器与证书对齐"
    echo "ksuCommit=" >> $GITHUB_OUTPUT
    exit 0
  fi
  echo "从 Release 管理器 APK 提取签名证书..."
  CERT_INFO=$(python3 "$GITHUB_WORKSPACE/scripts/finasu_compat/extract_manager_cert.py" "$REL_APK" | head -n1)
  if [ -z "$CERT_INFO" ]; then
    echo "::warning::未能从 Release 管理器 APK 提取签名证书，内核侧将回退 Release APK 证书提取"
    echo "ksuCommit=" >> $GITHUB_OUTPUT
    exit 0
  fi
  CERT_SIZE=$(echo "$CERT_INFO" | awk '{print $1}')
  CERT_HASH=$(echo "$CERT_INFO" | awk '{print $2}')
  echo "Release: $REL_TAG, 管理器版本 $MANAGER_VERSION, 证书 size=$CERT_SIZE sha256=$CERT_HASH"
  echo "MANAGER_VERSION=$MANAGER_VERSION" >> $GITHUB_ENV
  echo "managerVer=$MANAGER_VERSION" >> $GITHUB_OUTPUT
  echo "managerCertSize=$CERT_SIZE" >> $GITHUB_OUTPUT
  echo "managerCertHash=$CERT_HASH" >> $GITHUB_OUTPUT
  # 正式通道：锁定 Release 标签提交
  FINASU_REF=$(git -C KernelSU rev-parse "${REL_TAG}^{commit}" 2>/dev/null \
    || git ls-remote https://github.com/LyraVoid/FinaSU.git "refs/tags/${REL_TAG}^{}" 2>/dev/null | awk '{print $1}')
  echo "内核锁定提交: ${FINASU_REF:0:8}"
  echo "ksuCommit=$FINASU_REF" >> $GITHUB_OUTPUT
  exit 0
fi

# ---------- SukiSU-Nova 最新通道：Codeberg 的 manager-ci Release ----------
# 源码仓库在 git.nya.shirkneko.top:20003/shirkneko/SukiSU，APK 发行物统一托管在
# codeberg.org/zako_nya/SukiSU：manager-ci 为滚动 Release，body 里记录构建提交与分支。
# 正式版没有 APK 或下载失败时也会走到这里，按 manager-ci 的构建提交锁定内核。
if [ "$VARIANT" = "SukiSU-Nova" ] && [ "${PIN_MODE:-pin}" = "head" ]; then
  CB_API="https://codeberg.org/api/v1/repos/zako_nya/SukiSU"
  CB_REL=$(curl -s --fail --max-time 30 "$CB_API/releases/tags/manager-ci" 2>/dev/null || true)
  if [ -n "$CB_REL" ]; then
    CB_ASSET=$(printf '%s' "$CB_REL" | jq -r '
        [ .assets[]? | select(.name | test("\\.apk$"; "i"))
                      | select(.name | test("(?i)debug|spoofed") | not) ]
        | sort_by( if (.name | test("(?i)universal")) then 0
                   elif (.name | test("(?i)arm64")) then 1
                   else 2 end )
        | .[0]
        | if . then [ .name, (.browser_download_url // "") ] | @tsv else empty end' 2>/dev/null || true)
    if [ -n "$CB_ASSET" ]; then
      IFS=$'\t' read -r CB_NAME CB_URL <<< "$CB_ASSET"
      echo "从 Codeberg 下载测试版管理器: $CB_NAME"
      rm -rf manager-artifacts
      mkdir -p manager-artifacts
      CB_APK="manager-artifacts/$(basename "$CB_NAME")"
      if curl -sL --fail --retry 3 --max-time 600 -o "$CB_APK" "$CB_URL" && [ -s "$CB_APK" ]; then
        CLEAN_NAME=$(basename "$CB_NAME" | sed -E 's/-(arm64-v8a|armeabi-v7a|armv7|riscv64|x86_64|x86|universal)-release\.apk$/.apk/')
        MANAGER_VERSION=$(echo "$CLEAN_NAME" | grep -oE '_[0-9]+' | tail -n 1 | tr -d '_')
        CB_BODY=$(printf '%s' "$CB_REL" | jq -r '.body // empty' 2>/dev/null || true)
        CB_SHA=$(printf '%s' "$CB_BODY" | sed -n 's/^- Commit: `\([0-9a-fA-F]\{7,40\}\)`.*/\1/p' | head -n 1)
        CB_BRANCH=$(printf '%s' "$CB_BODY" | sed -n 's/^- Branch: `\([^`]*\)`.*/\1/p' | head -n 1)
        if [[ "${MANAGER_VERSION:-}" =~ ^[0-9]+$ ]]; then
          if [ -n "$CB_BRANCH" ] && [ "$CB_BRANCH" != "$EXPECTED_BRANCH" ]; then
            echo "::warning title=SukiSU-Nova 最新通道::manager-ci 的构建分支是 $CB_BRANCH（非 $EXPECTED_BRANCH），内核仍按该提交对齐"
          fi
          PIN_SHA=""
          if [ -n "$CB_SHA" ]; then
            git -C KernelSU cat-file -e "${CB_SHA}^{commit}" 2>/dev/null \
              || git -C KernelSU fetch -q origin "$CB_SHA" 2>/dev/null || true
            if [ "$(ksu_version_of "$CB_SHA" 2>/dev/null || true)" = "$MANAGER_VERSION" ]; then
              PIN_SHA="$CB_SHA"
            fi
          fi
          [ -n "$PIN_SHA" ] || PIN_SHA=$(nova_version_commit "$MANAGER_VERSION" || true)
          if [ -z "$PIN_SHA" ]; then
            echo "::warning title=SukiSU-Nova 最新通道::默认分支最近提交里没有版本 $MANAGER_VERSION，内核改为锁定 HEAD"
            PIN_SHA=$(git -C KernelSU rev-parse "origin/${EXPECTED_BRANCH}^{commit}" 2>/dev/null || true)
          fi
          if [ -n "$PIN_SHA" ]; then
            echo "最新通道：管理器 $MANAGER_VERSION 取自 Codeberg manager-ci，内核锁定提交 ${PIN_SHA:0:8}"
            echo "MANAGER_VERSION=$MANAGER_VERSION" >> $GITHUB_ENV
            echo "managerVer=$MANAGER_VERSION" >> $GITHUB_OUTPUT
            echo "ksuCommit=$PIN_SHA" >> $GITHUB_OUTPUT
            exit 0
          fi
        fi
        echo "::error::Codeberg 管理器文件名无法解析版本（$(basename "$CB_NAME")）"
      else
        echo "::error::从 Codeberg 下载管理器失败（$CB_NAME）"
      fi
      rm -rf manager-artifacts
    else
      echo "::error::Codeberg manager-ci Release 里没有可用 APK"
    fi
  else
    echo "::error::无法读取 Codeberg 的 manager-ci Release"
  fi
  echo "ksuCommit=" >> $GITHUB_OUTPUT
  exit 1
fi

# ---------- 最新通道 / 正式回退：GitHub CI 构建的管理器（BakaSU / FinaSU） ----------
# 按构建时间倒序取 build-manager.yml 最新成功构建，内核锁定该构建提交，保证管理器与内核同源同版本。
get_manager_artifacts() {
  local artifacts="$1"
  if [ "$VARIANT" == "FinaSU" ]; then
    # build-manager.yml 的正式分发产物固定为 manager；
    # manager-gradle 是未重签的中间产物，证书与内核第二信任槽不一致。
    printf '%s' "$artifacts" | jq -r \
      '.artifacts[] | select(.name == "manager") | "\(.name)\t\(.archive_download_url)"'
  elif [ "$VARIANT" == "BakaSU" ]; then
    printf '%s' "$artifacts" | jq -r \
      '.artifacts[] | select(.name == "Manager-release" or .name == "Spoofed-Manager-release") | "\(.name)\t\(.archive_download_url)"'
  fi
}

# 仿 BakaSU_CI：只拉取官方默认分支最新上传（push/workflow_dispatch）的 Manager 构建，
# 并以下载到的 APK 文件名实测 versionCode 命名，确保包名与包内容严格一致。
# 注意：runs 列表 API 的排序/缓存在部分仓库不可靠（可能漏掉最新构建），
# 而 created 日期过滤参数走可靠查询路径，因此按日期窗口从今天往回推进检索。
FILENAME="build-manager.yml"
RUNS_BASE="$API_BASE/actions/workflows/$FILENAME/runs?status=success"
CAND_FILE=$(mktemp)
TODAY=$(date -u +%Y-%m-%d)

for DAYS in 0 7 30 90 365; do
  if [ "$DAYS" -eq 0 ]; then
    FROM="$TODAY"
  else
    FROM=$(date -u -d "today - $DAYS days" +%Y-%m-%d)
  fi
  echo "检索 $FROM ~ $TODAY 期间的 Manager 构建..."
  for PAGE in 1 2 3; do
    RUNS=""
    for ATTEMPT in 1 2 3; do
      RUNS=$(curl -s --fail --max-time 30 -H "Authorization: token $GH_TOKEN" \
        "$RUNS_BASE&created=$FROM..$TODAY&per_page=30&page=$PAGE") && [ -n "$RUNS" ] && break
      echo "查询构建列表失败，重试 ($ATTEMPT/3)..."
      RUNS=""
      sleep 3
    done
    RUN_COUNT=$(printf '%s' "$RUNS" | jq '.workflow_runs | length')
    if [ "$RUN_COUNT" -eq 0 ]; then
      break
    fi
    for INDEX in $(seq 0 $((RUN_COUNT - 1))); do
      BUILD_ID=$(printf '%s' "$RUNS" | jq -r ".workflow_runs[$INDEX].id")
      CAND_SHA=$(printf '%s' "$RUNS" | jq -r ".workflow_runs[$INDEX].head_sha")
      CAND_BRANCH=$(printf '%s' "$RUNS" | jq -r ".workflow_runs[$INDEX].head_branch")
      EVENT=$(printf '%s' "$RUNS" | jq -r ".workflow_runs[$INDEX].event")
      CREATED=$(printf '%s' "$RUNS" | jq -r ".workflow_runs[$INDEX].created_at")
      # 正式通道：只认官方默认分支上传的构建（push / workflow_dispatch）；
      # 最新通道：接受任意非 PR 分支的 push / workflow_dispatch 构建
      if [ "${PIN_MODE:-pin}" = "head" ]; then
        if [ "$EVENT" != "push" ] && [ "$EVENT" != "workflow_dispatch" ]; then
          echo "跳过构建 $BUILD_ID ($CAND_BRANCH/$EVENT): 非 push/手动触发构建"
          continue
        fi
      elif [ "$CAND_BRANCH" != "$EXPECTED_BRANCH" ] || { [ "$EVENT" != "push" ] && [ "$EVENT" != "workflow_dispatch" ]; }; then
        echo "跳过构建 $BUILD_ID ($CAND_BRANCH/$EVENT): 非官方 $EXPECTED_BRANCH 分支构建"
        continue
      fi
      printf '%s\t%s\t%s\t%s\n' "$CREATED" "$BUILD_ID" "$CAND_SHA" "$CAND_BRANCH" >> "$CAND_FILE"
    done
  done
  if [ -s "$CAND_FILE" ]; then
    break
  fi
done

if [ ! -s "$CAND_FILE" ]; then
  rm -f "$CAND_FILE"
  echo "未找到可用的 Manager 构建。"
  echo "ksuCommit=" >> $GITHUB_OUTPUT
  exit 1
fi

# 去重并严格按构建时间倒序排列，取 build-manager.yml 最新成功构建
CAND_UNIQ=$(mktemp)
sort -u -t$'\t' -k2,2 "$CAND_FILE" > "$CAND_UNIQ"
rm -f "$CAND_FILE"

ORDERED_FILE=$(mktemp)
sort -t$'\t' -k1,1r "$CAND_UNIQ" > "$ORDERED_FILE"
rm -f "$CAND_UNIQ"

CAND_COUNT=$(wc -l < "$ORDERED_FILE")
echo "共找到 $CAND_COUNT 个可用构建，按构建时间倒序逐个尝试（以 APK 文件名实测版本）..."

MANAGER_VERSION=""
MANAGER_BUILD_ID=""
MANAGER_HEAD_SHA=""
MANAGER_BRANCH=""
MANAGER_APK=""
while IFS=$'\t' read -r CREATED BUILD_ID CAND_SHA CAND_BRANCH; do
  ARTIFACTS=$(curl -s -H "Authorization: token $GH_TOKEN" \
    "$API_BASE/actions/runs/$BUILD_ID/artifacts")
  CANDIDATE_LIST=$(get_manager_artifacts "$ARTIFACTS")
  if [ -z "$CANDIDATE_LIST" ]; then
    echo "跳过构建 $BUILD_ID ($CAND_BRANCH, $CREATED): 未找到可用的管理器产物"
    continue
  fi

  echo "下载构建 $BUILD_ID ($CAND_BRANCH, $CREATED, ${CAND_SHA:0:8}) 的产物..."
  rm -rf manager-artifacts
  mkdir -p manager-artifacts
  while IFS=$'\t' read -r NAME URL; do
    SAFE_NAME=$(echo "$NAME" | tr '/ ' '__')
    if ! curl -sL --fail -H "Authorization: token $GH_TOKEN" \
      -o "manager-artifacts/$SAFE_NAME.zip" "$URL"; then
      echo "下载 $NAME 失败"
      continue
    fi
    mkdir -p "manager-artifacts/$SAFE_NAME"
    unzip -oq "manager-artifacts/$SAFE_NAME.zip" -d "manager-artifacts/$SAFE_NAME" || echo "解压 $NAME 失败"
    rm -f "manager-artifacts/$SAFE_NAME.zip"
  done <<< "$CANDIDATE_LIST"

  # 从 APK 文件名提取实测 versionCode 作为 artifact 命名
  # 优先 arm64-v8a release（BakaSU 下游只保留这一个 ABI）
  APK_FILE=$(find manager-artifacts -type f -name "*-arm64-v8a-release.apk" | head -n 1)
  if [ -z "$APK_FILE" ]; then
    APK_FILE=$(find manager-artifacts -type f -name "*release.apk" ! -name "*debug*" | head -n 1)
  fi
  if [ -z "$APK_FILE" ]; then
    echo "跳过构建 $BUILD_ID ($CAND_BRANCH, $CREATED): artifact 中无 release APK"
    continue
  fi
  # 先剥离 ABI 段再提取版本，避免 x86_64 的 "_64" 等数字尾巴被误当成 versionCode
  CLEAN_NAME=$(basename "$APK_FILE" | sed -E 's/-(arm64-v8a|armeabi-v7a|armv7|riscv64|x86_64|x86|universal)-release\.apk$/.apk/')
  ACTUAL_VERSION=$(echo "$CLEAN_NAME" | grep -oE '_[0-9]+' | tail -n 1 | tr -d '_')
  if ! [[ "$ACTUAL_VERSION" =~ ^[0-9]+$ ]]; then
    echo "跳过构建 $BUILD_ID ($CAND_BRANCH, $CREATED): 无法从 APK 文件名解析版本 ($(basename "$APK_FILE"))"
    continue
  fi

  MANAGER_VERSION="$ACTUAL_VERSION"
  MANAGER_BUILD_ID="$BUILD_ID"
  MANAGER_HEAD_SHA="$CAND_SHA"
  MANAGER_BRANCH="$CAND_BRANCH"
  MANAGER_APK="$APK_FILE"
  break
done < "$ORDERED_FILE"
rm -f "$ORDERED_FILE"

if [ -z "$MANAGER_VERSION" ]; then
  echo "未获取到可用的 Manager artifact。"
  echo "ksuCommit=" >> $GITHUB_OUTPUT
  exit 1
fi
echo "选择 Manager 构建 $MANAGER_BUILD_ID ($MANAGER_BRANCH, ${MANAGER_HEAD_SHA:0:8}), APK 实测版本 $MANAGER_VERSION"
# 内核提交锁定策略：
#   正式 → 锁定该构建提交（版本与管理器严格一致）
#   最新 → 锁定选择时刻的默认分支 HEAD（管理器已按该版本匹配，二者一致）
PINNED_KSU_VERSION=$(ksu_version_of "$MANAGER_HEAD_SHA" 2>/dev/null || true)
if [ -n "$PINNED_KSU_VERSION" ]; then
  echo "管理器构建提交 ${MANAGER_HEAD_SHA:0:8} 对应 KSU 版本: $PINNED_KSU_VERSION"
  if [ "$MANAGER_VERSION" != "$PINNED_KSU_VERSION" ]; then
    echo "::warning::Manager 实测版本 $MANAGER_VERSION 与构建提交对应的 KSU 版本 $PINNED_KSU_VERSION 不一致"
  fi
elif [ -n "${KSU_VERSION:-}" ] && [ "$MANAGER_VERSION" != "$KSU_VERSION" ]; then
  echo "::warning::Manager 实测版本 $MANAGER_VERSION 与内核 KSU 版本 ${KSU_VERSION} 不一致（无法计算构建提交对应的版本）"
fi
echo "MANAGER_VERSION=$MANAGER_VERSION" >> $GITHUB_ENV
echo "managerVer=$MANAGER_VERSION" >> $GITHUB_OUTPUT

if [ "$VARIANT" == "FinaSU" ]; then
  echo "从 CI 管理器 APK 提取签名证书..."
  CERT_INFO=$(python3 "$GITHUB_WORKSPACE/scripts/finasu_compat/extract_manager_cert.py" "$MANAGER_APK" | head -n1)
  if [ -n "$CERT_INFO" ]; then
    CERT_SIZE=$(echo "$CERT_INFO" | awk '{print $1}')
    CERT_HASH=$(echo "$CERT_INFO" | awk '{print $2}')
    echo "managerCertSize=$CERT_SIZE" >> $GITHUB_OUTPUT
    echo "managerCertHash=$CERT_HASH" >> $GITHUB_OUTPUT
    echo "CI 管理器证书 size=$CERT_SIZE sha256=$CERT_HASH"
  else
    echo "::warning title=证书缺失::无法从 CI 管理器 APK 提取签名证书，内核侧将回退 Release APK 证书提取"
  fi
fi

if [ "${PIN_MODE:-pin}" = "head" ]; then
  echo "最新通道：内核锁定 build-manager 构建提交 ${MANAGER_HEAD_SHA:0:8}，管理器版本 $MANAGER_VERSION"
else
  echo "内核锁定构建提交 ${MANAGER_HEAD_SHA:0:8}，管理器版本 $MANAGER_VERSION"
fi
echo "ksuCommit=$MANAGER_HEAD_SHA" >> $GITHUB_OUTPUT

if [ "$VARIANT" == "BakaSU" ]; then
  echo "仅保留 BakaSU arm64-v8a release 管理器..."
  find manager-artifacts -type f -name "*.apk" ! -name "*-arm64-v8a-release.apk" -delete
  find manager-artifacts -type f -name "*debug*.apk" -delete
  if ! find manager-artifacts -type f -name "*-arm64-v8a-release.apk" | grep -q .; then
    echo "未找到 BakaSU arm64-v8a release 管理器。"
    exit 1
  fi
  find manager-artifacts -type f -name "*.apk" -print
fi
