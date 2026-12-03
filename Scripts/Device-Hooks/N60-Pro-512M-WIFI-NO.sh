#!/bin/bash
# Netcore N60 Pro 512M NAND。
#
# 出厂/上游设备树把 ubi 分区限在 122.5 MiB（0x7a80000），可这颗芯片有 512 MB NAND。
# Custom/patches/n60pro-512m-ubi-490m.patch 把分区改成 0x1EA00000（490 MiB），
# 固件这才"认得"整片空间——否则 sysupgrade 只能写进 122.5 MiB。
#
# 本钩子由通用核心在 prepare/verify/verify-image 阶段调用，和 WIFI-YES/NO 无关：
# 两个版本共用同一套分区与产物逻辑。
#
# 它同时负责 N60 Pro 上的 zte-mesh：prepare 追加 feed 并补 ARM64_MTE、configure 放宽
# launcher 的 target 门禁、体检 Go 引导编译器版本（只警告，不改配置）并落一份 fq 的 sysctl
# 默认值、verify 确认包选中与 sysctl 落地、verify-image 确认内核真带
# COMPAT/COMPAT_32BIT_TIME/VETH。
set -euo pipefail
ci_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source_root="$(pwd)"
patch_file="$ci_root/Custom/patches/n60pro-512m-ubi-490m.patch"
dts_rel="target/linux/mediatek/dts/mt7986a-netcore-n60-pro.dts"
ubi_reg="0x1EA00000"

# go_ok <GOROOT> <最低版本>：这个 GOROOT 里的 go 是否 >= 最低版本。
# golang1.27 的引导编译器对下限有硬要求，版本串用 sort -V 比。
go_ok() {
	[ -x "${1:-/nonexistent}/bin/go" ] || return 1
	have="$("$1/bin/go" version 2>/dev/null | awk '{print $3}')"
	have="${have#go}"
	[ -n "$have" ] || return 1
	[ "$(printf '%s\\n%s\\n' "$2" "$have" | sort -V | head -n 1)" = "$2" ]
}

case "${WRT_CONFIG:-}" in
	N60-Pro-512M-WIFI-YES|N60-Pro-512M-WIFI-NO) ;;
	*)
		echo "::error::N60 Pro hook invoked for the wrong configuration" >&2
		exit 2
		;;
esac

