#!/usr/bin/env bash
# Altare 非 root 应用：在用户空间装 TG-Persona 的 CF 环境（Chrome / Xvfb / 中文字体）
# v4：不再依赖 apt（v1 的 apt 下载在 Altare 上没跑通），改用 Python 解析 Debian/Ubuntu
#      软件源的 Packages.xz，自己算依赖闭包、下载 .deb、解压到用户目录。
#      Chrome / Xvfb / fc-list 用 wrapper 脚本启动，只给它们自己加 LD_LIBRARY_PATH，
#      不污染面板进程。
# v4（2026-12-07）：修两处。①字体：上游把 NotoSansCJKsc-* 改名成 NotoSansSC-*，
#      v1–v3 下的其实是 14 字节的 404 页面；改用正确文件名，并校验字体魔数
#      （OTTO/TTF/TTC 且 >1MB），不合格就删掉重下；download() 加 curl -f，
#      404 不再存成假文件。②Xvfb：X server 写死了 /usr/bin/xkbcomp（编译进
#      二进制的 XKB_BIN_DIR，PATH 没用；本地核对 bookworm 版 Xvfb 全文件只有
#      一个 "/usr/bin" 出现），把它等长替换成 /tmp/x，xkbcomp 拷到 /tmp/x/xkbcomp。
#
# 用法：Altare 安装命令：
#   pip install -r requirements-base.txt && bash scripts/altare-user-env.sh
# 需要 Altare 环境变量：
#   TG_CHROME_DIR=/home/container/chrome
#   PIP_NO_CACHE_DIR=1
#   TMPDIR=/home/container/tmp
#   TG_CHROME_PATH=/home/container/tools/bin/google-chrome  （wrapper，带自有库路径）
#   TG_XVFB_XKBDIR=/home/container/xvfb-root/usr/share/X11/xkb
#   FONTCONFIG_FILE=/home/container/tools/fonts.conf
# 任何一步失败都不中断部署，只记日志；最终验收看面板的 CF 环境页。

set -u
HOME_DIR="${HOME:-/home/container}"
TOOLS_DIR="$HOME_DIR/tools"
BIN_DIR="$TOOLS_DIR/bin"
TMP_DIR="${TMPDIR:-$HOME_DIR/tmp}"
CHROME_DIR="${TG_CHROME_DIR:-$HOME_DIR/chrome}"
FONT_DIR="$HOME_DIR/.local/share/fonts"
XVFB_ROOT="$HOME_DIR/xvfb-root"
APT_DIR="$HOME_DIR/apt"
LIB_DIR="$HOME_DIR/user-libs"
mkdir -p "$TOOLS_DIR" "$BIN_DIR" "$TMP_DIR" "$FONT_DIR" "$XVFB_ROOT" "$APT_DIR/lists/partial" "$APT_DIR/archives/partial" "$APT_DIR/cache" "$LIB_DIR"
export TMPDIR="$TMP_DIR" PIP_NO_CACHE_DIR=1

log() { echo "[altare-user-env] $*"; }
have() { command -v "$1" >/dev/null 2>&1; }

# 系统信息：发行版 / 代号 / 架构（决定去哪个软件源拿 .deb）
OS_ID="debian"; OS_CODENAME="bookworm"
if [ -f /etc/os-release ]; then
  # shellcheck disable=SC1091
  . /etc/os-release
  OS_ID="${ID:-debian}"
  OS_CODENAME="${VERSION_CODENAME:-bookworm}"
fi
case "$(uname -m)" in
  aarch64|arm64) DEB_ARCH="arm64"; LIB_TRIPLET="aarch64-linux-gnu" ;;
  *)             DEB_ARCH="amd64"; LIB_TRIPLET="x86_64-linux-gnu" ;;
esac
case "$OS_ID" in
  ubuntu) DEB_MIRROR="http://archive.ubuntu.com/ubuntu" ;;
  *)      DEB_MIRROR="http://deb.debian.org/debian" ;;
esac
LIB_PATHS="$LIB_DIR/usr/lib/$LIB_TRIPLET:$LIB_DIR/lib/$LIB_TRIPLET"

