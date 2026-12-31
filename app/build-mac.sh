#!/bin/bash
# BloodSnap 打包（在 Mac 上跑）：Blood 编译 -> .app -> 固定身份签名 -> 装 /Applications
# （2026-12-30 用户已把 app 移到 /Applications 并在该路径授权，勿装回 ~/Applications）
#
# 签名根治（2026-12-30）：禁止 ad-hoc 签名。ad-hoc 每次重装 cdhash 变，
# TCC（屏幕录制/辅助功能）授权随之失效，用户每次都要重新加权限。
# 一律用登录钥匙串里的自签代码签名证书「BloodSnap Signing」
# （SHA-1 C4D1C3DE3D557B3B20CC2A152DA2796123230CBD，code signing EKU，
# 已设信任；私钥只留 Mac 登录钥匙串，不导出不外传）签名，
# designated requirement 固定为
#   identifier "com.waityan.bloodsnap" and certificate root = H"c4d1c3de..."
# 授权跨重装保留。身份缺失/不可用时构建直接失败，绝不回退 ad-hoc。
# 可用 BLOODSNAP_SIGN_IDENTITY 覆盖身份名（换证书时同步改本注释）。
#
# SSH 会话里登录钥匙串不可用（codesign 报 errSecInternalComponent），
# 本脚本先试签探活：当前会话签不了时自动经 launchctl 转到 GUI 会话
# 重跑自身（锁文件防重复执行），日志回传本终端。
# 用法: bash build-mac.sh [blood二进制路径]
set -euo pipefail
cd "$(dirname "$0")"
BLOOD="${1:-$HOME/blood-pilot-stitch/toolchain/bin/blood}"
SIGN_IDENTITY="${BLOODSNAP_SIGN_IDENTITY:-BloodSnap Signing}"

if ! security find-identity -v -p codesigning | grep -F "\"$SIGN_IDENTITY\"" >/dev/null; then
  echo "error: 代码签名身份「$SIGN_IDENTITY」不在登录钥匙串或不受信任。" >&2
  echo "先在钥匙串建自签代码签名证书（名称 $SIGN_IDENTITY，类型 Code Signing 并设信任），不要回退 ad-hoc。" >&2
  exit 1
fi

# 试签探活：SSH 会话签不了就转 GUI 会话重跑（只转一次）。
if [ "${BLOODSNAP_BUILD_GUI:-}" != "1" ]; then
  SIGN_TMP="$(mktemp -d /tmp/bloodsnap-sign-probe.XXXXXX)"
  cp /bin/ls "$SIGN_TMP/ls"
  if ! codesign --force --sign "$SIGN_IDENTITY" --timestamp=none \
        "$SIGN_TMP/ls" >/dev/null 2>&1; then
    rm -rf "$SIGN_TMP"
    if launchctl print "gui/$(id -u)" >/dev/null 2>&1; then
      echo "当前会话无法使用钥匙串签名身份，转 GUI 会话构建…"
      BUILD_LOG="/tmp/bloodsnap-build-$$.log"
      BUILD_LOCK="/tmp/bloodsnap-build-$$.lock"
      BUILD_WRAPPER="/tmp/bloodsnap-build-$$.sh"
      BUILD_LABEL="com.waityan.bloodsnap.build.$$"
      {
        printf '#!/bin/bash\n'
        printf 'mkdir %q 2>/dev/null || exit 0\n' "$BUILD_LOCK"
        printf 'BLOODSNAP_BUILD_GUI=1 BLOODSNAP_SIGN_IDENTITY=%q bash %q %q >%q 2>&1\n' \
          "$SIGN_IDENTITY" "$PWD/build-mac.sh" "$BLOOD" "$BUILD_LOG"
        printf 'echo "EXIT:$?" >>%q\n' "$BUILD_LOG"
      } >"$BUILD_WRAPPER"
      chmod 700 "$BUILD_WRAPPER"
      : >"$BUILD_LOG"
      launchctl remove "$BUILD_LABEL" 2>/dev/null || true
      launchctl submit -l "$BUILD_LABEL" -- /bin/bash "$BUILD_WRAPPER"
      BUILD_RC=""
      for _ in $(seq 1 240); do
        if grep -q '^EXIT:' "$BUILD_LOG" 2>/dev/null; then
          BUILD_RC="$(grep '^EXIT:' "$BUILD_LOG" | tail -1 | cut -d: -f2)"
          break
        fi
        sleep 1
      done
      cat "$BUILD_LOG" || true
      launchctl remove "$BUILD_LABEL" 2>/dev/null || true
      rm -rf "$BUILD_WRAPPER" "$BUILD_LOCK"
      if [ -z "$BUILD_RC" ]; then
        echo "error: GUI 会话构建超时未回（日志 $BUILD_LOG）" >&2
        exit 1
      fi
      exit "$BUILD_RC"
    fi
    echo "error: 当前会话无法使用签名身份「$SIGN_IDENTITY」（钥匙串锁定），且无 GUI 会话可转。" >&2
    echo "请在 Mac 桌面终端里跑本脚本，不要回退 ad-hoc。" >&2
    exit 1
  fi
  rm -rf "$SIGN_TMP"
fi

echo "blood: $BLOOD ($($BLOOD --version))"
echo "sign identity: $SIGN_IDENTITY"
"$BLOOD" check
"$BLOOD" build bloodsnap.main -o /tmp/BloodSnap-bin
strip /tmp/BloodSnap-bin || true

APP="/Applications/BloodSnap.app"
pkill -x BloodSnap || true
sleep 1
rm -rf "$APP"
# 清旧位置副本，防同 bundle id 两份干扰 URL scheme 路由
rm -rf "$HOME/Applications/BloodSnap.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp /tmp/BloodSnap-bin "$APP/Contents/MacOS/BloodSnap"
cp Info.plist "$APP/Contents/Info.plist"
# 本地化权限说明（en/zh-Hans InfoPlist.strings 进 Resources）
for loc in en zh-Hans; do
  mkdir -p "$APP/Contents/Resources/$loc.lproj"
  cp "$loc.lproj/InfoPlist.strings" "$APP/Contents/Resources/$loc.lproj/InfoPlist.strings"
done
# icon（图标 B：青绿底虚线选区光标；icon.iconset 已 libimagequant 量化并去掉
# 重复档 256/512 与超大档 512@2x，最大 512px，icns 压回百K内；rm 行为旧非标准名守卫保留）
rm -f icon.iconset/icon_64x64.png icon.iconset/icon_64x64@2x.png icon.iconset/icon_1024x1024.png
iconutil -c icns icon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
# 菜单栏模板图（18/36/54 -> MenuBarTemplate/@2x/@3x，bs_app.m 从 Resources 加载）
cp icon-proposals/menubar-template-18.png "$APP/Contents/Resources/MenuBarTemplate.png"
cp icon-proposals/menubar-template-36.png "$APP/Contents/Resources/MenuBarTemplate@2x.png"
cp icon-proposals/menubar-template-54.png "$APP/Contents/Resources/MenuBarTemplate@3x.png"
codesign --force --sign "$SIGN_IDENTITY" --timestamp=none "$APP"
codesign --verify --verbose=2 "$APP"
codesign -d -r- "$APP" 2>&1 | grep designated || true
codesign -dvvv "$APP" 2>&1 | grep -E 'Identifier=|CDHash=|Authority=' || true
echo "installed: $APP"
du -sh "$APP"
ls -l "$APP/Contents/MacOS/BloodSnap"