case "${1:-}" in
	prepare)
		[ "${WRT_SOURCE:-}" = "VIKINGYFY/immortalwrt" ] || {
			echo "::error::N60 Pro must build VIKINGYFY/immortalwrt" >&2; exit 1; }
		case "${WRT_BRANCH:-}" in
			owrt|main) ;;
			*)
				echo "::error::unsupported branch ${WRT_BRANCH:-} for N60 Pro" >&2
				exit 1 ;;
		esac
		[ -f "$patch_file" ] || {
			echo "::error::missing $patch_file" >&2; exit 1; }
		git apply --check "$patch_file"
		git apply "$patch_file"
		git diff --check
		grep -q "reg = <0x0580000 $ubi_reg>;" "$dts_rel" || {
			echo "::error::ubi partition is not enlarged to 490 MiB after patching" >&2; exit 1; }
		echo "N60 Pro: ubi partition widened to $ubi_reg (490 MiB)"
		# zte-mesh：独立 feed（cnjn/zte-mesh.git），控制器角色只跑用户态组网。
		# prepare 早于 ./scripts/feeds update -a，写在这里才来得及被拉进 feeds/；
		# grep 守卫保证重复执行不会产生重复行。
		# 不写 "src-git zte_mesh <url>;openwrt"：scripts/feeds 里 ';' 后面是分支名
		# （split(/;/, $src, 2) → git clone --branch '<分支>'），不是子目录；上游只有
		# main / child-node 两个分支，带上就是 clone 失败。包目录靠 scan.mk 扫出来
		# （SCAN_DEPTH=5），落地路径是 feeds/zte_mesh/openwrt/<包名>/。
		feed_conf="$source_root/feeds.conf.default"
		if ! grep -q 'zte_mesh' "$feed_conf" 2>/dev/null; then
			echo 'src-git zte_mesh https://github.com/cnjn/zte-mesh.git' >> "$feed_conf"
			echo "N60 Pro: zte-mesh feed appended to feeds.conf.default"
		fi

		# ARM64_MTE：config/Config-kernel.in 里的 KERNEL_ARM64_MTE 被缩进在 KASAN 的 if 块内，
		# KASAN 关掉时这个符号根本不生成，内核 Kconfig 的 ARM64_MTE 于是以 (NEW) 出现在
		# oldconfig 的提问里；CI 没有 stdin 可答，syncconfig 直接失败。
		# 这里走 target 的内核配置片段（config-6.x）：写的是 .config 赋值，不是第二个 Kconfig
		# 声明，所以既不会被 defconfig 丢掉，也不会撞上 duplicate symbol。
		for kernel_frag in "$source_root"/target/linux/mediatek/filogic/config-6.*; do
			[ -f "$kernel_frag" ] || continue
			if grep -qx 'CONFIG_ARM64_MTE=y' "$kernel_frag"; then
				continue
			fi
			echo 'CONFIG_ARM64_MTE=y' >> "$kernel_frag"
			echo "N60 Pro: CONFIG_ARM64_MTE=y appended to ${kernel_frag##*/}"
		done
		;;
	lint)
		sh -n "$ci_root/Scripts/Device-Hooks/N60-Pro-512M-WIFI-NO.sh"
		bash --version >/dev/null
		;;
	configure)
		# 上游 filogic 默认只出 sysupgrade.itb；这里不额外改产物格式，
		# 只保证 squashfs 根仍是打包对象（WIFI-YES/NO 都要）。
		sed -i '/^CONFIG_TARGET_ROOTFS_SQUASHFS=/d; /^# CONFIG_TARGET_ROOTFS_SQUASHFS is not set$/d' .config
		echo 'CONFIG_TARGET_ROOTFS_SQUASHFS=y' >> .config

		# zte-mesh-launcher 的 DEPENDS 只放行 zte/qualcommax，而 N60 是 mediatek/filogic，
		# 会让它在 menuconfig 里不可选、被 defconfig 丢掉。configure 在 feeds install 之后执行，
		# 此时 feeds/zte_mesh 下的 Makefile 才存在。只放宽 target 门禁，其余依赖原样。
		# 上游三个包的 Makefile 都在仓库的 openwrt/ 子目录里，所以这里要多一层 openwrt/。
		launcher_mk="$source_root/feeds/zte_mesh/openwrt/zte-mesh-launcher/Makefile"
		feed_dir="$source_root/feeds/zte_mesh"
		if [ -d "$feed_dir/.git" ]; then
			git -C "$feed_dir" checkout -- openwrt/zte-mesh-launcher/Makefile 2>/dev/null || true
		fi
		if [ -f "$launcher_mk" ]; then
			if grep -q '@(TARGET_zte||TARGET_qualcommax||TARGET_mediatek)' "$launcher_mk"; then
				echo "N60 Pro: zte-mesh-launcher target gate already widened"
			elif grep -q '@(TARGET_zte||TARGET_qualcommax)' "$launcher_mk"; then
				sed -i 's/@(TARGET_zte||TARGET_qualcommax)/@(TARGET_zte||TARGET_qualcommax||TARGET_mediatek)/g' "$launcher_mk"
				echo "N60 Pro: zte-mesh-launcher target gate widened to include mediatek"
			else
				echo "::warning::$launcher_mk has no known target gate; left as is" >&2
			fi
			grep -n '^DEPENDS' "$launcher_mk" || true
		else
			echo "::warning::$launcher_mk missing after feeds install; launcher gate not widened" >&2
		fi

		# golang1.27 要求引导 Go >= 1.24.6。.github/scripts/prepare-build-host.sh 已经按
		# `go env GOROOT` 写好了取值，本仓此前的 release 也都是 Actions 编出来的，说明 runner
		# 上的 Go 本来就够用。所以这里只做体检：不改 .config、不删行、不另找工作路径。
		# 一次误判就去替换或删掉该行，等于把 CI 上本来正确的值毁掉，反而制造新的构建失败。
		# 只在检测到明显偏旧时响一声，取值原样保留。
		go_min="1.24.6"
		go_seen="$(sed -n 's/^CONFIG_GOLANG_EXTERNAL_BOOTSTRAP_ROOT="\\(.*\\)"$/\\1/p' .config | tail -n 1)"
		if [ -n "$go_seen" ] && ! go_ok "$go_seen" "$go_min"; then
			have="$("$go_seen/bin/go" version 2>/dev/null | awk '{print $3}')"
			echo "::warning::CONFIG_GOLANG_EXTERNAL_BOOTSTRAP_ROOT=$go_seen reports ${have:-unknown}, below the $go_min golang1.27 needs; value left untouched" >&2
		fi

		# 默认排队规则给 fq：zte-mesh 的隧道流量和 bbr 都靠 fq 的 pacing 压抖动。
		# kmod-tcp-bbr 自带的 12-tcp-bbr.conf 只写拥塞控制、不碰 qdisc，所以这份 11-* 不冲突；
		# 走 base-files 的 overlay（和 Scripts/Settings-Extra.sh 注入 uci-defaults 同一手法），
		# package/base-files 编译时进 /etc/sysctl.d，boot 时由 sysctl 服务按文件名顺序套用。
		# 写在设备钩子里，其它机型的 overlay 不会出现这份文件。
		qdisc_conf="$source_root/package/base-files/files/etc/sysctl.d/11-default-qdisc.conf"
		mkdir -p "$(dirname "$qdisc_conf")"
		cat > "$qdisc_conf" <<'EOF'