log "用户：$(whoami)（id $(id -u)），HOME=$HOME_DIR"
log "系统：$OS_ID/$OS_CODENAME/$DEB_ARCH，磁盘：$(df -h "$HOME_DIR" 2>/dev/null | tail -1)"
log "工具：curl=$(have curl && echo 有 || echo 无) dpkg-deb=$(have dpkg-deb && echo 有 || echo 无) python3=$(have python3 && echo 有 || echo 无) ldd=$(have ldd && echo 有 || echo 无)"

# 找到 venv 的 python
PY=""
for c in "$HOME_DIR/.venv/bin/python" "$VIRTUAL_ENV/bin/python" python3 python; do
  if [ -n "$c" ] && [ -x "$c" ]; then PY="$c"; break; fi
done
[ -z "$PY" ] && PY="$(command -v python3 || command -v python || echo python)"
VENV_BIN="$(dirname "$PY")"
log "python 用 $PY（$($PY --version 2>&1))"

download() { # download <url> <dest>：curl 优先，urllib 兜底；curl 加 -f，404 不存成假文件
  if have curl; then
    curl -f -L -s --retry 2 -o "$2" "$1" 2>/dev/null && [ -s "$2" ]
  else
    "$PY" -c "import urllib.request,sys; urllib.request.urlretrieve(sys.argv[1], sys.argv[2])" "$1" "$2" 2>/dev/null && [ -s "$2" ]
  fi
}

# ---------- .deb 解析器：算依赖闭包、下载、解压（不经过 apt）----------
cat > "$TMP_DIR/debget.py" <<'PYEOF'
"""不依赖 apt 装 .deb：读软件源 Packages.xz，算依赖闭包，下载并解压到用户目录。

用法：python3 debget.py <target-dir> <pkg1> <pkg2> ...
环境：DEB_MIRROR / DEB_CODENAME / DEB_ARCH / DEB_ARCHIVES / DEB_PKG_CACHE
"""
import io, lzma, os, re, subprocess, sys, tarfile, urllib.request

TARGET = sys.argv[1]
WANT = sys.argv[2:]
MIRROR = os.environ["DEB_MIRROR"]
CODENAME = os.environ["DEB_CODENAME"]
ARCH = os.environ["DEB_ARCH"]
ARCHIVES = os.environ["DEB_ARCHIVES"]
CACHE = os.environ.get("DEB_PKG_CACHE", os.path.join(ARCHIVES, "Packages.xz"))


def fetch(url, dest):
    if os.path.exists(dest) and os.path.getsize(dest) > 1000:
        return True
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "altare-user-env/2.0"})
        with urllib.request.urlopen(req, timeout=120) as r, open(dest, "wb") as f:
            f.write(r.read())
        return os.path.getsize(dest) > 1000
    except Exception as e:  # noqa: BLE001
        print("fetch 失败 %s: %s" % (url, e))
        return False


def parse_packages(data):
    pkgs = {}
    for block in data.split("\n\n"):
        d = {}
        key = None
        for line in block.splitlines():
            if line.startswith(" ") and key:
                d[key] += line
            elif ": " in line:
                key, _, val = line.partition(": ")
                d[key] = val
        if "Package" in d:
            pkgs[d["Package"]] = d
    return pkgs


def dep_names(field):
    out = []
    for group in (field or "").split(","):
        first = group.split("|")[0].strip()
        first = re.sub(r"\s*\(.*?\)", "", first).strip()
        first = first.split(":")[0].strip()
        if first:
            out.append(first)
    return out


def installed(pkg):
    try:
        r = subprocess.run(["dpkg-query", "-W", "-f=${db:Status-Abbrev}", pkg],
                           capture_output=True, text=True, timeout=10)
        return r.returncode == 0 and "ii" in r.stdout
    except Exception:  # noqa: BLE001
        return False


