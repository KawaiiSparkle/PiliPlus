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
    if gh release view "$tag" --repo "$repo" >/dev/null 2>&1; then
      gh release download "$tag" --repo "$repo" --pattern "$asset" --dir /tmp/ci-cache --clobber 2>/dev/null || true
    fi
    if [ -f "/tmp/ci-cache/$asset" ]; then
      echo "[ci-cache] restoring $asset ($(du -h "/tmp/ci-cache/$asset" | cut -f1))"
      tar --zstd -xf "/tmp/ci-cache/$asset" -C "$workspace" || echo "[ci-cache] extract failed, continue cold build"
    else
      echo "[ci-cache] no cache asset $asset yet, cold build"
    fi
    ;;
  save)
    paths=()
    for p in "$@"; do
      [ -e "$p" ] && paths+=("$p")
    done
    if [ ${#paths[@]} -eq 0 ]; then
      echo "[ci-cache] nothing to save"
      exit 0
    fi
    mkdir -p /tmp/ci-cache-out
    tar --zstd -cf "/tmp/ci-cache-out/$asset" "${paths[@]}"
    echo "[ci-cache] packed $asset ($(du -h "/tmp/ci-cache-out/$asset" | cut -f1))"
    gh release view "$tag" --repo "$repo" >/dev/null 2>&1 || \
      gh release create "$tag" --repo "$repo" --prerelease --title "CI build cache" --notes "Rolling build cache for CI. Auto-generated; safe to delete."
    gh release upload "$tag" "/tmp/ci-cache-out/$asset" --repo "$repo" --clobber
    echo "[ci-cache] uploaded $asset"
    ;;
  *)
    echo "unknown command: $cmd" >&2
    exit 2
    ;;
esac