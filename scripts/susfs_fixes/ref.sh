#!/usr/bin/env bash
# 输出与驱动匹配的 susfs4ksu 提交。空值沿用对应分支，优先保留用户指定的提交。
set -eu
if [[ -n "${4:-}" && -f "$4" ]] && grep -qx 'custom=true' "$4"; then
  custom=$(awk -F= -v key="$3" '$1 == key {print $2; exit}' "$4")
  if [[ -n "$custom" ]]; then
    echo "$custom"
    exit 0
  fi
fi
case "$1:$2" in
  KernelSU-Next:32cfed953ae8f23ad826f365c36edb3fd56417f0|KernelSU:a142d89611cdc1accbb633da050fee30673f4a2b) column=4 ;; # SUSFS 2.4.0（12 月 24 日）
  KernelSU-Next:4c706b5938665866ebe16944a481a7b91e3396af) column=2 ;; # v3.4.2 / SUSFS 2.3.0
  KernelSU:fdd2012b811825045f757d6dc502707558f140f7) column=3 ;;      # v3.3.2 / SUSFS 2.4.0
  *) exit 0 ;;
esac
awk -v branch="$3" -v col="$column" '$1 == branch {print $col; found=1} END {exit !found}' <<'REFS'
gki-android12-5.10 ca7093a1a26f7911987110c34a1352d74cfb1d09 cfa08c385724de6a7c172a0e024b69ca3cd92953 10182e277155b9b9f3875f1578711ab87da3c991
gki-android13-5.10 fec037cb8a0de768dd97d16fa65737cb6121b870 bb2250359bcc27908f7e09e0d4968aebe11c1a0d 8773d30221f1e5d9acb27bac0d30dc5ff64b8278
gki-android13-5.15 2ad297356931ba06b4edc0860f42fdd143b02ffd c3ab23fd300e98c7a6a35549043ce19fed93bc47 c5bef918803b70f1852cdd954665cddc1d8d7c6e
gki-android14-5.15 3f890832e5edd68a4a40f62275fd7299f894e37f 682545d7c1175993154e32ca6a35eb7ea53cb476 65b1bbeb2eceec20f877f4dc7ad181b8dbc46141
gki-android14-6.1  5369359dbd10f6dd8cbdd59d1df7b788b29b168c 09536c50a08699a51992b114ab69aee3f5d2fe13 7489a211543e2a2b22f95d3c2f971ba642ecbe31
gki-android15-6.6  2d11d711de80f0f749b3055f8da8f7b9682454e4 d7351e7bafb92a4e4ada170c96311ddb7a9b1815 07b2a14499589df95de0cec1acb9d65054ba118e
gki-android16-6.12 acb92d4abc922cac384a207744b2db40281a7c7f d76cbfa9b467183868bccb0dc7e202e6eefb4327 645cbae074d0c2d13490af771ec35326e399e816
REFS