# 默认排队规则用 fq。bbr 靠 fq 的 pacing 才拿得到低抖动；#12-tcp-bbr.conf 只设拥塞控制，
# 不动这一项，两份互不覆盖。
net.core.default_qdisc=fq
EOF
		chmod 0644 "$qdisc_conf"
		echo "N60 Pro: net.core.default_qdisc=fq staged for /etc/sysctl.d"
		;;
	verify)
		grep -Eq '^CONFIG_TARGET_DEVICE_mediatek_filogic_DEVICE_netcore_n60-pro=y$' .config || {
			echo "::error::N60 Pro device is not selected" >&2; exit 1; }
		grep -Eq '^CONFIG_TARGET_ROOTFS_SQUASHFS=y$' .config || {
			echo "::error::N60 Pro squashfs rootfs is not enabled" >&2; exit 1; }

		# 包选择确认：CONFIG_PACKAGE_* 在 defconfig 之后才查得到。内核符号这一阶段查不到，
		# build_dir/target-*/linux-*/linux-*/.config 要到编译阶段才生成（见 verify-image）。
		# launcher 必须显式选：luci-app-zte-mesh 只依赖 +luci-base +zte-mesh，
		# 而 zte-mesh.init 要的 /usr/libexec/zte-mesh/{ns-run,mesh-search} 只由 launcher 提供。
		# 前四个是 zte-mesh 本体，后四个是它起来之后要用的 bbr / tc：kmod-tcp-bbr 给拥塞控制，
		# kmod-sched 给 sch_* 与 cls_*，tc-full 出 /sbin/tc，ip-full 出 /sbin/ip（ns-run 两个都用）。
		for pkg in kmod-veth zte-mesh zte-mesh-launcher luci-app-zte-mesh kmod-tcp-bbr kmod-sched tc-full ip-full; do
			grep -q "^CONFIG_PACKAGE_${pkg}=y$" .config || {
				echo "::error::zte-mesh package not selected: $pkg" >&2; exit 1; }
		done

		# fq 的 sysctl 默认值必须真进了 base-files overlay，否则镜像里没有 /etc/sysctl.d/11-*。
		qdisc_conf="$source_root/package/base-files/files/etc/sysctl.d/11-default-qdisc.conf"
		if [ ! -f "$qdisc_conf" ] || ! grep -qx 'net.core.default_qdisc=fq' "$qdisc_conf"; then
			echo "::error::$qdisc_conf is missing net.core.default_qdisc=fq" >&2
			exit 1
		fi

		# make defconfig 不会重写 dts，但补丁若被打回必须当场失败，不能等刷机。
		grep -q "reg = <0x0580000 $ubi_reg>;" "$dts_rel" || {
			echo "::error::ubi partition reverted to the stock 122.5 MiB" >&2; exit 1; }
		;;
	verify-image)
		img_dir="$source_root/bin/targets/mediatek/filogic"
		[ -d "$img_dir" ] || { echo "::error::no image directory at $img_dir" >&2; exit 1; }
		compgen -G "$img_dir/*netcore_n60-pro*sysupgrade*" >/dev/null || {
			echo "::error::no N60 Pro sysupgrade image was produced" >&2; exit 1; }
		size="$(stat -c %s "$img_dir"/*netcore_n60-pro*sysupgrade* | sort -n | tail -1)"
		limit=$((512 * 1024 * 1024))
		[ "$size" -lt "$limit" ] || {
			echo "::error::sysupgrade image is ${size} bytes, larger than the 512 MiB NAND" >&2; exit 1; }
		echo "N60 Pro: sysupgrade image $size bytes"

		# 内核侧闸门：配置文件里有符号 ≠ 内核里真有（Kconfig 依赖不满足会静默丢弃）。
		# verify 阶段刚跑完 make defconfig，内核 .config 还不存在；镜像出来了才查得到，
		# 所以放在 verify-image（与 kernel_compat.py verify-kernel 同一时机）。
		kernel_conf=""
		for candidate in "$source_root"/build_dir/target-*/linux-*/linux-*/.config; do
			if [ -f "$candidate" ]; then
				kernel_conf="$candidate"
				break
			fi
		done
		[ -n "$kernel_conf" ] || {
			echo "::error::no compiled Linux .config found; cannot verify CONFIG_COMPAT/CONFIG_VETH" >&2; exit 1; }
		# COMPAT 必须是 =y（32 位兼容 ABI 不能是模块）；VETH 接受 =y 或 =m（kmod-veth 通常出 =m）。
		# COMPAT_32BIT_TIME 单独查：缺它 32 位 futex 走 ENOSYS，vendor 守护进程直接 SIGABRT，
		# 而这种镜像照样打得出来，只有上机才炸。
		for kopt in CONFIG_COMPAT=y CONFIG_COMPAT_32BIT_TIME=y; do
			grep -qx "$kopt" "$kernel_conf" || {
				echo "::error::$kernel_conf lacks $kopt (zte-mesh cannot exec the 32-bit vendor daemon)" >&2
				grep -E "^${kopt%%=*}=|^# ${kopt%%=*} is not set" "$kernel_conf" >&2 || echo "$kopt absent" >&2
				exit 1; }
			echo "kernel: $kopt in $kernel_conf"
		done
		grep -qE '^CONFIG_VETH=(y|m)$' "$kernel_conf" || {
			echo "::error::$kernel_conf lacks CONFIG_VETH=y|m (zte-mesh sandbox has no veth)" >&2
			grep -E '^CONFIG_VETH=|^# CONFIG_VETH is not set' "$kernel_conf" >&2 || echo 'CONFIG_VETH absent' >&2
			exit 1; }
		echo "kernel: $(grep -E '^CONFIG_VETH=(y|m)$' "$kernel_conf") in $kernel_conf"
		;;
	package)
		# 通用核心写完 release 正文后，这里补上本机的 UBI 布局；
		# 只影响 N60 Pro 自己的 release 说明，WIFI-YES 也走这份钩子。
		body="$source_root/release-body.md"
		if [ -f "$body" ] && ! grep -q '^layout：' "$body"; then
			sed -i '/^平台：/a layout：spi-nand-512MB-ubi-490MB' "$body"
		fi
		;;
	*)
		echo "Usage: $0 prepare|lint|configure|verify|verify-image|package" >&2
		exit 2
		;;
esac