def extract_ar(deb_path, target):
    """没有 dpkg-deb 时的纯 Python 解压：ar 容器 + data.tar.*。"""
    with open(deb_path, "rb") as f:
        raw = f.read()
    assert raw[:8] == b"!<arch>\n", "不是 ar 包"
    pos, data_member = 8, None
    while pos < len(raw):
        header = raw[pos:pos + 60]
        if len(header) < 60:
            break
        size = int(header[48:58].decode().strip() or "0")
        name = header[0:16].decode().strip()
        body = raw[pos + 60:pos + 60 + size]
        if name.startswith("data.tar"):
            data_member = body
            break
        pos += 60 + size + (size % 2)
    if data_member is None:
        return False
    with tarfile.open(fileobj=io.BytesIO(data_member), mode="r:*") as tf:
        tf.extractall(target, filter="data")
    return True


def extract(deb_path, target):
    if subprocess.run(["which", "dpkg-deb"], capture_output=True).returncode == 0:
        r = subprocess.run(["dpkg-deb", "-x", deb_path, target],
                           capture_output=True, text=True, timeout=300)
        return r.returncode == 0
    try:
        return extract_ar(deb_path, target)
    except Exception as e:  # noqa: BLE001
        print("解压失败 %s: %s" % (deb_path, e))
        return False


def main():
    url = "%s/dists/%s/main/binary-%s/Packages.xz" % (MIRROR, CODENAME, ARCH)
    if not fetch(url, CACHE):
        print("软件源索引下载失败：%s" % url)
        return 1
    with lzma.open(CACHE, "rt", encoding="utf-8", errors="replace") as f:
        pkgs = parse_packages(f.read())
    print("软件源包数：%d" % len(pkgs))
    queue, closure, missing = list(WANT), [], []
    seen = set()
    while queue:
        pkg = queue.pop(0)
        if pkg in seen:
            continue
        seen.add(pkg)
        if pkg not in pkgs:
            if pkg + "t64" in pkgs:  # trixie / noble 的 t64 改名
                pkg = pkg + "t64"
            else:
                missing.append(pkg)
                continue
        closure.append(pkg)
        for dep in dep_names(pkgs[pkg].get("Depends", "")) + dep_names(pkgs[pkg].get("Pre-Depends", "")):
            if dep not in seen:
                queue.append(dep)
    print("闭包 %d 个包，找不到：%s" % (len(closure), ",".join(missing) or "无"))
    os.makedirs(ARCHIVES, exist_ok=True)
    ok_dl, ok_ex = 0, 0
    for pkg in closure:
        if installed(pkg):
            continue
        filename = pkgs[pkg]["Filename"]
        deb = os.path.join(ARCHIVES, os.path.basename(filename))
        if not fetch(MIRROR + "/" + filename, deb):
            print("下载失败：%s" % pkg)
            continue
        ok_dl += 1
        if extract(deb, TARGET):
            ok_ex += 1
        else:
            print("解压失败：%s" % pkg)
    print("下载 %d 个，解压 %d 个到 %s" % (ok_dl, ok_ex, TARGET))
    return 0 if ok_ex or not closure else 1


if __name__ == "__main__":
    sys.exit(main())
PYEOF

deb_install() { # deb_install <target-dir> <pkg...>
  local target="$1"; shift
  mkdir -p "$target"
  DEB_MIRROR="$DEB_MIRROR" DEB_CODENAME="$OS_CODENAME" DEB_ARCH="$DEB_ARCH" \
    DEB_ARCHIVES="$APT_DIR/archives" DEB_PKG_CACHE="$APT_DIR/Packages.xz" \
    "$PY" "$TMP_DIR/debget.py" "$target" "$@" 2>&1 | sed 's/^/[altare-user-env:deb] /'
}

make_wrapper() { # make_wrapper <dest> <real-binary> <ld-dirs>
  printf '%s\n' '#!/bin/sh' "export LD_LIBRARY_PATH=\"$3\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}\"" "exec \"$2\" \"\$@\"" > "$1"
  chmod +x "$1"
}

# ---------- 1. Playwright 驱动包 ----------
log "== 1. 装 Playwright Python 包"
if "$PY" -c "import playwright" 2>/dev/null; then
  log "Playwright 已装，跳过"
else
  "$PY" -m pip install --no-cache-dir --upgrade playwright "Pillow>=10.0" 2>&1 | tail -3
  "$PY" -c "import playwright; print('Playwright OK')" 2>&1 | tail -1
fi

