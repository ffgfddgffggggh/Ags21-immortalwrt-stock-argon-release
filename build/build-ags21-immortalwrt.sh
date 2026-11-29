#!/usr/bin/env bash
# ============================================================================
#  AGS21 自编 ImmortalWrt 固件（原版 + Argon / stock-argon）—— 在 Linux 里跑
#
#  目标源码：https://github.com/immortalwrt/immortalwrt.git ，钉在 v25.12.2。
#  设备支持只来自本仓库的 mt7981b-aigo-ags21.dts 和三处板级补丁
#  （filogic.mk、02_network、platform.sh），其余一律是官方 ImmortalWrt
#  原版默认，再加两处：LuCI 默认主题 Argon（bootstrap 留作备用）
#  和简体中文界面。无线默认关，不装 UPnP / WireGuard / qrencode /
#  ddns-go / homeproxy / sing-box / OpenClash。要什么，刷完自己 apk add。
#
#  用法（必须在 Linux 原生文件系统里编译，不能放 /mnt/c）：
#      B=<本仓库的 build 目录>
#      bash $B/build-ags21-immortalwrt.sh --stage=sync   # 只拉源码 + 打补丁
#      bash $B/build-ags21-immortalwrt.sh --stage=dtb    # 再验设备树能否编过
#      bash $B/build-ags21-immortalwrt.sh                # 默认 --stage=all，出完整固件
#
#  stage=sync : 拉源码 + 装 feeds + 打补丁（用来确认补丁能干净应用）
#  stage=dtb  : 再跑 target/linux/prepare + 主机 dtc 验 DTS（不编内核）
#  stage=all  : 完整编出 ...-aigo_ags21-squashfs-sysupgrade.itb
#
#  脚本幂等：重复跑不会重复追加内容；补丁锚点对不上会明确报错而不是乱改。
# ============================================================================
set -euo pipefail

VERSION="v25.12.2"
REPO="https://github.com/immortalwrt/immortalwrt.git"
WORKDIR="${AGS21_WORKDIR:-$HOME/immortalwrt-ags21-stock-argon}"
STAGE="all"

for a in "$@"; do
	case "$a" in
		--stage=*)   STAGE="${a#--stage=}" ;;
		--workdir=*) WORKDIR="${a#--workdir=}" ;;
		-h|--help)   sed -n '2,20p' "$0"; exit 0 ;;
		*) echo "未知参数：$a"; exit 2 ;;
	esac
done

HERE="$(cd "$(dirname "$0")" && pwd)"
DTS_SRC="$HERE/../mt7981b-aigo-ags21.dts"
MK_ADD="$HERE/filogic.mk.add"

