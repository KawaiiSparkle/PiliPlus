#!/usr/bin/env bash
# 用法：
#   ci_cache.sh restore <release-tag> <asset-name>
#   ci_cache.sh save    <release-tag> <asset-name> <path...>
# 把构建中间产物打包进 GitHub Release 资产，下一次构建前拉取，实现增量构建。
set -euo pipefail

cmd="$1"; tag="$2"; asset="$3"; shift 3
repo="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY not set}"
workspace="${GITHUB_WORKSPACE:-.}"

case "$cmd" in
  restore)
    mkdir -p /tmp/ci-cache
    out="/tmp/ci-cache/$asset"
    # 列出 Release 资产，按名称匹配；支持分卷（asset.partNN）
    mapfile -t parts < <(gh api "repos/$repo/releases/tags/$tag" --jq '.assets[].name' 2>/dev/null | grep -E "^${asset}" | sort || true)
    if [ ${#parts[@]} -eq 0 ]; then
      echo "[ci-cache] no cache asset $asset yet, cold build"
      exit 0
    fi
    rm -f "$out" "$out".part*
    for name in "${parts[@]}"; do
      id=$(gh api "repos/$repo/releases/tags/$tag" --jq --arg n "$name" '.assets[] | select(.name==$n) | .id')
      size=$(gh api "repos/$repo/releases/tags/$tag" --jq --arg n "$name" '.assets[] | select(.name==$n) | .size')
      part="$out.part$(printf '%03d' ${#parts[@]})"
      [ "$name" = "$asset" ] && part="$out"
      for try in 1 2 3; do
        curl -fsSL --retry 3 --retry-delay 5 -H "Authorization: Bearer ${GH_TOKEN}" -H "Accept: application/octet-stream" \
          "https://api.github.com/repos/$repo/releases/assets/$id" -o "$part" || true
        actual=$(stat -c%s "$part" 2>/dev/null || echo 0)
        if [ "$actual" = "$size" ]; then break; fi
        echo "[ci-cache] retry $try $name ($actual/$size)"; sleep 5
      done
    done
    # 分卷合并
    if [ ${#parts[@]} -gt 1 ]; then
      cat "$out".part* > "$out" && rm -f "$out".part*
    fi
    if [ ! -f "$out" ]; then echo "[ci-cache] download failed, cold build"; exit 0; fi
    echo "[ci-cache] restoring $asset ($(du -h "$out" | cut -f1))"
    tar --zstd -xf "$out" -C "$workspace" || echo "[ci-cache] extract failed, continue cold build"
    ;;
  save)
    paths=()
    for p in "$@"; do
      [ -e "$p" ] && paths+=("$p")
    done
    if [ ${#paths[@]} -eq 0 ]; then echo "[ci-cache] nothing to save"; exit 0; fi
    mkdir -p /tmp/ci-cache-out
    rm -f "/tmp/ci-cache-out/$asset" "/tmp/ci-cache-out/$asset".part*
    tar --zstd -cf "/tmp/ci-cache-out/$asset" "${paths[@]}"
    echo "[ci-cache] packed $asset ($(du -h "/tmp/ci-cache-out/$asset" | cut -f1))"
    gh release view "$tag" --repo "$repo" >/dev/null 2>&1 || \
      gh release create "$tag" --repo "$repo" --prerelease --title "CI build cache" --notes "Rolling build cache for CI. Auto-generated; safe to delete."
    # 超过 ~1.9GB 自动分卷
    size=$(stat -c%s "/tmp/ci-cache-out/$asset")
    if [ "$size" -gt 1900000000 ]; then
      (cd /tmp/ci-cache-out && split -b 1800000000 -d -a 2 "$asset" "$asset.part")
      for p in /tmp/ci-cache-out/$asset.part*; do
        gh release upload "$tag" "$p" --repo "$repo" --clobber
      done
      rm -f "/tmp/ci-cache-out/$asset"
    else
      gh release upload "$tag" "/tmp/ci-cache-out/$asset" --repo "$repo" --clobber
    fi
    echo "[ci-cache] uploaded $asset"
    ;;
  *)
    echo "unknown command: $cmd" >&2
    exit 2
    ;;
esac