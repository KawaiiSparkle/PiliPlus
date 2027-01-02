#!/usr/bin/env bash
# 用法：
#   ci_cache.sh restore <release-tag> <asset-name>
#   ci_cache.sh save    <release-tag> <asset-name> <path...>
# 把构建中间产物打包进 GitHub Release 资产，下一次构建前拉取，实现增量构建。
# 支持 Linux / macOS(GNU tar via gtar) / Windows(Git Bash)。
set -euo pipefail

cmd="$1"; tag="$2"; asset="$3"; shift 3
repo="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY not set}"
workspace="${GITHUB_WORKSPACE:-.}"
home_dir="${HOME:-/root}"

# Git Bash on Windows: 转成 /c/... 形式，便于比较前缀
if command -v cygpath >/dev/null 2>&1; then
  workspace="$(cygpath -u "$workspace" 2>/dev/null || echo "$workspace")"
  home_dir="$(cygpath -u "$home_dir" 2>/dev/null || echo "$home_dir")"
fi

# GNU tar（Linux 原生；macOS 用 gtar；Windows Git Bash 自带 GNU tar）
TAR_CMD=""
if tar --version 2>/dev/null | grep -qi 'GNU tar'; then
  TAR_CMD="tar"
elif command -v gtar >/dev/null 2>&1; then
  TAR_CMD="gtar"
else
  echo "[ci-cache] no GNU tar available, skipping cache" >&2
  exit 0
fi

PY=""
for cand in python3 python; do
  if command -v "$cand" >/dev/null 2>&1; then PY="$cand"; break; fi
done

list_assets() {
  [ -n "$PY" ] || return 0
  gh api "repos/$repo/releases/tags/$tag" 2>/dev/null \
    | "$PY" -c 'import sys,json; d=json.load(sys.stdin); [print(a["name"], a["id"], a["size"]) for a in d.get("assets",[])]' || true
}

file_size() {
  stat -c%s "$1" 2>/dev/null || stat -f%z "$1" 2>/dev/null || echo 0
}

copy_dir_contents() {
  src="$1"; dst="$2"
  [ -d "$src" ] || return 0
  mkdir -p "$dst"
  ( cd "$src" && for e in * .[!.]*; do
      [ -e "$e" ] || continue
      cp -a "$e" "$dst/" || true
    done )
}

