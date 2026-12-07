#!/usr/bin/env bash
# Altare 非 root 应用：在用户空间装 TG-Persona 的 CF 环境（Chrome / Xvfb / 中文字体）
#
# 用法：放进 fork 仓库的 scripts/altare-user-env.sh，Altare 安装命令改成：
#   pip install -r requirements-base.txt && bash scripts/altare-user-env.sh
# 任何一步失败都不中断部署（不 set -e），只记日志；最终验收看面板的 CF 环境页。
# 需要 Altare 环境变量：TG_CHROME_DIR=/home/container/chrome
#                       PIP_NO_CACHE_DIR=1
#                       TMPDIR=/home/container/tmp

set -u
HOME_DIR="${HOME:-/home/container}"
TOOLS_DIR="$HOME_DIR/tools"
TMP_DIR="${TMPDIR:-$HOME_DIR/tmp}"
CHROME_DIR="${TG_CHROME_DIR:-$HOME_DIR/chrome}"
FONT_DIR="$HOME_DIR/.local/share/fonts"
XVFB_ROOT="$HOME_DIR/xvfb-root"
APT_DIR="$HOME_DIR/apt"
LIB_DIR="$HOME_DIR/user-libs"

mkdir -p "$TOOLS_DIR" "$TMP_DIR" "$FONT_DIR" "$XVFB_ROOT" "$APT_DIR/lists/partial" "$APT_DIR/archives/partial" "$APT_DIR/cache" "$LIB_DIR"
export TMPDIR="$TMP_DIR" PIP_NO_CACHE_DIR=1

log() { echo "[altare-user-env] $*"; }
have() { command -v "$1" >/dev/null 2>&1; }

log "用户：$(whoami)（id $(id -u)），HOME=$HOME_DIR，PATH=$PATH"
log "磁盘：$(df -h "$HOME_DIR" 2>/dev/null | tail -1)"
log "工具：curl=$(have curl && echo 有 || echo 无) dpkg-deb=$(have dpkg-deb && echo 有 || echo 无) apt-get=$(have apt-get && echo 有 || echo 无) fc-cache=$(have fc-cache && echo 有 || echo 无) fc-list=$(have fc-list && echo 有 || echo 无) ldd=$(have ldd && echo 有 || echo 无)"

# 找到 venv 的 python
PY=""
for c in "$HOME_DIR/.venv/bin/python" "$VIRTUAL_ENV/bin/python" python3 python; do
  if [ -n "$c" ] && [ -x "$c" ]; then PY="$c"; break; fi
done
[ -z "$PY" ] && PY="$(command -v python3 || command -v python || echo python)"
VENV_BIN="$(dirname "$PY")"
log "python 用 $PY（$($PY --version 2>&1))"

# ---------- 1. Playwright 驱动包（pip，无缓存，走 $TMP_DIR）----------
log "== 1. 装 Playwright Python 包"
if "$PY" -c "import playwright" 2>/dev/null; then
  log "Playwright 已装，跳过"
else
  "$PY" -m pip install --no-cache-dir --upgrade playwright "Pillow>=10.0" 2>&1 | tail -3
  "$PY" -c "import playwright; print('Playwright OK')" 2>&1 | tail -1
fi

# ---------- 2. 官方 Chrome：下载 .deb 解压到 $TG_CHROME_DIR（不用 root）----------
log "== 2. 装官方 Chrome 到 $CHROME_DIR"
CHROME_BIN="$CHROME_DIR/opt/google/chrome/google-chrome"
if [ -x "$CHROME_BIN" ]; then
  log "Chrome 已存在，跳过"
else
  ARCH="$(uname -m)"
  if [ "$ARCH" = "aarch64" ] || [ "$ARCH" = "arm64" ]; then
    DEB_URL="https://dl.google.com/linux/direct/google-chrome-stable_current_arm64.deb"
  else
    DEB_URL="https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb"
  fi
  DEB="$TMP_DIR/google-chrome-stable.deb"
  if have curl; then
    curl -L --progress-bar -o "$DEB" "$DEB_URL" 2>&1 | tail -2
  else
    "$PY" -c "import urllib.request; urllib.request.urlretrieve('$DEB_URL', '$DEB')" 2>&1 | tail -2
  fi
  if [ -s "$DEB" ]; then
    log "Chrome .deb 下好：$(du -h "$DEB" | cut -f1)"
    if have dpkg-deb; then
      mkdir -p "$CHROME_DIR"
      dpkg-deb -x "$DEB" "$CHROME_DIR" 2>&1 | tail -2
      rm -f "$DEB"
      if [ -x "$CHROME_BIN" ]; then
        log "Chrome 解压完成：$("$CHROME_BIN" --version 2>&1 | head -1)"
        if have ldd; then
          MISSING="$(ldd "$CHROME_BIN" 2>/dev/null | grep "not found" || true)"
          [ -n "$MISSING" ] && log "Chrome 缺系统库：$(echo "$MISSING" | awk '{print $1}' | tr '\n' ' ')" || log "Chrome 依赖库齐全"
        fi
      else
        log "Chrome 解压失败，二进制不在 $CHROME_BIN"
      fi
    else
      log "没有 dpkg-deb，无法解压 Chrome .deb（先装 Chrome 这步跳过）"
    fi
  else
    log "Chrome .deb 下载失败"
  fi
fi

