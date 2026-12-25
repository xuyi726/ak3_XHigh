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

if [ "$VARIANT" = "SukiSU-Nova" ]; then
  bash "$GITHUB_WORKSPACE/scripts/sukisu_manager.sh" "${BUILD_CHANNEL_INPUT:-}"
  exit 0
fi

case "$VARIANT" in
  "BakaSU") REPO="Baka-SU/BakaSU" ;;
  "FinaSU") REPO="LyraVoid/FinaSU" ;;
  KernelSU) REPO="tiann/KernelSU"; BRANCH=main; WORKFLOW=build-manager.yml; APK_PREFIX=KernelSU ;;
  KernelSU-Next) REPO="KernelSU-Next/KernelSU-Next"; BRANCH=dev; WORKFLOW=build-manager-ci.yml; APK_PREFIX=KernelSU_Next ;;
  *) echo "::error::未知变体: $VARIANT"; exit 1 ;;
esac

# ==================== 版本号计算 ====================
ksu_version_of() {
  local ref="$1"
  case "$VARIANT" in
    BakaSU) echo $((30700 + $(git -C KernelSU rev-list --count "$ref"))) ;;
    FinaSU|KernelSU|KernelSU-Next) echo $((30000 + $(git -C KernelSU rev-list --count "$ref"))) ;;
  esac
}

# 通道兜底解析（选择步骤异常时仍能按输入判断）
CHANNEL_KIND="${CHANNEL_KIND:-}"
if [ -z "$CHANNEL_KIND" ]; then
  case "${BUILD_CHANNEL_INPUT:-}" in
    最新*|测试*|latest*|test*|HEAD*) CHANNEL_KIND="latest" ;;
    *)                               CHANNEL_KIND="release" ;;
  esac
fi

mkdir -p manager-artifacts

# ==================== A. 正式通道：官方 Release 管理器 ====================
if [ "${MANAGER_SOURCE:-ci}" = "release" ] && [ -n "${REL_APK_URL:-}" ]; then
  echo "正式通道：下载 Release $REL_TAG 的管理器（$REL_APK_NAME）..."
  REL_APK="manager-artifacts/$(basename "$REL_APK_NAME")"
  if curl -sL --fail --retry 3 --max-time 300 -o "$REL_APK" "$REL_APK_URL"; then
    # 先剥离 ABI 段再提取版本，避免 x86_64 的 "_64" 等数字尾巴被误当成 versionCode
    CLEAN_NAME=$(basename "$REL_APK" | sed -E 's/-(arm64-v8a|armeabi-v7a|armv7|riscv64|x86_64|x86|universal)-release\.apk$/.apk/')
    MANAGER_VERSION=$(echo "$CLEAN_NAME" | grep -oE '_[0-9]+' | tail -n 1 | tr -d '_')
    if [[ "${MANAGER_VERSION:-}" =~ ^[0-9]+$ ]]; then
      if [[ $VARIANT == KernelSU || $VARIANT == KernelSU-Next ]] && ! unzip -tq "$REL_APK" AndroidManifest.xml >/dev/null; then
        echo "::error::$VARIANT 正式版管理器 APK 无效"
        exit 1
      fi
      echo "Release 管理器版本: $MANAGER_VERSION（标签 $REL_TAG，提交 ${REL_COMMIT:0:8}）"

      REL_KSU_VERSION=$(ksu_version_of "$REL_COMMIT")
      if [ "$MANAGER_VERSION" != "$REL_KSU_VERSION" ]; then
        echo "::warning::Release 管理器版本 $MANAGER_VERSION 与标签提交对应的 KSU 版本 $REL_KSU_VERSION 不一致"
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
    echo "::warning::无法从 Release 管理器文件名解析版本（$(basename "$REL_APK")）"
  else
    echo "::warning::Release 管理器下载失败"
  fi
  rm -rf manager-artifacts && mkdir -p manager-artifacts
fi

