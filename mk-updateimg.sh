#!/bin/bash
#
# mk-updateimg.sh —— 独立打包 Rockchip 升级包 update.img
#
# 作用：
#   等价于 ./build.sh updateimg 的核心打包逻辑，但不依赖 build.sh、
#   mk-updateimg.sh（SDK 内部脚本）或其他编译脚本。
#
# 输入：
#   本脚本同级 rockdev/ 下已汇总好的分区镜像
#   （parameter.txt、MiniLoaderAll.bin、uboot.img、boot.img、rootfs.img）
#
# 输出：
#   rockdev/update.img（可直接用 RKDevTool / upgrade_tool 烧录）
#
# 用法：
#   ./mk-updateimg.sh
#
# 打包流程概览：
#   1. 准备临时目录，把固件镜像软链进去
#   2. 准备 package-file（分区名 -> 镜像文件名 的清单）
#   3. afptool 按清单打成 update.raw.img（固件包本体）
#   4. rkImageMaker 再套上 MiniLoader，生成最终可烧录的 update.img
#

# 任一命令失败立即退出
set -e

# ---------------------------------------------------------------------------
# 路径与工具
# ---------------------------------------------------------------------------

# 本脚本所在目录 = SDK 根目录（无论从哪里调用都能定位正确）
SDK_DIR="$(cd "$(dirname "$(realpath "$0")")" && pwd)"

# Rockchip Linux 打包工具目录（内含 afptool、rkImageMaker）
PACK_TOOL_DIR="$SDK_DIR/rk-tools/linux/Linux_Pack_Firmware/rockdev"
AFPTOOL="$PACK_TOOL_DIR/afptool"           # 按 package-file 打包各分区镜像
IMAGE_MAKER="$PACK_TOOL_DIR/rkImageMaker"  # 把 loader + 固件包合成 update.img

# 固件镜像目录：本脚本同级的 rockdev/
FIRMWARE_DIR="$SDK_DIR/rockdev"

# 最终产物：放在 rockdev/，与输入镜像放在一起
TARGET="$FIRMWARE_DIR/update.img"

# 临时工作目录（打完包后由 trap 自动清理）
# 使用 SDK 根下的隐藏目录，避免 /tmp 空间不足或权限问题
WORK_DIR="$(mktemp -d "$SDK_DIR/.mk-updateimg.XXXXXX")"
IMAGE_DIR="$WORK_DIR/Image"

# ---------------------------------------------------------------------------
# 辅助函数
# ---------------------------------------------------------------------------

# 脚本退出时清理临时目录（正常结束、失败、Ctrl+C 都会触发）
cleanup()
{
	rm -rf "$WORK_DIR"
}
trap cleanup EXIT

# 打印错误并退出
die()
{
	echo "Error: $*" >&2
	exit 1
}

