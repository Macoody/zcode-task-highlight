#!/bin/bash
# zcode-task-highlight 一键安装（支持 ZCode 与 ChatGPT/Codex）
# 用法: ./apply.sh [zcode|chatgpt|all]    默认 all
# 应用升级后重新运行一次即可（自动按版本备份，可重复运行）
export PATH="/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:$PATH"
set -euo pipefail

MARK="zcode-ui-patch-v26"
DIR="$(cd "$(dirname "$0")" && pwd)"
INJ="$DIR/injector.js"

app_config() {
  case "$1" in
    zcode)
      APP_NAME="ZCode"; APP="/Applications/ZCode.app"
      HTML="out/renderer/index.html"; SECONDARY_GLOB="out/renderer/assets/styles-*.js"
      UNPACK_GLOB="*{.node,-helper,.dylib,.so}"; UNPACK_DIR=""
      ;;
    chatgpt)  # 实验性：曾导致崩溃循环，出问题用 ./rollback.sh chatgpt
      APP_NAME="ChatGPT (Codex GUI) [实验性]"; APP="/Applications/ChatGPT.app"
      HTML="webview/index.html"; SECONDARY_GLOB=""
      UNPACK_GLOB="*{.node,.dylib,.so,.dll}"; UNPACK_DIR="node_modules"
      ;;
    *) echo "❌ 未知应用: $1（可选 zcode|chatgpt|all）"; exit 1 ;;
  esac
}

# 剥离文件尾部已存在的注入器（python3 实现，任何历史格式都能剥离）
strip_old_injector() {
  python3 - "$1" <<'PYSTRIP'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8", errors="surrogatepass").read()
j = s.find("window.__zcodeRunningHL")
if j < 0:
    sys.exit(0)
k = max(s.rfind("(function(){", 0, j), s.rfind("!function(){", 0, j))
if k < 0:
    sys.exit(0)
open(p, "w", encoding="utf-8", errors="surrogatepass").write(s[:k].rstrip() + "\n")
PYSTRIP
}