# ---------- 2. 官方 Chrome：下载 .deb 解压到 $TG_CHROME_DIR ----------
log "== 2. 装官方 Chrome 到 $CHROME_DIR"
CHROME_BIN="$CHROME_DIR/opt/google/chrome/google-chrome"
chrome_runs() { [ -x "$CHROME_BIN" ] && "$CHROME_BIN" --version >/dev/null 2>&1; }
if chrome_runs; then
  log "Chrome 已装且能运行：$("$CHROME_BIN" --version 2>&1 | head -1)"
else
  if [ "$DEB_ARCH" = "arm64" ]; then
    DEB_URL="https://dl.google.com/linux/direct/google-chrome-stable_current_arm64.deb"
  else
    DEB_URL="https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb"
  fi
  DEB="$TMP_DIR/google-chrome-stable.deb"
  if download "$DEB_URL" "$DEB"; then
    log "Chrome .deb 下好：$(du -h "$DEB" | cut -f1)"
    mkdir -p "$CHROME_DIR"
    if have dpkg-deb; then
      dpkg-deb -x "$DEB" "$CHROME_DIR" 2>&1 | tail -2
    else
      DEB_ARCHIVES="$APT_DIR/archives" "$PY" -c "
import sys; sys.argv=['x', '$DEB', '$CHROME_DIR']
exec(open('$TMP_DIR/debget.py').read().split('def main()')[0])
print('解压：', extract_ar('$DEB', '$CHROME_DIR'))
" 2>&1 | tail -2
    fi
    rm -f "$DEB"
  else
    log "Chrome .deb 下载失败"
  fi
  if [ -x "$CHROME_BIN" ]; then
    log "Chrome 二进制已就位，测 --version：$("$CHROME_BIN" --version 2>&1 | head -1)"
  else
    log "Chrome 二进制仍不在 $CHROME_BIN"
  fi
fi

# ---------- 3. Chrome 依赖库：按 ldd 缺失列表（没有 ldd 就按已知清单）装到 $LIB_DIR ----------
log "== 3. 补 Chrome 依赖库到 $LIB_DIR"
CHROME_DEPS="libnss3 libnspr4 libatk1.0-0 libatk-bridge2.0-0 libatspi2.0-0 libcups2 libdrm2 libgbm1 libxkbcommon0 libxcomposite1 libxdamage1 libxfixes3 libxrandr2 libpango-1.0-0 libcairo2 libasound2 libx11-xcb1 libxcb1 libatomic1"
if ! chrome_runs; then
  NEED=""
  if have ldd && [ -x "$CHROME_BIN" ]; then
    # ldd 缺失的库名 -> 包名（t64 改名由 debget.py 兜底）
    for lib in $(ldd "$CHROME_BIN" 2>/dev/null | grep "not found" | awk '{print $1}'); do
      case "$lib" in
        libnss3.so*) P=libnss3;; libnspr4.so*) P=libnspr4;;
        libatk-1.0.so*) P=libatk1.0-0;; libatk-bridge-2.0.so*) P=libatk-bridge2.0-0;;
        libatspi.so*) P=libatspi2.0-0;; libcups.so*) P=libcups2;;
        libdrm.so*) P=libdrm2;; libgbm.so*) P=libgbm1;;
        libxkbcommon.so*) P=libxkbcommon0;; libXcomposite.so*) P=libxcomposite1;;
        libXdamage.so*) P=libxdamage1;; libXfixes.so*) P=libxfixes3;;
        libXrandr.so*) P=libxrandr2;; libpango-1.0.so*) P=libpango-1.0-0;;
        libcairo.so*) P=libcairo2;; libasound.so*) P=libasound2;;
        libX11-xcb.so*) P=libx11-xcb1;; libxcb.so*) P=libxcb1;;
        libatomic.so*) P=libatomic1;; libfontconfig.so*) P=libfontconfig1;;
        libfreetype.so*) P=libfreetype6;; libexpat.so*) P=libexpat1;;
        libglib-2.0.so*|libgobject-2.0.so*|libgio-2.0.so*) P=libglib2.0-0;;
        libpangoft2-1.0.so*) P=libpangoft2-1.0-0;; libpangocairo-1.0.so*) P=libpangocairo-1.0-0;;
        libX11.so*) P=libx11-6;; libXext.so*) P=libxext6;; libXi.so*) P=libxi6;;
        libXtst.so*) P=libxtst6;; libXrender.so*) P=libxrender1;;
        libXcursor.so*) P=libxcursor1;; libXss.so*) P=libxss1;;
        libxshmfence.so*) P=libxshmfence1;; libdbus-1.so*) P=libdbus-1-3;;
        libudev.so*) P=libudev1;; libwayland-client.so*) P=libwayland-client0;;
        libEGL.so*) P=libegl1;; libGLESv2.so*) P=libgles2;; libvulkan.so*) P=libvulkan1;;
        *) P="" ;;
      esac
      [ -n "$P" ] && NEED="$NEED $P"
    done
    log "ldd 缺：$(ldd "$CHROME_BIN" 2>/dev/null | grep -c 'not found') 个库 -> 包：$NEED"
  fi
  [ -z "$NEED" ] && NEED="$CHROME_DEPS"  # 没有 ldd 或映射不到：按已知清单全装
  # shellcheck disable=SC2086
  deb_install "$LIB_DIR" $NEED
  if chrome_runs; then
    log "Chrome 补库后能运行了：$("$CHROME_BIN" --version 2>&1 | head -1)"
  else
    log "Chrome 直接跑仍失败（缺库在 wrapper 里补，见下一步）：$("$CHROME_BIN" --version 2>&1 | head -1)"
  fi