# rockdev/ 缺镜像时给出软链示例，方便对照准备输入文件
print_rockdev_hint()
{
	local f="$1"

	case "$f" in
		"$FIRMWARE_DIR"/*|MiniLoaderAll.bin|uboot.img|boot.img|rootfs.img|parameter.txt)
			;;
		*)
			return
			;;
	esac

	cat >&2 << EOF

Expected $FIRMWARE_DIR layout (example):
  boot.img -> ../kernel/boot.img
  MiniLoaderAll.bin -> ../u-boot/rv1126b_spl_loader_v1.03.103.bin
  parameter.txt
  rootfs.img -> ../../buildroot/output/rv1126b_eco/images/rootfs.ext2
  uboot.img -> ../u-boot/uboot.img
EOF
}

# 检查文件可读，否则报错退出
# 若是软链接，还要确认链接目标仍然存在（避免悬空软链）
need_file()
{
	local f="$1"
	local msg=""

	if [ -L "$f" ]; then
		if [ ! -e "$f" ]; then
			msg="$f is a broken symlink -> $(readlink "$f")"
		elif [ ! -r "$f" ]; then
			msg="$f is not readable"
		fi
	elif [ ! -r "$f" ]; then
		msg="$f is missing"
	fi

	if [ -n "$msg" ]; then
		echo "Error: $msg" >&2
		print_rockdev_hint "$f"
		exit 1
	fi
}

# 确保本脚本同级存在 rockdev 目录
# 若 rockdev 本身是软链，还要确认目标目录还在
ensure_rockdev()
{
	local dir="$FIRMWARE_DIR"

	if [ -L "$dir" ]; then
		[ -d "$dir" ] || die "$dir is a broken symlink -> $(readlink "$dir")"
	elif [ ! -d "$dir" ]; then
		echo "Creating $dir"
		mkdir -p "$dir"
	fi
}

# 若 parameter.txt 不存在则写入默认分区表
ensure_parameter()
{
	local f="$FIRMWARE_DIR/parameter.txt"

	if [ -L "$f" ]; then
		need_file "$f"
		return
	fi
	[ -f "$f" ] && return

	echo "Creating $f"
	cat > "$f" << 'EOF'
FIRMWARE_VER: 1.0
MACHINE_MODEL: RV1126B
MACHINE_ID: 007
MANUFACTURER: RV1126B
MAGIC: 0x5041524B
ATAG: 0x00200800
MACHINE: 0xffffffff
CHECK_MASK: 0x80
PWR_HLD: 0,0,A,0,1
TYPE: GPT
GROW_ALIGN: 0
CMDLINE: mtdparts=:0x00004000@0x00004000(uboot),0x00020000@0x00008000(boot),-@0x00028000(rootfs:grow)
uuid:rootfs=614e0000-0000-4b53-8000-1d28000054a9
uuid:boot=7A3F0000-0000-446A-8000-702F00006273
EOF
}

# 从 parameter.txt 的 CMDLINE 行解析出分区名列表
#
# parameter.txt 典型格式：
#   CMDLINE: mtdparts=rk29xxnand:0x00002000@0x00004000(uboot),...,-@0x...(userdata:grow)
# 这里取出括号内的名字：uboot、boot、rootfs、userdata 等
# 若名字带 :grow 之类后缀（如 userdata:grow），只保留冒号前的分区名
partition_names()
{
	local parameter="$1"
	local parts

	# 取出 CMDLINE 行里从第一个 0x 开始的分区描述串
	parts="$(grep "^CMDLINE:" "$parameter" | grep -o "0x.*" || true)"
	[ -n "$parts" ] || die "unable to parse partitions from $parameter"

	# "size@offset(name),..." -> 逐个抽出 name，再去掉 :xxx 后缀
	echo "$parts" | tr ',' '\n' | sed -n 's/.*(\([^)]*\)).*/\1/p' | \
		sed 's/:.*//' | xargs
}

# 根据 parameter.txt + 当前目录已有镜像，自动生成 package-file
#
# package-file 格式（制表符分隔）：
#   # NAME    PATH
#   uboot     uboot.img
#   backup    RESERVED      # 占位，不打包真实文件
#
# 分区名到镜像名的映射规则与 SDK 官方 mk-updateimg.sh 一致：
#   system / system_a/b -> rootfs.img
#   xxx_a / xxx_b       -> xxx.img（A/B 分区共用同一份镜像名）
#   其它                -> <分区名>.img
# 只有当前目录确实存在对应镜像时才写入清单（backup 除外）
gen_package_file()
{
	local parameter="$1"
	local pkg_file="${2:-package-file}"
	local part image

	# 固定头：清单自身 + 分区表
	{
		echo -e "# NAME\tPATH"
		echo -e "package-file\tpackage-file"
		echo -e "parameter\tparameter.txt"
	} > "$pkg_file"

	# 有 MiniLoader 则加入 bootloader 项（烧录/升级时需要）
	if [ -r MiniLoaderAll.bin ]; then
		echo -e "bootloader\tMiniLoaderAll.bin" >> "$pkg_file"
	fi

	for part in $(partition_names "$parameter"); do
		case "$part" in
			backup)
				# backup 在 Rockchip 升级包里是保留位，不对应真实镜像
				echo -e "backup\tRESERVED" >> "$pkg_file"
				continue
				;;
			misc|recovery|oem|userdata)
				# 不打包：分区表仍保留在 parameter.txt，升级包不含这些镜像
				continue
				;;
			system|system_a|system_b) image=rootfs.img ;;
			*_a) image="${part%_a}.img" ;;
			*_b) image="${part%_b}.img" ;;
			*) image="$part.img" ;;
		esac

		# 镜像不存在则跳过（避免 afptool 因缺文件失败）
		# 用 if 而非 &&，避免 set -e 下最后一次检查失败导致脚本静默退出
		if [ -r "$image" ]; then
			echo -e "$part\t$image" >> "$pkg_file"
		fi
	done
}