patch_app() {
  local KEY="$1"
  app_config "$KEY"
  local ASAR="$APP/Contents/Resources/app.asar"
  local UNPACKED="$APP/Contents/Resources/app.asar.unpacked"

  command -v npx >/dev/null 2>&1 || { echo "❌ 需要 Node.js（未找到 npx）: https://nodejs.org"; exit 1; }
  command -v codesign >/dev/null 2>&1 || { echo "❌ 需要 Xcode Command Line Tools: xcode-select --install"; exit 1; }
  [ -d "$APP" ] || { echo "⚠️ 未安装 $APP_NAME，跳过"; return 0; }
  [ -f "$INJ" ] || { echo "❌ 未找到 injector.js（请在仓库目录内运行）"; exit 1; }

  local MAIN_PROC="${APP##*/}"
  MAIN_PROC="${MAIN_PROC%.app}"
  # 三重守卫：完整路径匹配 + 裸名首词匹配（4.0.0 主进程启动几秒后会把命令行改写成裸名，
  # pgrep -x 在改名后失效，ps 首词匹配是唯一稳定判据）
  if ps -axo command= | awk -v exe="$APP/Contents/MacOS/$MAIN_PROC" -v n="$MAIN_PROC" '$1 == exe || $1 == n { found=1 } END { exit found ? 0 : 1 }' || pgrep -x "$MAIN_PROC" >/dev/null 2>&1; then
    echo "❌ $APP_NAME 正在运行，拒绝替换 app.asar；请退出后再运行。"
    exit 2
  fi

  local VERSION
  VERSION=$(defaults read "$APP/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo unknown)
  echo "── $APP_NAME 版本 $VERSION ──"

  if grep -aq "$MARK" "$ASAR" 2>/dev/null; then
    echo "✔ 补丁已存在，无需修改"
    return 0
  fi

  local WORK
  WORK=$(mktemp -d /tmp/task-highlight.XXXXXX)

  echo "📦 解包 app.asar ..."
  npx --yes @electron/asar extract "$ASAR" "$WORK/app" || { echo "❌ 解包失败"; rm -rf "$WORK"; exit 1; }

  # 入口 JS：从渲染页 HTML 里解析 <script src>
  local HTML_PATH="$WORK/app/$HTML" ENTRY_REL
  [ -f "$HTML_PATH" ] || { echo "❌ 未找到 $HTML，可能是不兼容的版本，未做任何修改"; rm -rf "$WORK"; exit 1; }
  ENTRY_REL=$(grep -o 'src="[^"]*\.js"' "$HTML_PATH" | head -1 | sed 's/src="//;s/"$//')
  local ENTRY="$WORK/app/$(dirname "$HTML")/${ENTRY_REL#./}"
  [ -f "$ENTRY" ] || { echo "❌ 未找到入口 JS，未做任何修改"; rm -rf "$WORK"; exit 1; }

  # 次级包：同名 glob 里最大的文件（主应用包）
  local SECONDARY=""
  if [ -n "$SECONDARY_GLOB" ]; then
    SECONDARY=$(ls -S "$WORK/app"/$SECONDARY_GLOB 2>/dev/null | head -1 || true)
  fi

  local TARGETS=("$ENTRY")
  [ -n "$SECONDARY" ] && TARGETS+=("$SECONDARY")
  for f in "${TARGETS[@]}"; do
    strip_old_injector "$f"
    cat "$INJ" >> "$f"
    echo "✔ 注入: ${f#$WORK/app/}"
  done

  local BKDIR="$DIR/backups-$KEY"
  mkdir -p "$BKDIR"
  if [ ! -f "$BKDIR/app.asar.$VERSION.bak" ]; then
    cp "$ASAR" "$BKDIR/app.asar.$VERSION.bak"
    cp -R "$UNPACKED" "$BKDIR/app.asar.unpacked.$VERSION.bak" 2>/dev/null || true
    echo "💾 原版已备份 ${VERSION}"
  fi

  echo "📦 重新打包 ..."
  local PACK_ARGS=(pack "$WORK/app" "$WORK/app-patched.asar" --unpack "$UNPACK_GLOB")
  [ -n "$UNPACK_DIR" ] && PACK_ARGS+=(--unpack-dir "$UNPACK_DIR")
  npx --yes @electron/asar "${PACK_ARGS[@]}"

  rm -rf "$UNPACKED.new"
  if [ -d "$WORK/app-patched.asar.unpacked" ]; then
    cp -R "$WORK/app-patched.asar.unpacked" "$UNPACKED.new"
  fi
  cp "$WORK/app-patched.asar" "$ASAR.new"
  mv -f "$ASAR.new" "$ASAR"
  if [ -d "$UNPACKED.new" ]; then
    rm -rf "$UNPACKED.old"
    mv "$UNPACKED" "$UNPACKED.old" 2>/dev/null || true
    mv "$UNPACKED.new" "$UNPACKED"
    rm -rf "$UNPACKED.old"
  fi
  rm -rf "$WORK"

  # 删除 safeStorage 钥匙串条目：重签后旧 ACL 必然失效导致每次启动弹两次密码；
  # 删除后应用下次启动静默重建（绑定当前签名），代价是需重新登录一次账号
  security delete-generic-password -s "ZCode Credential Encryption" >/dev/null 2>&1 || true

  echo "✍️ 重新签名 ..."
  # 固定 identifier-only DR：TCC 授权（屏幕控制等）绑定应用标识而非签名哈希，重签不再破坏授权
  local REQ='=designated => identifier "dev.zcode.app"'
  codesign --force --deep -s - --requirements "$REQ" "$APP" >/dev/null 2>&1 || true
  codesign --force --deep -s - --requirements "$REQ" "$APP" || { echo "❌ 签名失败，请运行 ./rollback.sh $KEY 恢复"; exit 1; }

  # Computer Use 助手同样固定 identifier-only DR：屏幕控制授权绑的是它的身份，同样要求跨部署稳定
  local CUA="$APP/Contents/Resources/cua-helper/ZCode Computer Use.app"
  if [ -d "$CUA" ]; then
    local CUA_ID
    CUA_ID=$(defaults read "$CUA/Contents/Info.plist" CFBundleIdentifier 2>/dev/null || echo "")
    if [ -n "$CUA_ID" ]; then
      codesign --force --deep -s - --requirements "=designated => identifier \"$CUA_ID\"" "$CUA" >/dev/null 2>&1 || true
      codesign --force --deep -s - --requirements "=designated => identifier \"$CUA_ID\"" "$CUA" >/dev/null 2>&1 || true
      echo "🔐 cua-helper 已固定 identifier DR: $CUA_ID"
    fi
    # 嵌套内容变了，外层补盖重封 CodeResources
    codesign --force -s - --requirements "$REQ" "$APP" >/dev/null 2>&1 || true
  fi

  # 停用应用内更新通道：应用被原地换装会同时抹掉补丁并翻转签名身份（TCC 授权随之失效）
  local UPD_YML="$APP/Contents/Resources/app-update.yml"
  if [ -f "$UPD_YML" ] && [ -s "$UPD_YML" ]; then
    : > "$UPD_YML"
    echo "🚫 已停用应用内更新通道（app-update.yml 置空）；升级请走托管流程"
  fi

  codesign -v --deep "$APP" || echo "⚠️ 深度校验警告（两遍深签后应通过）"
  echo "✅ $APP_NAME 完成！请完全退出该应用后重新打开。"
}

TARGET="${1:-all}"
if [ "$TARGET" = "all" ]; then
  patch_app zcode
else
  patch_app "$TARGET"
fi