fi
# Chrome wrapper：只给 Chrome 自己加库路径，不污染面板进程。
# 面板认 TG_CHROME_PATH（见环境变量），文件名须含 google-chrome。
make_wrapper "$BIN_DIR/google-chrome" "$CHROME_BIN" "$LIB_PATHS:$XVFB_ROOT/usr/lib/$LIB_TRIPLET"
log "Chrome wrapper：$BIN_DIR/google-chrome -> $("$BIN_DIR/google-chrome" --version 2>&1 | head -1)"

# ---------- 4. 中文字体：Noto Sans CJK SC + fontconfig（用户目录）----------
log "== 4. 装中文字体到 $FONT_DIR"
valid_font() { # valid_font <file>：OTF(OTTO)/TTF(00010000)/TTC(ttcf) 且 >1MB
  [ -s "$1" ] || return 1
  SZ="$(stat -c %s "$1" 2>/dev/null || stat -f %z "$1" 2>/dev/null || echo 0)"
  [ "$SZ" -gt 1000000 ] || return 1
  case "$(head -c 4 "$1" | od -An -tx1 | tr -d ' \n')" in
    4f54544f|00010000|74746366) return 0 ;;
    *) return 1 ;;
  esac
}
for W in Regular Bold; do
  F="NotoSansSC-$W.otf"
  if valid_font "$FONT_DIR/$F"; then log "$F 已存在（$(du -h "$FONT_DIR/$F" | cut -f1)）"; continue; fi
  rm -f "$FONT_DIR/$F" "$FONT_DIR/NotoSansCJKsc-$W.otf"  # 清掉 v1–v3 存的 404 假文件（旧名）
  URL1="https://raw.githubusercontent.com/notofonts/noto-cjk/main/Sans/SubsetOTF/SC/$F"
  URL2="https://github.com/notofonts/noto-cjk/raw/main/Sans/SubsetOTF/SC/$F"
  download "$URL1" "$FONT_DIR/$F" || download "$URL2" "$FONT_DIR/$F" || true
  if valid_font "$FONT_DIR/$F"; then log "$F 下好 $(du -h "$FONT_DIR/$F" | cut -f1)"; else log "$F 下载失败或不是字体文件"; rm -f "$FONT_DIR/$F"; fi