log()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m[x] %s\033[0m\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- 0. 环境体检
log "环境体检"
[ -f "$DTS_SRC" ] || die "找不到 $DTS_SRC"
[ -f "$MK_ADD" ]  || die "找不到 $MK_ADD"

case "$WORKDIR" in
	/mnt/*) die "WORKDIR 在 /mnt 下（$WORKDIR）。OpenWrt/ImmortalWrt 必须编在 Linux 原生文件系统里，
     否则大小写敏感、符号链接、9p 性能都会出问题。换路径，例如 \$HOME/immortalwrt-ags21-stock-argon。" ;;
esac
[ "$(uname -s)" = "Linux" ] || die "要在 Linux 里跑，当前是 $(uname -s)"

echo "  内核     : $(uname -r)"
echo "  发行版   : $( (. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME") || echo 未知)"
echo "  工作目录 : $WORKDIR"
echo "  CPU 核数 : $(nproc)"
echo "  可用空间 : $(df -h "$HOME" | awk 'NR==2{print $4}')（完整编译约需 20-25 GB）"
echo "  内存     : $(awk '/MemTotal/{printf "%.1f GB\n",$2/1048576}' /proc/meminfo)"

# ---------------------------------------------------------------- 1. 依赖
log "检查构建依赖"
MISSING=""
for c in gcc g++ make perl python3 git rsync unzip gawk gettext file wget; do
	command -v "$c" >/dev/null 2>&1 || MISSING="$MISSING $c"
done
if [ -n "$MISSING" ]; then
	warn "缺少：$MISSING —— 用 apt 安装"
	sudo apt-get update
	sudo apt-get install -y build-essential clang flex bison g++ gawk \
		gcc-multilib g++-multilib gettext git libncurses-dev libssl-dev \
		python3-distutils python3-setuptools rsync swig unzip zlib1g-dev \
		file wget
else
	echo "  依赖齐全"
fi

# ---------------------------------------------------------------- 2. 拉源码
log "准备源码树 ImmortalWrt $VERSION"
if [ -d "$WORKDIR/.git" ]; then
	echo "  已存在，跳过 clone：$WORKDIR"
else
	# 目录已存在但没有 .git：通常是工作流先恢复了 dl 缓存
	# （只建了 $WORKDIR/dl，没有源码树）。git clone 要求目标目录
	# 为空，直接克隆会报 "already exists and is not an empty
	# directory"（run #2 就是这么失败的）。先把 dl 缓存搬走，
	# 克隆完再搬回来；其他内容一律删掉重拉。
	# dl 不在 git 里（.gitignore），新克隆出来的树本来就没有 dl/，
	# 所以搬回来不会冲突。
	if [ -e "$WORKDIR" ]; then
		if [ -d "$WORKDIR/dl" ]; then
			mv "$WORKDIR/dl" "${WORKDIR}.dl-tmp"
		fi
		rm -rf "$WORKDIR"
		git clone --depth=1 --single-branch -b "$VERSION" \
			"$REPO" "$WORKDIR"
		if [ -d "${WORKDIR}.dl-tmp" ]; then
			mv "${WORKDIR}.dl-tmp" "$WORKDIR/dl"
		fi
	else
		git clone --depth=1 --single-branch -b "$VERSION" \
			"$REPO" "$WORKDIR"
	fi
fi
cd "$WORKDIR"
[ -f target/linux/mediatek/image/filogic.mk ] || die "源码树不完整，缺 filogic.mk"
# 确认拉到的是 ImmortalWrt 而不是官方 OpenWrt（feeds.conf.default 里
# packages/luci 必须指向 immortalwrt 自己的仓库，否则后面选包会缺东西）
grep -q "github.com/immortalwrt/packages.git" feeds.conf.default \
	|| die "feeds.conf.default 里没有 immortalwrt/packages —— 源码树不对"

# ---------------------------------------------------------------- 2.5 装 feeds
# ImmortalWrt 的 feeds.conf.default：
#   packages -> immortalwrt/packages.git;openwrt-25.12
#   luci     -> immortalwrt/luci.git;openwrt-25.12
#   routing / telephony / video -> openwrt 官方同名仓库;openwrt-25.12
log "准备 feeds（packages / luci / routing …）"
if [ ! -d feeds/luci ]; then
	./scripts/feeds update -a
	./scripts/feeds install -a
else
	echo "  已存在，跳过：$WORKDIR/feeds/luci"
fi

# ---------------------------------------------------------------- 3. 放 DTS
log "安装设备树"
cp -v "$DTS_SRC" target/linux/mediatek/dts/mt7981b-aigo-ags21.dts

# ------------------------------------------------- 3.5 放 LuCI 默认主题脚本
# 目标：刷完机打开 LuCI，默认就是 Argon 主题（而不是 bootstrap）。
# 机制：放进 target 覆盖层的 /etc/uci-defaults/，首启执行一次后自删。
# 脚本本身只在当前主题还是出厂默认（bootstrap / 未设置）时才改，
# 手动换过的主题不会被它改回去。
log "安装 uci-defaults 默认主题脚本（LuCI 默认用 Argon）"
UCI_DEST="target/linux/mediatek/filogic/base-files/etc/uci-defaults"
mkdir -p "$UCI_DEST"
AG_SRC="$HERE/99-ags21-argon-default"
[ -f "$AG_SRC" ] || die "找不到 $AG_SRC"
install -m 0755 "$AG_SRC" "$UCI_DEST/99-ags21-argon-default"
echo "  $(ls -l "$UCI_DEST/99-ags21-argon-default" | awk '{print $1, $NF}')"

# ---------------------------------------------------------------- 4. 打补丁
log "打补丁（幂等 + 锚点校验）"
python3 - "$WORKDIR" "$MK_ADD" <<'PYEOF'
import pathlib, sys

root   = pathlib.Path(sys.argv[1])
mk_add = pathlib.Path(sys.argv[2]).read_text(encoding='utf-8')

def apply(path, fn, desc):
    p = root / path
    if not p.exists():
        raise SystemExit('  [失败] 缺文件 %s' % path)
    src = p.read_text(encoding='utf-8')
    new, changed = fn(src)
    if changed:
        p.write_text(new, encoding='utf-8')
        print('  [改动] %-58s %s' % (path, desc))
    else:
        print('  [跳过] %-58s %s' % (path, desc + '（已打过）'))

# --- 4.1 filogic.mk：追加 Device/aigo_ags21 --------------------------------
# ImmortalWrt 的 filogic.mk 里同样有 define Device/cmcc_rax3000m_common，
# 结构与官方版一致（DEVICE_DTS_DIR、--pad 4096、LOADADDR、KERNEL、
# IMAGES、IMAGE_SIZE、emmc-gpt.bin），所以这份设备定义不用改。
def patch_filogic(src):
    if 'aigo_ags21' in src:
        return src, False
    if not src.endswith('\n'):
        src += '\n'
    return src + '\n' + mk_add, True

apply('target/linux/mediatek/image/filogic.mk', patch_filogic,
      '新增 Device/aigo_ags21')

# --- 4.2 02_network：单独给 aigo,ags21 加分支 ------------------------------
# 锚点在 ImmortalWrt openwrt-25.12 分支上核对过，一字不差：
#   mediatek_setup_interfaces() { local board="$1" <空行> case $board in
# 分支内容必须与 dts 里声明的 label 严格一致：
#   WAN = eth1（gmac1 + SoC 内置 PHY），LAN = 面板 LAN1/LAN2 = MT7531 PHY1/PHY2
#   = dts 里 label 的 lan1/lan2（名字对齐面板丝印，不是「PHY 号 + 1」）。
BOARD_CASE = ('mediatek_setup_interfaces()\n'
              '{\n'
              '\tlocal board="$1"\n'
              '\n'
              '\tcase $board in\n')

AIGO_BLOCK = (
    '\taigo,ags21)\n'
    '\t\t# AGS21：1 WAN + 2 LAN（实测定稿，别照抄 cmcc 的 3 LAN）\n'
    '\t\t#   WAN = eth1（gmac1 + SoC 内置 GbE PHY，mdio 地址 0）\n'
    '\t\t#   LAN = 面板 LAN1/LAN2 = MT7531 PHY1/PHY2 -> dts 里 label 是 lan1 / lan2\n'
    '\t\t#（端口名对齐面板丝印，与上游 rax3000m 的做法相同：名字不是 PHY 号 + 1）\n'
    '\t\t# 必须与 target/linux/mediatek/dts/mt7981b-aigo-ags21.dts 严格一致！\n'
    '\t\tucidef_set_interfaces_lan_wan "lan1 lan2" eth1\n'
    '\t\t;;\n'
)

def patch_02network(src):
    # 幂等 + 可升级：若已有 aigo 分支，整块换成当前版本。
    i = src.find('\taigo,ags21)\n')
    if i != -1:
        j = src.find('\t\t;;\n', i)
        if j == -1:
            raise SystemExit(
                '  [失败] 02_network 里 aigo,ags21 分支找不到结束标记（两个制表符 + ;;），请人工确认。')
        j += len('\t\t;;\n')
        if src[i:j] == AIGO_BLOCK:
            return src, False
        return src[:i] + AIGO_BLOCK + src[j:], True

    n = src.count(BOARD_CASE)
    if n != 1:
        raise SystemExit(
            '  [失败] 02_network 里锚点（mediatek_setup_interfaces + case）出现 %d 次，预期 1 次。\n'
            '         上游文本可能变了，请人工确认后再跑。' % n)
    return src.replace(BOARD_CASE, BOARD_CASE + AIGO_BLOCK, 1), True

apply('target/linux/mediatek/filogic/base-files/etc/board.d/02_network',
      patch_02network, '新增 aigo,ags21 网口分支')

# --- 4.3 platform.sh：并进 cmcc,rax3000m 的 3 条 case 列表 -------------------
# 这三处都是纯 case 列表（同样的处理动作），所以并进去是正确的：
#   platform_do_upgrade    -> fit_do_upgrade    （eMMC 上的 FIT 升级）
#   platform_check_image   -> fit_check_image
#   platform_copy_config   -> emmc_copy_config  （保留配置）
# ImmortalWrt openwrt-25.12 分支上核对过：锚点恰好出现 3 次。
ANCHOR = '\tcmcc,rax3000m|\\\n'
INSERT = '\taigo,ags21|\\\n'

def patch_platform(src):
    if 'aigo,ags21|' in src:
        return src, False
    n = src.count(ANCHOR)
    if n != 3:
        raise SystemExit(
            '  [失败] platform.sh 里锚点 %r 出现 %d 次，预期 3 次。\n'
            '         上游文本可能变了，请人工确认后再跑。' % (ANCHOR.strip(), n))
    return src.replace(ANCHOR, INSERT + ANCHOR), True

apply('target/linux/mediatek/filogic/base-files/lib/upgrade/platform.sh',
      patch_platform, 'fit_do_upgrade / fit_check_image / emmc_copy_config')

# --- 4.4 没有 10_system.js 注入 --------------------------------------------
# 官方 LuCI 没有「温度」「CPU 使用率」这两行，要显示得往 feeds/luci 的
# 10_system.js 里注入一段 JS。ImmortalWrt 的 luci-mod-status 自带这两行
# （getTempInfo / getCPUUsage 两个 rpc，数据来自 autocore 的
# /sbin/tempinfo、/sbin/cpuinfo），所以本版**不打这个补丁**，
# 也不装任何本地包。只要 .config 里选上 autocore，
# 首页就有温度和 CPU 使用率。
print()
print('  补丁后确认：')
PYEOF

grep -n "^define Device/aigo_ags21\|^TARGET_DEVICES += aigo" target/linux/mediatek/image/filogic.mk
grep -n "aigo,ags21" target/linux/mediatek/filogic/base-files/etc/board.d/02_network
echo "  platform.sh 命中 aigo,ags21 次数：$(grep -c 'aigo,ags21|' target/linux/mediatek/filogic/base-files/lib/upgrade/platform.sh)"

# DTS 里引用的所有 label，确认它们在整棵 dts 里都有定义（廉价的自检）
python3 - "$WORKDIR" <<'PYEOF'
import pathlib, re, sys
root = pathlib.Path(sys.argv[1])
dts = (root / 'target/linux/mediatek/dts/mt7981b-aigo-ags21.dts').read_text(encoding='utf-8')
# 我们只能校验本文件内部的自洽性；mt7981b.dtsi 里的定义要等编 dtb 才知道
defined = set(re.findall(r'^\s*([a-z_][a-z0-9_]*):\s', dts, re.M))
used = set(re.findall(r'<&([a-z_][a-z0-9_]*)', dts))
missing = sorted(used - defined)
print('  本文件内定义的 label：%s' % (', '.join(sorted(defined)) or '无'))
print('  <&...> 引用但本文件没定义（应由内核 mt7981b.dtsi + 补丁 117 提供，编 dtb 时才能验）：')
print('    %s' % (', '.join(missing) or '无'))
PYEOF

# 网口名一致性自检：02_network 写进 br-lan 的口，必须在 dts 里有同名 label。
# 不一致的后果不是「少个口」这么轻 —— br-lan 会去桥不存在的接口，桥起不来，
# 设备直接失去网络，只能靠串口救。这是本项目最致命的坑，所以每次编都强制校验。
python3 - "$WORKDIR" <<'PYEOF'
import pathlib, re, sys
root = pathlib.Path(sys.argv[1])
dts = (root / 'target/linux/mediatek/dts/mt7981b-aigo-ags21.dts').read_text(encoding='utf-8')
net = (root / 'target/linux/mediatek/filogic/base-files/etc/board.d/02_network').read_text(encoding='utf-8')

labels = set(re.findall(r'label\s*=\s*"(lan\d+)"', dts))

blk = re.search(r'\taigo,ags21\)\n(.*?)\t\t;;\n', net, re.S)
if not blk:
    raise SystemExit('  [失败] 02_network 里找不到 aigo,ags21 分支')
m = re.search(r'ucidef_set_interfaces_lan_wan\s+"([^"]*)"\s+"?([^"\s]+)"?', blk.group(1))
if not m:
    raise SystemExit('  [失败] aigo 分支里没有 ucidef_set_interfaces_lan_wan')

lan = m.group(1).split()
wan = m.group(2)
bad = [p for p in lan if p not in labels]
print('  02_network: LAN = %s    WAN = %s' % (' '.join(lan), wan))
print('  dts 里的 LAN label: %s' % (', '.join(sorted(labels)) or '无'))
if bad:
    raise SystemExit('  [失败] 这些 LAN 口在 dts 里没有对应 label：%s\n'
                     '         dts 里只有：%s' % (' '.join(bad), ', '.join(sorted(labels))))
if sorted(lan) != sorted(labels):
    raise SystemExit('  [失败] 02_network 的 LAN 列表 %s 与 dts 的 LAN label %s 不一致'
                     % (lan, sorted(labels)))
if wan in labels:
    raise SystemExit('  [失败] WAN 设备 %r 与某个 LAN label 重名' % wan)
print('  [OK] 02_network 与 dts 的网口名一致（LAN %s / WAN %s）' % (' '.join(lan), wan))
PYEOF

if [ "$STAGE" = "sync" ]; then
	log "stage=sync 完成（拉源码 + 打补丁）"
	exit 0
fi

# ---------------------------------------------------------------- 5. 配置
log "生成 .config（aigo_ags21 + LuCI）"
# 必选配置清单：缺哪行补哪行，已存在的不动。
REQUIRED_CONF=(
	'CONFIG_TARGET_mediatek=y'
	'CONFIG_TARGET_mediatek_filogic=y'
	'CONFIG_TARGET_mediatek_filogic_DEVICE_aigo_ags21=y'
	# ---- LuCI 网页界面 ----
	'CONFIG_PACKAGE_luci=y'
	'CONFIG_PACKAGE_luci-ssl=y'
	# ---- 设备上的 apk 仓库列表 ----
	'CONFIG_PER_FEED_REPO=y'
	'CONFIG_FEED_packages=y'
	'CONFIG_FEED_luci=y'
	'CONFIG_FEED_routing=y'
	'CONFIG_FEED_telephony=y'
	'CONFIG_FEED_video=y'
	# ---- 官方 kmod 能装：源里有货（BUILDBOT）+ 内核对得上（vermagic） ----
	# 两件事缺一不可（2026-11-29 实测）：
	# ① CONFIG_BUILDBOT=y：构建系统才会在 distfeeds.list 里生成 kmods
	#    仓库那一行，apk 才找得到 kmod-* 包。
	# ② 内核 vermagic 必须和官方 release 一致（v25.12.2 是 b5b7729...）。
	#    vermagic 是内核配置的哈希；官方配置里有 CONFIG_ALL_KMODS=y 和
	#    整组 CONFIG_KERNEL_* 开关，自选 seed 少一项哈希就变，官方 kmod
	#    全部拒装。本版 seed 以官方 config.buildinfo 为底就是为了这个。
	#    这里钉住 ALL_KMODS 和 BTF 一项作代表；编译后还会回读 .vermagic
	#    做最终核对（见第 6.5 节）。
	'CONFIG_BUILDBOT=y'
	'CONFIG_ALL_KMODS=y'
	'CONFIG_KERNEL_DEBUG_INFO_BTF=y'
	# ---- autocore：首页温度 / CPU 使用率的数据来源 ----
	# ImmortalWrt 的 luci-mod-status 自带这两行，数据来自 autocore 的
	# /sbin/tempinfo、/sbin/cpuinfo。没有 autocore，这两行会显示 '?'。
	'CONFIG_PACKAGE_autocore=y'
	# ---- LuCI 默认主题：Argon（bootstrap 留作备用） ----
	# 默认主题的切换由 build/99-ags21-argon-default 在首启执行
	# （uci set luci.main.mediaurlbase=/luci-static/argon）。
	'CONFIG_PACKAGE_luci-theme-argon=y'
	'CONFIG_PACKAGE_luci-app-argon-config=y'
	'CONFIG_PACKAGE_luci-theme-bootstrap=y'
	# ---- 中文界面 ----
	# 必须写 CONFIG_LUCI_LANG_zh_Hans=y（只写
	# CONFIG_PACKAGE_luci-i18n-base-zh-cn=y 会被 make defconfig 静默丢掉，
	# 原因见 ci/config.seed 里的注释）。
	'CONFIG_LUCI_LANG_zh_Hans=y'
	# ---- firewall4：默认防火墙 ----
	'CONFIG_PACKAGE_firewall4=y'
	# ddns-go / homeproxy / sing-box / OpenClash：本版不装。
	# UPnP / WireGuard / qrencode：本版不装。
)
for _line in "${REQUIRED_CONF[@]}"; do
	if grep -qxF "$_line" .config 2>/dev/null; then
		continue
	fi
	echo "  [补配置] $_line"
	printf '%s\n' "$_line" >> .config
done
unset _line

make defconfig

# 回读校验：make defconfig 会把它**不认识**的符号静默丢弃 ——
# 上游改名 / 包被移除 / 依赖不满足都会让上面「补配置」那一步白做，
# 而编译照样成功、日志照样漂亮，只有刷完机发现少功能才知道。
# 所以这里逐行回读，缺一条就退出，把问题挡在编译之前而不是刷机之后。
_missing=()
for _line in "${REQUIRED_CONF[@]}"; do
	grep -qxF "$_line" .config || _missing+=("$_line")
done
if [ "${#_missing[@]}" -gt 0 ]; then
	warn "以下必选配置在 make defconfig 之后消失了（符号不存在或依赖不满足）："
	printf '     %s\n' "${_missing[@]}" >&2
	die "有 ${#_missing[@]} 项必选配置没进 .config，固件会缺功能"
fi
echo "  [OK] 必选配置回读通过：${#REQUIRED_CONF[@]} 项都在 .config 里"
unset _line _missing

echo "  最终配置："
grep -E 'CONFIG_TARGET_mediatek_filogic_DEVICE_aigo_ags21|CONFIG_TARGET_ROOTFS_PARTSIZE|^CONFIG_PACKAGE_luci|^CONFIG_LUCI_LANG_|^CONFIG_PACKAGE_luci-theme-argon' .config || true

if [ "$STAGE" = "dtb" ]; then
	log "stage=dtb：只验设备树（主机 cpp + dtc，几秒出结果，不编内核）"
	DTC="$(command -v dtc 2>/dev/null || true)"
	if [ -x "$WORKDIR/staging_dir/host/bin/dtc" ]; then
		DTC="$WORKDIR/staging_dir/host/bin/dtc"
	fi
	if [ -z "$DTC" ]; then
		die "找不到 dtc。Ubuntu 上：sudo apt install device-tree-compiler"
	fi
	echo "  dtc      : $DTC"

	KDIR="$(ls -d "$WORKDIR"/build_dir/target-*/linux-mediatek_filogic/linux-* 2>/dev/null | head -1 || true)"
	if [ -z "$KDIR" ]; then
		warn "还没有内核树，先跑一次 prepare（几分钟）"
		make -j"$(nproc)" target/linux/prepare 2>&1 | tail -3
		KDIR="$(ls -d "$WORKDIR"/build_dir/target-*/linux-mediatek_filogic/linux-* 2>/dev/null | head -1 || true)"
	fi
	[ -n "$KDIR" ] || die "prepare 之后仍找不到内核树"
	echo "  内核树   : $(basename "$KDIR")"

	cp -f "$WORKDIR/target/linux/mediatek/dts/mt7981b-aigo-ags21.dts" \
	      "$KDIR/arch/arm64/boot/dts/mediatek/"

	PRE=/tmp/ags21.pre.dts
	OUT=/tmp/ags21-check.dtb
	DLOG=/tmp/ags21-dtc.log

	( cd "$KDIR" && cpp -nostdinc \
		-I scripts/dtc/include-prefixes \
		-I arch/arm64/boot/dts \
		-I arch/arm64/boot/dts/mediatek \
		-I include \
		-undef -D__DTS__ -x assembler-with-cpp \
		arch/arm64/boot/dts/mediatek/mt7981b-aigo-ags21.dts -o "$PRE" )
	echo "  预处理   : $(wc -l < "$PRE") 行"

	rm -f "$OUT"
	"$DTC" -I dts -O dtb -o "$OUT" "$PRE" 2>"$DLOG" || true

	# mt7981b.dtsi 是内核自带的，它的既有告警与我们无关，单独滤掉
	if grep -v 'mt7981b\.dtsi' "$DLOG" | grep -q .; then
		warn "与我们 dts 相关的告警："
		grep -v 'mt7981b\.dtsi' "$DLOG" | head -20
	else
		echo "  告警     : 无（mt7981b.dtsi 自带的告警已忽略）"
	fi

	if [ ! -f "$OUT" ]; then
		warn "dtb 没生成，dtc 完整输出："
		cat "$DLOG"
		exit 1
	fi
	echo
	echo "  ✓ 设备树编译通过：$(wc -c < "$OUT") 字节"

	$DTC -I dtb -O dts "$OUT" > /tmp/ags21-check.dts 2>/dev/null || true
	echo
	echo "  回读核对："
	printf '    %-34s %s\n' "model = \"AIGO AGS21\"" "$(grep -c 'AIGO AGS21' /tmp/ags21-check.dts)"
	printf '    %-34s %s\n' 'compatible aigo,ags21' "$(grep -c 'aigo,ags21' /tmp/ags21-check.dts)"
	printf '    %-34s %s\n' 'memory@40000000 (1GB)' "$(grep -c 'memory@40000000' /tmp/ags21-check.dts)"
	printf '    %-34s %s\n' 'gpio-leds / gpio-keys' "$(grep -c 'gpio-leds\|gpio-keys' /tmp/ags21-check.dts)"
	printf '    %-34s %s\n' 'switch port lan label' "$(grep -c 'label = "lan' /tmp/ags21-check.dts)"
	printf '    %-34s %s\n' 'eMMC partname (factory/production)' "$(grep -c 'partname = ' /tmp/ags21-check.dts)"
	printf '    %-34s %s\n' 'rootdisk' "$(grep -c 'rootdisk' /tmp/ags21-check.dts)"
	echo
	echo "  反编译结果已保存：/tmp/ags21-check.dts"
	exit 0