# ---------- 3. 中文字体：Noto Sans CJK SC 放到用户字体目录 ----------
log "== 3. 装中文字体到 $FONT_DIR"
for W in Regular Bold; do
  F="NotoSansCJKsc-$W.otf"
  if [ -s "$FONT_DIR/$F" ]; then log "$F 已存在"; continue; fi
  URL1="https://github.com/notofonts/noto-cjk/raw/main/Sans/SubsetOTF/SC/$F"
  URL2="https://raw.githubusercontent.com/notofonts/noto-cjk/main/Sans/SubsetOTF/SC/$F"
  if have curl; then
    curl -L -s -o "$FONT_DIR/$F" "$URL1" || curl -L -s -o "$FONT_DIR/$F" "$URL2"
  else
    "$PY" -c "import urllib.request; urllib.request.urlretrieve('$URL1', '$FONT_DIR/$F')" 2>/dev/null || \
    "$PY" -c "import urllib.request; urllib.request.urlretrieve('$URL2', '$FONT_DIR/$F')" 2>/dev/null || true
  fi
  [ -s "$FONT_DIR/$F" ] && log "$F 下好 $(du -h "$FONT_DIR/$F" | cut -f1)" || log "$F 下载失败"
done
if have fc-cache; then
  fc-cache -f "$FONT_DIR" >/dev/null 2>&1
  log "fc-cache 已跑；中文字体：$(fc-list :lang=zh 2>/dev/null | wc -l) 个"
elif have fc-list; then
  log "有 fc-list 无 fc-cache；中文字体：$(fc-list :lang=zh 2>/dev/null | wc -l) 个"
else
  log "系统无 fontconfig（无 fc-list/fc-cache），字体文件已放好但面板可能检测不到"
fi

# ---------- 4. Xvfb：apt 只下载 .deb（不用 root），解压到用户目录 ----------
log "== 4. 装 Xvfb 到 $XVFB_ROOT"
if [ -x "$XVFB_ROOT/usr/bin/Xvfb" ]; then
  log "Xvfb 已解压过，跳过"
elif have apt-get && have dpkg-deb; then
  OPTS="-o Dir::State::lists=$APT_DIR/lists -o Dir::Cache::archives=$APT_DIR/archives -o Dir::Cache=$APT_DIR/cache"
  # shellcheck disable=SC2086
  apt-get $OPTS update -qq 2>&1 | tail -2
  cd "$APT_DIR/archives" || exit 0
  # 只下载不安装：一次拿到完整依赖闭包；失败则退回逐个 download
  # shellcheck disable=SC2086
  if ! apt-get $OPTS install --download-only -y --no-install-recommends xvfb xserver-common xkb-data x11-xkb-utils libxfont2 libxkbfile1 2>&1 | tail -2; then
    log "闭包下载失败，改逐个 download"
    # shellcheck disable=SC2086
    apt-get $OPTS download xvfb xserver-common xkb-data x11-xkb-utils libxfont2 libxkbfile1 libfontenc1 libpixman-1-0 libxau6 libxdmcp6 libbsd0 2>&1 | tail -2
  fi
  for d in "$APT_DIR"/archives/*.deb; do
    [ -f "$d" ] && dpkg-deb -x "$d" "$XVFB_ROOT" 2>/dev/null
  done
  log "已解压 .deb：$(ls "$APT_DIR"/archives/*.deb 2>/dev/null | wc -l) 个"
  if [ -x "$XVFB_ROOT/usr/bin/Xvfb" ]; then
    mkdir -p "$TOOLS_DIR/bin"
    ln -sf "$XVFB_ROOT/usr/bin/Xvfb" "$TOOLS_DIR/bin/Xvfb"
    ln -sf "$XVFB_ROOT/usr/bin/Xvfb" "$VENV_BIN/Xvfb"
    log "Xvfb 已放到 $VENV_BIN/Xvfb（PATH 内：$(command -v Xvfb || echo 未找到)）"
    if have ldd; then
      MISSING="$(ldd "$XVFB_ROOT/usr/bin/Xvfb" 2>/dev/null | grep "not found" || true)"
      [ -n "$MISSING" ] && log "Xvfb 缺系统库：$(echo "$MISSING" | awk '{print $1}' | tr '\n' ' ')" || log "Xvfb 依赖库齐全"
    fi
    # 冒烟测试：起一个 Xvfb 看看能不能活 3 秒（键盘数据缺失会在这里暴露）
    timeout 6 "$XVFB_ROOT/usr/bin/Xvfb" :99 -screen 0 800x600x24 -nolisten tcp >/tmp/xvfb-smoke.log 2>&1 &
    sleep 3
    if kill -0 $! 2>/dev/null; then log "Xvfb 冒烟测试：能启动"; kill $! 2>/dev/null; else log "Xvfb 冒烟测试：启动失败，见 /tmp/xvfb-smoke.log：$(tail -3 /tmp/xvfb-smoke.log 2>/dev/null | tr '\n' ' ')"; fi
    wait 2>/dev/null || true
  else
    log "Xvfb 二进制没解出来"
  fi
else
  log "无 apt-get 或 dpkg-deb，Xvfb 这步跳过"
fi

# ---------- 5. 汇总 ----------
log "== 汇总"
log "Playwright：$("$PY" -c "import playwright; print('OK')" 2>&1 | tail -1)"
log "Chrome：$([ -x "$CHROME_BIN" ] && "$CHROME_BIN" --version 2>&1 | head -1 || echo 未装)"
log "Xvfb：$(command -v Xvfb || echo 未在 PATH)"
log "中文字体文件：$(ls "$FONT_DIR" 2>/dev/null | wc -l) 个"
log "完成。面板 CF 环境页是最终验收。"