if [ "$VARIANT" != "FinaSU" ] && [ "$CHANNEL_KIND" = "release" ]; then
  echo "::error::未获取到 $VARIANT 正式版管理器"
  exit 1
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
  FINASU_REF=$(git -C KernelSU rev-parse --verify --quiet "refs/tags/${REL_TAG}^{commit}" \
    || git ls-remote https://github.com/LyraVoid/FinaSU.git "refs/tags/${REL_TAG}^{}" 2>/dev/null | awk '{print $1}')
  echo "内核锁定提交: ${FINASU_REF:0:8}"
  echo "ksuCommit=$FINASU_REF" >> $GITHUB_OUTPUT
  exit 0
fi

# ---------- 最新通道：按管理器上传记录选择内核提交 ----------
CAND_FILE=$(mktemp)
if [ "$VARIANT" = "BakaSU" ]; then
  # 一次构建有三十多个产物。按名称查询手机端管理器，按上传时间而非运行创建时间排序。
  for PAGE in 1 2 3; do
    UPLOADS=$(gh api "repos/$REPO/actions/artifacts?name=Manager-release&per_page=100&page=$PAGE")
    jq -r '
      .artifacts[]
      | select(.name == "Manager-release" and .expired == false)
      | select(.workflow_run.head_branch == "main")
      | select(.workflow_run.head_repository_id == .workflow_run.repository_id)
      | [.created_at, .workflow_run.id, .workflow_run.head_sha, .workflow_run.head_branch, .archive_download_url]
      | @tsv
    ' <<< "$UPLOADS" >> "$CAND_FILE"
    [ "$(jq '.artifacts | length' <<< "$UPLOADS")" -eq 100 ] || break
  done
elif [[ $VARIANT == KernelSU || $VARIANT == KernelSU-Next ]]; then
  # 仅接受上游默认分支的成功构建，不使用 PR、未重签的 manager-gradle 或 manager-spoofed。
  RUNS=$(gh api "repos/$REPO/actions/workflows/$WORKFLOW/runs?branch=$BRANCH&status=success&per_page=30")
  jq -r --arg branch "$BRANCH" --arg repo "$REPO" '
    .workflow_runs[]
    | select(.conclusion == "success" and .head_branch == $branch)
    | select(.event == "push" or .event == "workflow_dispatch")
    | select(.head_repository.full_name == $repo)
    | [.created_at, .id, .head_sha, .head_branch] | @tsv
  ' <<< "$RUNS" > "$CAND_FILE"
else
  # FinaSU 沿用 build-manager.yml 成功构建列表。
  # 注意：runs 列表 API 的排序/缓存在部分仓库不可靠（可能漏掉最新构建），
  # 而 created 日期过滤参数走可靠查询路径，因此按日期窗口从今天往回推进检索
  FILENAME="build-manager.yml"
  RUNS_BASE="https://api.github.com/repos/$REPO/actions/workflows/$FILENAME/runs?status=success"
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
        if [ "$EVENT" != "push" ] && [ "$EVENT" != "workflow_dispatch" ]; then
          continue
        fi
        printf '%s\t%s\t%s\t%s\n' "$CREATED" "$BUILD_ID" "$CAND_SHA" "$CAND_BRANCH" >> "$CAND_FILE"
      done
    done
    if [ -s "$CAND_FILE" ]; then
      break
    fi
  done
fi

if [ ! -s "$CAND_FILE" ]; then
  rm -f "$CAND_FILE"
  echo "未找到可用的 Manager 构建。"
  echo "ksuCommit=" >> $GITHUB_OUTPUT
  exit 1
fi

ORDERED_FILE=$(mktemp)
sort -ru "$CAND_FILE" > "$ORDERED_FILE"
rm -f "$CAND_FILE"

CAND_COUNT=$(wc -l < "$ORDERED_FILE")
echo "共找到 $CAND_COUNT 个可用构建，按优先级逐个尝试（以 APK 文件名实测版本）..."

MANAGER_VERSION=""
MANAGER_BUILD_ID=""
MANAGER_HEAD_SHA=""
MANAGER_BRANCH=""
MANAGER_APK=""
while IFS=$'\t' read -r CREATED BUILD_ID CAND_SHA CAND_BRANCH ARTIFACT_URL; do
  if [ "$VARIANT" = "BakaSU" ]; then
    # 同名产物可能来自其他工作流或尚未成功的运行。
    RUN=$(gh api "repos/$REPO/actions/runs/$BUILD_ID") || continue
    jq -e --arg sha "$CAND_SHA" '
      .path == ".github/workflows/build-manager.yml" and .conclusion == "success"
      and (.event == "push" or .event == "workflow_dispatch") and .head_sha == $sha
    ' <<< "$RUN" >/dev/null || continue
    CANDIDATE_LIST="Manager-release"$'\t'"$ARTIFACT_URL"
  else
    # 仅取最终的 manager 产物。
    ARTIFACTS=$(curl -fsS --retry 2 --max-time 30 -H "Authorization: token $GH_TOKEN" \
      "https://api.github.com/repos/$REPO/actions/runs/$BUILD_ID/artifacts?per_page=100") || continue
    CANDIDATE_LIST=$(jq -r '.artifacts[] | select(.name == "manager" and .expired != true) | [.name, .archive_download_url] | @tsv' <<< "$ARTIFACTS")
    [ -n "$CANDIDATE_LIST" ] || continue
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
  if [ "$VARIANT" = "BakaSU" ]; then
    APK_FILE=$(find manager-artifacts -type f -name "BakaSU_*-arm64-v8a-release.apk" ! -iname "*wear*" ! -iname "*spoofed*" ! -iname "*debug*" -print -quit)
  elif [[ $VARIANT == KernelSU || $VARIANT == KernelSU-Next ]]; then
    APK_FILE=$(find manager-artifacts -type f -name "${APK_PREFIX}_v*-release.apk" ! -iname "*spoofed*" ! -iname "*debug*" -print -quit)
  else
    APK_FILE=$(find manager-artifacts -type f -name "*-arm64-v8a-release.apk" -print -quit)
    if [ -z "$APK_FILE" ]; then
      APK_FILE=$(find manager-artifacts -type f -name "*release.apk" ! -name "*debug*" -print -quit)
    fi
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

  if [[ $VARIANT == KernelSU || $VARIANT == KernelSU-Next ]] && ! unzip -tq "$APK_FILE" AndroidManifest.xml >/dev/null; then
    echo "跳过构建 $BUILD_ID：$VARIANT 管理器 APK 无效"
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

echo "ksuCommit=$MANAGER_HEAD_SHA" >> "$GITHUB_OUTPUT"
if [ "$VARIANT" != "FinaSU" ]; then
  find manager-artifacts -type f -name "*.apk" ! -path "$MANAGER_APK" -delete
fi