done
# fontconfig 本体 + 库（fc-list / fc-cache），解到 $LIB_DIR
deb_install "$LIB_DIR" fontconfig libfontconfig1
# 找真正可用的 fc-list/fc-cache：优先用户目录，其次系统路径。
# 注意不能直接用 PATH 查找：.venv/bin 里可能躺着上个版本建的 wrapper（指向
# 不存在的二进制），会遮住系统版。系统版不需要 wrapper，直接软链即可。
rm -f "$VENV_BIN/fc-list" "$VENV_BIN/fc-cache"
FC_LIST_REAL=""; FC_CACHE_REAL=""
[ -x "$LIB_DIR/usr/bin/fc-list" ] && FC_LIST_REAL="$LIB_DIR/usr/bin/fc-list"
[ -x "$LIB_DIR/usr/bin/fc-cache" ] && FC_CACHE_REAL="$LIB_DIR/usr/bin/fc-cache"
[ -z "$FC_LIST_REAL" ] && [ -x /usr/bin/fc-list ] && FC_LIST_REAL="/usr/bin/fc-list"
[ -z "$FC_CACHE_REAL" ] && [ -x /usr/bin/fc-cache ] && FC_CACHE_REAL="/usr/bin/fc-cache"
[ -z "$FC_LIST_REAL" ] && [ -x /usr/local/bin/fc-list ] && FC_LIST_REAL="/usr/local/bin/fc-list"
[ -z "$FC_CACHE_REAL" ] && [ -x /usr/local/bin/fc-cache ] && FC_CACHE_REAL="/usr/local/bin/fc-cache"
case "$FC_LIST_REAL" in
  "$LIB_DIR"/*) make_wrapper "$VENV_BIN/fc-list" "$FC_LIST_REAL" "$LIB_PATHS" ;;
  /*) ln -sf "$FC_LIST_REAL" "$VENV_BIN/fc-list" ;;
esac
case "$FC_CACHE_REAL" in
  "$LIB_DIR"/*) make_wrapper "$VENV_BIN/fc-cache" "$FC_CACHE_REAL" "$LIB_PATHS" ;;
  /*) ln -sf "$FC_CACHE_REAL" "$VENV_BIN/fc-cache" ;;
esac
log "fc-list 用：${FC_LIST_REAL:-无}；fc-cache 用：${FC_CACHE_REAL:-无}"
# 专属 fonts.conf：只认用户字体目录 + 系统字体目录（FONTCONFIG_FILE 指向它）
cat > "$TOOLS_DIR/fonts.conf" <<EOF
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "fonts.dtd">
<fontconfig>
  <dir>$FONT_DIR</dir>
  <dir>/usr/share/fonts</dir>
  <dir>/usr/local/share/fonts</dir>
  <cachedir>$HOME_DIR/.cache/fontconfig</cachedir>
</fontconfig>
EOF
export FONTCONFIG_FILE="$TOOLS_DIR/fonts.conf"
if [ -x "$VENV_BIN/fc-list" ]; then
  "$VENV_BIN/fc-cache" -f "$FONT_DIR" >/dev/null 2>&1
  log "中文字体（fc-list :lang=zh）：$("$VENV_BIN/fc-list" :lang=zh 2>/dev/null | wc -l) 个"
else
  log "fc-list 不可用（fontconfig 没装上），字体文件已放好但面板可能检测不到"
fi

# ---------- 5. Xvfb：闭包装到 $XVFB_ROOT，wrapper 进 .venv/bin ----------
log "== 5. 装 Xvfb 到 $XVFB_ROOT"
if [ -x "$XVFB_ROOT/usr/bin/Xvfb" ]; then
  log "Xvfb 已解压过，跳过下载"
else
  deb_install "$XVFB_ROOT" xvfb xserver-common xkb-data x11-xkb-utils libxfont2 libxkbfile1
fi
if [ -x "$XVFB_ROOT/usr/bin/Xvfb" ]; then
  # wrapper：给 Xvfb 自己加库路径，并把 xvfb-root/usr/bin 放进 PATH，
  # 这样 X server 才能找到 xkbcomp 编译键盘映射（否则报 Failed to activate virtual core keyboard）。
  cat > "$VENV_BIN/Xvfb" <<EOF
#!/bin/sh
export PATH="$XVFB_ROOT/usr/bin:\$PATH"
export LD_LIBRARY_PATH="$XVFB_ROOT/usr/lib/$LIB_TRIPLET:$LIB_PATHS\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
exec "$XVFB_ROOT/usr/bin/Xvfb" "\$@"
EOF
  chmod +x "$VENV_BIN/Xvfb"
  ln -sf "$VENV_BIN/Xvfb" "$BIN_DIR/Xvfb" 2>/dev/null || true
  log "Xvfb 已放到 $VENV_BIN/Xvfb（PATH 内：$(command -v Xvfb || echo 未找到)）"
  # X server 写死了 /usr/bin/xkbcomp（编译进二进制的 XKB_BIN_DIR，PATH 加了也没用；
  # v3 日志为证："sh: 1: /usr/bin/xkbcomp: not found"）。本地核对过 bookworm 版
  # Xvfb 二进制：全文件只有一个 "/usr/bin" 出现，就在 XKB 默认目录表里
  # （旁边是 /usr/share/X11/xkb）。把它等长替换成 /tmp/x，再把 xkbcomp 拷过去。
  if [ -x "$XVFB_ROOT/usr/bin/Xvfb" ]; then
    mkdir -p /tmp/x
    cp -f "$XVFB_ROOT/usr/bin/xkbcomp" /tmp/x/xkbcomp 2>/dev/null && chmod +x /tmp/x/xkbcomp
    "$PY" - "$XVFB_ROOT/usr/bin/Xvfb" <<'PYEOF' 2>&1 | sed 's/^/[altare-user-env:xkb] /'
import sys
path = sys.argv[1]
data = open(path, 'rb').read()
if b'/tmp/x\x00' in data and data.count(b'/usr/bin\x00') == 0:
    print('已打过补丁，跳过')
elif data.count(b'/usr/bin\x00') != 1:
    print('警告：/usr/bin 出现 %d 次（期望 1 次），不打补丁' % data.count(b'/usr/bin\x00'))
else:
    open(path, 'wb').write(data.replace(b'/usr/bin\x00', b'/tmp/x\x00\x00\x00', 1))
    print('已把 Xvfb 里的 /usr/bin 改成 /tmp/x')
PYEOF
    if [ -x /tmp/x/xkbcomp ]; then
      log "xkbcomp 已放到 /tmp/x/xkbcomp：$(LD_LIBRARY_PATH="$XVFB_ROOT/usr/lib/$LIB_TRIPLET:$LIB_PATHS" /tmp/x/xkbcomp 2>&1 | head -1 | cut -c1-80)"
    else
      log "xkbcomp 没放到 /tmp/x（$XVFB_ROOT/usr/bin/xkbcomp 不在？）"
    fi
  fi
  # 冒烟测试：起一个 Xvfb 看看能不能活 3 秒（键盘数据缺失会在这里暴露）
  XKB_ARGS=""
  [ -d "$XVFB_ROOT/usr/share/X11/xkb" ] && XKB_ARGS="-xkbdir $XVFB_ROOT/usr/share/X11/xkb"
  # shellcheck disable=SC2086
  timeout 6 "$VENV_BIN/Xvfb" :99 -screen 0 800x600x24 -nolisten tcp $XKB_ARGS >/tmp/xvfb-smoke.log 2>&1 &
  SMOKE_PID=$!
  sleep 3
  if kill -0 $SMOKE_PID 2>/dev/null; then log "Xvfb 冒烟测试：能启动"; kill $SMOKE_PID 2>/dev/null; else log "Xvfb 冒烟测试：启动失败：$(tail -6 /tmp/xvfb-smoke.log 2>/dev/null | tr '\n' ' ')"; fi
  wait 2>/dev/null || true
else
  log "Xvfb 二进制没解出来"
fi

# ---------- 6. 汇总 ----------
log "== 汇总"
log "Playwright：$("$PY" -c "import playwright; print('OK')" 2>&1 | tail -1)"
log "Chrome（wrapper）：$("$BIN_DIR/google-chrome" --version 2>&1 | head -1)"
log "Xvfb：$(command -v Xvfb || echo 未在 PATH)"
log "中文字体文件：$(ls "$FONT_DIR" 2>/dev/null | wc -l) 个；fc-list：$([ -x "$VENV_BIN/fc-list" ] && "$VENV_BIN/fc-list" :lang=zh 2>/dev/null | wc -l || echo 0) 个"
log "完成。面板 CF 环境页是最终验收。"