fi

# ---------------------------------------------------------------- 6. 编译
log "开工编译（第一次要下工具链和源码包，1-3 小时不等）"
START=$(date +%s)
# 用 world，不要手搓步骤。
# 两个坑（实测踩过的）：
#   ① 顺序不能省。target/install 会去生成 root.squashfs，而
#      build_dir/target-*/root-mediatek 这个目录是 package/install 填出来的。
#   ② 不传 PROFILE=：.config 里已经用 DEVICE_ 语法精确选了 aigo_ags21，
#      再传 PROFILE 会触发一次 defconfig 重写，反而可能把设备选择冲掉。
make -j"$(nproc)" world
echo "  耗时 $(( ($(date +%s) - START) / 60 )) 分钟"

# ---------------------------------------------------------------- 6.5 vermagic 核对
# 官方源里的 kmod 只认官方 release 的 vermagic（随版本变，v25.12.2 的
# mediatek/filogic 是 b5b7729ffbba3ecdd83f339de8fadfb8）。本机内核的
# vermagic 在内核 configure 阶段写进 build_dir/.../linux-*/.vermagic。
# 对不上 = 刷完机官方 kmod 全部装不上（OpenClash 在 run #1 固件上就栽
# 在这上面，2026-11-29 实测）。宁可在这里让构建失败，也别刷完才发现。
EXPECTED_VERMAGIC="b5b7729ffbba3ecdd83f339de8fadfb8"
VERMAGIC_FILE=$(find build_dir -name .vermagic -path '*linux-mediatek_filogic*' 2>/dev/null | head -1 || true)
[ -n "$VERMAGIC_FILE" ] || die "找不到 .vermagic，无法核对内核 vermagic"
ACTUAL_VERMAGIC=$(cat "$VERMAGIC_FILE")
[ "$ACTUAL_VERMAGIC" = "$EXPECTED_VERMAGIC" ] || die "内核 vermagic 对不上：本机 $ACTUAL_VERMAGIC，官方 $EXPECTED_VERMAGIC。刷完机官方 kmod 会全部装不上。检查 ci/config.seed 里的官方配置块是否完整（CONFIG_ALL_KMODS / CONFIG_KERNEL_* 不能缺行）"
echo "  [OK] 内核 vermagic 与官方一致：$ACTUAL_VERMAGIC"

# ---------------------------------------------------------------- 7. 结果
log "产物"
ITB=$(ls -1 bin/targets/mediatek/filogic/*aigo_ags21*sysupgrade.itb 2>/dev/null | head -1 || true)
if [ -z "$ITB" ]; then
	warn "没找到 sysupgrade.itb，bin/targets/mediatek/filogic/ 内容："
	ls -l bin/targets/mediatek/filogic/ | head -30
	exit 1
fi
ls -l "$ITB"
echo
sha256sum "$ITB"
echo
python3 "$HERE/fit_configs.py" "$ITB"