# 查找可用的 package-file，按优先级：
#   1. SDK 根目录下的 package-file（方便本地临时改清单，无需改芯片目录）
#   2. parameter.txt 真实路径同目录下的 package-file（通常是 .chips/<chip>/）
#   3. device/rockchip 下常见板级目录里的第一个 package-file
# 都找不到则返回失败，由调用方改走自动生成逻辑
find_package_file()
{
	local param_real chip_dir

	# 1) 根目录覆盖
	if [ -r "$SDK_DIR/package-file" ]; then
		echo "$SDK_DIR/package-file"
		return 0
	fi

	# 2) 与 parameter.txt 同目录（解析软链后的真实芯片目录）
	if [ -r "$FIRMWARE_DIR/parameter.txt" ]; then
		param_real="$(realpath "$FIRMWARE_DIR/parameter.txt")"
		chip_dir="$(dirname "$param_real")"
		if [ -r "$chip_dir/package-file" ]; then
			echo "$chip_dir/package-file"
			return 0
		fi
	fi

	# 3) 遍历常见板级路径（取第一个能读到的）
	for f in \
		"$SDK_DIR/device/rockchip/.chips/"*/package-file \
		"$SDK_DIR/device/rockchip/"*/package-file
	do
		[ -r "$f" ] || continue
		echo "$f"
		return 0
	done

	return 1
}

# ---------------------------------------------------------------------------
# 主流程
# ---------------------------------------------------------------------------

# 打包前必备目录/文件检查
ensure_rockdev
need_file "$AFPTOOL"
need_file "$IMAGE_MAKER"
ensure_parameter
need_file "$FIRMWARE_DIR/parameter.txt"
need_file "$FIRMWARE_DIR/MiniLoaderAll.bin"
need_file "$FIRMWARE_DIR/uboot.img"
need_file "$FIRMWARE_DIR/boot.img"
need_file "$FIRMWARE_DIR/rootfs.img"

echo "=========================================="
echo "  Pack update.img from: $FIRMWARE_DIR"
echo "=========================================="

# 准备干净的打包工作目录
rm -rf "$IMAGE_DIR"
mkdir -p "$IMAGE_DIR"
cd "$IMAGE_DIR"

# 把固件目录里的镜像全部软链进来，供 afptool 按相对路径读取
# 跳过已有的 update*.img，避免把旧升级包又打进新包
shopt -s nullglob
for f in "$FIRMWARE_DIR"/*; do
	base="$(basename "$f")"
	case "$base" in
		update.img|update.raw.img|*update*.img) continue ;;
	esac
	# -r：生成相对软链，便于目录整体移动；-s：强制覆盖；-f：已存在则替换
	ln -rsf "$f" .
done
shopt -u nullglob

# 清掉工作目录里可能残留的中间/最终产物
rm -f update.img update.raw.img

# 准备 package-file：优先用现成清单，否则根据分区表自动生成
if PKG_SRC="$(find_package_file)"; then
	echo "Using package-file: $PKG_SRC"
	cp -f "$PKG_SRC" package-file
else
	echo "Generating package-file from parameter.txt:"
	gen_package_file parameter.txt package-file
fi

# 打印最终使用的清单，方便核对打包内容
cat package-file
echo

# 校验清单里列出的每个文件是否真实存在
# RESERVED（backup 占位）和 package-file 自身跳过检查
while IFS=$'\t' read -r name path || [ -n "$name" ]; do
	case "$name" in
		""|\#*) continue ;;   # 空行、注释行
	esac
	# 兼容空格/制表符混用：取每列第一个字段
	name="$(echo "$name" | awk '{print $1}')"
	path="$(echo "$path" | awk '{print $1}')"
	[ -n "$path" ] || continue
	case "$path" in
		RESERVED|package-file) continue ;;
	esac
	need_file "$path"
done < package-file

# 从 MiniLoaderAll.bin 偏移 21 处读 4 字节芯片标识，再反转得到 TAG
# 例如 RV1126B 常见结果为 RK110F，传给 rkImageMaker 的参数为 -RK110F
TAG="RK$(dd if=MiniLoaderAll.bin bs=1 count=4 skip=21 status=none | rev)"
echo "Loader TAG: -$TAG"
echo "Packing..."

# 第一步：按 package-file 把各分区打成原始固件包 update.raw.img
"$AFPTOOL" -pack ./ update.raw.img

# 第二步：把 MiniLoader + update.raw.img 合成最终可烧录的 update.img
# -os_type:androidos 与官方 SDK 打包参数保持一致（Linux 固件同样使用该标记）
"$IMAGE_MAKER" -"$TAG" MiniLoaderAll.bin \
	update.raw.img update.img -os_type:androidos

# 拷贝到 rockdev/（不用软链，方便直接带走）
cp -f update.img "$TARGET"
echo "Done: $TARGET ($(du -h "$TARGET" | cut -f1))"
