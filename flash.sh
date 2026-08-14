#!/bin/bash
#
# flash.sh —— 打包 update.img，并可选地烧录到板子
#
# 打包逻辑复用同目录的 mk-updateimg.sh，产物为 rockdev/update.img。
# 烧录使用 Rockchip upgrade_tool 的 uf 命令（整包升级）。
#
# 用法：
#   ./flash.sh         先打包，再烧录 1 次
#   ./flash.sh pack    只打包，不烧录（等价于 ./mk-updateimg.sh）
#

set -e

SDK_DIR="$(cd "$(dirname "$(realpath "$0")")" && pwd)"
PACK_SCRIPT="$SDK_DIR/mk-updateimg.sh"
FIRMWARE_DIR="$SDK_DIR/rockdev"
TARGET="$FIRMWARE_DIR/update.img"
UPGRADE_TOOL="$SDK_DIR/rk-tools/linux/Linux_Upgrade_Tool/Linux_Upgrade_Tool/upgrade_tool"

die()
{
	echo "Error: $*" >&2
	exit 1
}

usage()
{
	cat << EOF
Usage: $0 [pack]

  (no args)  Pack rockdev/update.img, then flash once
  pack       Pack only, do not flash
EOF
}

need_file()
{
	local f="$1"
	local msg="$2"

	if [ -L "$f" ]; then
		[ -e "$f" ] || die "${msg:-$f is a broken symlink -> $(readlink "$f")}"
		[ -r "$f" ] || die "${msg:-$f is not readable}"
	else
		[ -r "$f" ] || die "${msg:-$f is missing}"
	fi
}

pack_firmware()
{
	need_file "$PACK_SCRIPT" "$PACK_SCRIPT is missing"
	"$PACK_SCRIPT"
}

flash_firmware()
{
	need_file "$UPGRADE_TOOL" \
		"$UPGRADE_TOOL is missing (unpack rk-tools / Linux_Upgrade_Tool first)"
	[ -x "$UPGRADE_TOOL" ] || die "$UPGRADE_TOOL is not executable"
	need_file "$TARGET" "$TARGET is missing, pack firmware first"

	echo "=========================================="
	echo "  Flash: $TARGET"
	echo "=========================================="

	if [ "$(id -u)" -eq 0 ]; then
		"$UPGRADE_TOOL" uf "$TARGET"
	else
		sudo "$UPGRADE_TOOL" uf "$TARGET"
	fi
}

case "${1:-}" in
	"")
		need_file "$UPGRADE_TOOL" \
			"$UPGRADE_TOOL is missing (unpack rk-tools / Linux_Upgrade_Tool first)"
		pack_firmware
		flash_firmware
		;;
	pack)
		pack_firmware
		;;
	-h|--help|help)
		usage
		;;
	*)
		echo "Error: unknown argument: $1" >&2
		usage >&2
		exit 1
		;;
esac