case "$cmd" in
  restore)
    tmp="${TMPDIR:-/tmp}/ci-cache"
    mkdir -p "$tmp"
    out="$tmp/$asset"
    assets="$(list_assets | grep -E "^${asset}(\\.part[0-9]+)? " | sort -k1 || true)"
    if [ -z "$assets" ]; then
      echo "[ci-cache] no cache asset $asset yet, cold build"
      exit 0
    fi
    rm -f "$out" "$out".part*
    count=$(printf '%s\n' "$assets" | wc -l | tr -d ' ')
    idx=0
    while IFS= read -r line; do
      [ -z "$line" ] && continue
      read -r name id size <<< "$line"
      part="$out"
      [ "$count" -gt 1 ] && part="$out.part$(printf '%03d' $idx)"
      for try in 1 2 3; do
        curl -fsSL --retry 3 --retry-delay 5 -H "Authorization: Bearer ${GH_TOKEN}" -H "Accept: application/octet-stream" \
          "https://api.github.com/repos/$repo/releases/assets/$id" -o "$part" || true
        actual=$(file_size "$part")
        [ "$actual" = "$size" ] && break
        echo "[ci-cache] retry $try $name ($actual/$size)"; sleep 5
      done
      idx=$((idx+1))
    done <<< "$assets"
    if [ "$count" -gt 1 ]; then
      cat "$out".part* > "$out" && rm -f "$out".part*
    fi
    if [ ! -f "$out" ]; then echo "[ci-cache] download failed, cold build"; exit 0; fi
    echo "[ci-cache] restoring $asset ($(du -h "$out" | cut -f1))"
    extract="${TMPDIR:-/tmp}/ci-cache-extract"
    rm -rf "$extract" && mkdir -p "$extract"
    "$TAR_CMD" -I zstd -xf "$out" -C "$extract" || { echo "[ci-cache] extract failed, continue cold build"; exit 0; }
    if [ -d "$extract/__workspace__" ]; then
      copy_dir_contents "$extract/__workspace__" "$workspace"
    fi
    if [ -d "$extract/__home__" ]; then
      copy_dir_contents "$extract/__home__" "$home_dir"
    fi
    # 顶层 .gradle 来自 home（-C HOME 打包）；其余（.dart_tool / build / home）来自 workspace 或旧格式
    if [ -d "$extract/.gradle" ]; then
      mkdir -p "$home_dir" && cp -a "$extract/.gradle" "$home_dir/" || true
    fi
    if [ -d "$extract/home/runner/.gradle" ]; then
      mkdir -p "$home_dir" && cp -a "$extract/home/runner/.gradle" "$home_dir/" || true
    fi
    for e in "$extract"/* "$extract"/.[!.]*; do
      [ -e "$e" ] || continue
      base="$(basename "$e")"
      case "$base" in
        __workspace__|__home__|.gradle|home) ;;
        *) cp -a "$e" "$workspace/" || true ;;
      esac
    done
    rm -rf "$extract"
    echo "[ci-cache] restored $asset"
    ;;
  save)
    ws_items=()
    home_items=()
    for p in "$@"; do
      case "$p" in
        /*) abs="$p" ;;
        *) abs="$workspace/$p" ;;
      esac
      # 去掉尾部斜杠
      abs="${abs%/}"
      [ -e "$abs" ] || continue
      case "$abs" in
        "$home_dir"/*) home_items+=("${abs#$home_dir/}") ;;
        "$workspace"/*) ws_items+=("${abs#$workspace/}") ;;
        *) echo "[ci-cache] skip path outside workspace/home: $p" >&2 ;;
      esac
    done
    if [ ${#ws_items[@]} -eq 0 ] && [ ${#home_items[@]} -eq 0 ]; then
      echo "[ci-cache] nothing to save"; exit 0
    fi
    out_dir="${TMPDIR:-/tmp}/ci-cache-out"
    mkdir -p "$out_dir"
    rm -f "$out_dir/$asset" "$out_dir/$asset".part*
    # 用 -C + 相对路径打包，跨平台不依赖绝对路径；home 的顶层是 .gradle，workspace 是 .dart_tool / build
    tar_args=()
    [ ${#ws_items[@]} -gt 0 ] && tar_args+=(-C "$workspace" "${ws_items[@]}")
    [ ${#home_items[@]} -gt 0 ] && tar_args+=(-C "$home_dir" "${home_items[@]}")
    "$TAR_CMD" -I zstd -cf "$out_dir/$asset" "${tar_args[@]}"
    echo "[ci-cache] packed $asset ($(du -h "$out_dir/$asset" | cut -f1))"
    gh release view "$tag" --repo "$repo" >/dev/null 2>&1 || \
      gh release create "$tag" --repo "$repo" --prerelease --title "CI build cache" --notes "Rolling build cache for CI. Auto-generated; safe to delete." >/dev/null 2>&1 || true
    for old in $(list_assets | awk -v a="$asset" '$1==a || index($1,a".part")==1 {print $1}'); do
      gh release delete-asset "$tag" "$old" --repo "$repo" -y >/dev/null 2>&1 || true
    done
    size=$(file_size "$out_dir/$asset")
    if [ "$size" -gt 1900000000 ]; then
      (cd "$out_dir" && split -b 1800000000 -d -a 2 "$asset" "$asset.part")
      for p in "$out_dir/$asset".part*; do
        gh release upload "$tag" "$p" --repo "$repo" --clobber
      done
      rm -f "$out_dir/$asset"
    else
      gh release upload "$tag" "$out_dir/$asset" --repo "$repo" --clobber
    fi
    echo "[ci-cache] uploaded $asset"
    ;;
  *) echo "unknown command: $cmd" >&2; exit 2 ;;
esac