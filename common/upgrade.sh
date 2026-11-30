#!/bin/bash
# AutoUpdate integration for datout/Openwrt-Auto
# Compatible with the current Hyy2001X/AutoBuild-Packages autoupdate interface.

AUTOUPDATE_VERSION=9.2
AUTOUPDATE_TAG=AutoUpdate

function Patch_Autoupdate() {
	local script="${HOME_PATH}/package/autoupdate/files/bin/autoupdate"
	local luci_root="${HOME_PATH}/package/luci-app-autoupdate"
	local custom_root="${LINSHI_COMMON}/autoupdate"

	if [[ ! -f "${script}" ]]; then
		echo "未找到 autoupdate 主程序: ${script}"
		return 1
	fi

	if ! cp -f "${script}" "${script}.upstream"; then
		echo "无法备份 autoupdate 上游主程序"
		return 1
	fi

	python3 - "${script}" <<'PY'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")

# GitHub API, release assets and script checks all use official GitHub URLs.
text = text.replace(
    '--url "${Github_API}@@1 $(Proxy_X ${Github_Release}/API G@@1 F@@1 E@@1)"',
    '--url "${Github_API}@@3"',
)
text = text.replace(
    '--url "$(Proxy_X ${Github_Release} G@@1 F@@1 E@@1)"',
    '--url "${Github_Release}@@3"',
)
text = text.replace('URL="$(Proxy_X ${CLOUD_FW_Url} ${Proxy_Type}@@5)"', 'URL="${CLOUD_FW_Url}"')
text = text.replace('URL="$(Proxy_X ${CLOUD_FW_Url} G@@2 X@@1 E@@1 F@@1)"', 'URL="${CLOUD_FW_Url}"')
text = text.replace('URL="$(Proxy_X ${CLOUD_FW_Url} X@@2 G@@1 E@@1 F@@1)"', 'URL="${CLOUD_FW_Url}"')
text = text.replace('URL="$(Proxy_X ${Script_Url} G@@1 X@@1)"', 'URL="${Script_Url}"')
text = text.replace('URL="$(Proxy_X ${Script_Url} X@@1 G@@1 F@@1)"', 'URL="${Script_Url}"')
text = text.replace('ECHO r "Google 连接错误,优先使用镜像加速下载!"', 'ECHO y "Google 连接失败,继续直连 GitHub ..."')
text = text.replace('Proxy_Type="All"', 'Proxy_Type="Direct"')

# Query the dedicated AutoUpdate release by tag instead of depending on GitHub's latest release.
text = text.replace(
    'Github_API="https://api.github.com/repos/${Firmware_Author}/releases/latest"',
    'Github_API="https://api.github.com/repos/${Firmware_Author}/releases/tags/AutoUpdate"',
)

# Missing variables must not deliberately stall commands for one second per item.
missing_delay = '\t\t\tECHO r "未检测到环境变量: [${i}]"\n\t\t\tsleep 1'
if missing_delay not in text:
    raise SystemExit('Unable to remove missing-environment delay: anchor not found')
text = text.replace(
    missing_delay,
    '\t\t\tECHO r "未检测到环境变量: [${i}]"\n\t\t\t:',
    1,
)

# Normalize the raw shell-quoted DISTRIB_TARGET before deriving board/subtarget.
# Upstream GET_VARIABLE returns the value exactly as written in /etc/openwrt_release.
target_parse_marker = '# DATOUT_NORMALIZE_DISTRIB_TARGET'
target_parse_anchor = re.compile(
    r'(?m)^[ \t]*DISTRIB_TARGET="\$\(GET_VARIABLE DISTRIB_TARGET /etc/openwrt_release\)"\r?\n'
    r'^[ \t]*TARGET_BOARD="\$\(cut -d \'/\' -f1 <<< \$\{DISTRIB_TARGET\}\)"\r?\n'
    r'^[ \t]*TARGET_SUBTARGET="\$\(cut -d \'/\' -f2 <<< \$\{DISTRIB_TARGET\}\)"\r?\n'
)
target_parse = r'''DISTRIB_TARGET="$(GET_VARIABLE DISTRIB_TARGET /etc/openwrt_release)"
# DATOUT_NORMALIZE_DISTRIB_TARGET
DISTRIB_TARGET="${DISTRIB_TARGET//[[:space:]]/}"
DISTRIB_TARGET="${DISTRIB_TARGET#\'}"
DISTRIB_TARGET="${DISTRIB_TARGET%\'}"
DISTRIB_TARGET="${DISTRIB_TARGET#\"}"
DISTRIB_TARGET="${DISTRIB_TARGET%\"}"
if [[ "${DISTRIB_TARGET}" != */* || "${DISTRIB_TARGET}" == */*/* ]]; then
	LOGGER "DISTRIB_TARGET 无效: [${DISTRIB_TARGET}],无法安全识别设备目标,已取消升级"
	ECHO r "设备目标信息无效,为避免选择错误固件,已停止自动升级"
	exit 2
fi
TARGET_BOARD="${DISTRIB_TARGET%%/*}"
TARGET_SUBTARGET="${DISTRIB_TARGET#*/}"
if [[ -z "${TARGET_BOARD}" || -z "${TARGET_SUBTARGET}" ]]; then
	LOGGER "DISTRIB_TARGET 不完整: [${DISTRIB_TARGET}],已取消升级"
	ECHO r "设备目标信息不完整,已停止自动升级"
	exit 2
fi
LOGGER "设备目标解析: [${DISTRIB_TARGET}] -> [${TARGET_BOARD}/${TARGET_SUBTARGET}]"
# DATOUT_RUNTIME_BOOT_FLAG
if [[ "${TARGET_BOARD}" == "x86" ]]; then
	base_target_flag="${TARGET_FLAG}"
	case "${base_target_flag}" in
		*UEFI) base_target_flag="${base_target_flag%UEFI}" ;;
		*Legacy) base_target_flag="${base_target_flag%Legacy}" ;;
	esac
	[[ -n "${base_target_flag}" ]] || base_target_flag="OpenWrt"

	# EFI sysfs absent is not proof of Legacy. Check early kernel boot logs.
	if [[ -d /sys/firmware/efi ]]; then
		runtime_boot_mode="UEFI"
	else
		runtime_boot_log="$(dmesg 2>/dev/null)" || runtime_boot_log=""
		if grep -qiE '(^|[[:space:]])efi:[[:space:]]+EFI v[0-9]' <<< "${runtime_boot_log}"; then
			runtime_boot_mode="UEFI"
		elif [[ -n "${runtime_boot_log}" ]] && grep -qiE '(^|[[:space:]])Linux version [0-9]' <<< "${runtime_boot_log}"; then
			# Linux version alone cannot prove Legacy: verify the installed boot
			# partition's ext4 layout before selecting a BIOS combined image.
			runtime_boot_fstype=""
			runtime_cmdline=" $(cat /proc/cmdline 2>/dev/null) "
			if [[ "${runtime_cmdline}" == *" root=PARTUUID="* ]]; then
				runtime_root_partuuid="${runtime_cmdline#* root=PARTUUID=}"
				runtime_root_partuuid="${runtime_root_partuuid%%[[:space:]]*}"
				for runtime_uevent in /sys/class/block/*/uevent; do
					if grep -Fxq "PARTUUID=${runtime_root_partuuid}" "${runtime_uevent}" 2>/dev/null; then
						runtime_root_sysdir="$(readlink -f "$(dirname "${runtime_uevent}")")"
						runtime_disk_sysdir="$(dirname "${runtime_root_sysdir}")"
						for runtime_partition in "${runtime_disk_sysdir}"/*/partition; do
							if [[ -r "${runtime_partition}" ]] && [[ "$(cat "${runtime_partition}")" == "1" ]]; then
								runtime_boot_device="/dev/$(basename "$(dirname "${runtime_partition}")")"
								if command -v blkid >/dev/null 2>&1; then
									runtime_boot_fstype="$(blkid -s TYPE -o value "${runtime_boot_device}" 2>/dev/null)"
								fi
								if [[ -z "${runtime_boot_fstype}" ]] && command -v block >/dev/null 2>&1; then
									runtime_boot_fstype="$(block info "${runtime_boot_device}" 2>/dev/null | sed -n 's/.*TYPE="\([^"]*\)".*/\1/p')"
								fi
							fi
						done
						break
					fi
					done
				fi
				if [[ "${runtime_boot_fstype}" == "ext4" ]]; then
					runtime_boot_mode="Legacy"
				else
					LOGGER "x86 启动模式不确定: EFI sysfs 缺失,启动分区文件系统为 [${runtime_boot_fstype:-unknown}],已取消升级"
					ECHO r "无法确认 Legacy 启动及固件布局,已停止自动升级"
					exit 2
				fi
		else
			LOGGER "x86 启动模式无法确认: EFI 接口缺失且无法验证启动日志,已取消升级"
			ECHO r "无法确认 x86 启动模式,为避免刷错 Legacy/UEFI 固件,已停止自动升级"
			exit 2
		fi
	fi
	TARGET_FLAG="${base_target_flag}${runtime_boot_mode}"
	LOGGER "x86 启动模式检测: ${runtime_boot_mode}; 固件标签: [${TARGET_FLAG}]"
fi
'''
if target_parse_marker not in text:
    text, count = target_parse_anchor.subn(lambda _match: target_parse, text, count=1)
    if count != 1:
        raise SystemExit('Unable to replace upstream DISTRIB_TARGET parsing block: anchor not found')

# Tighten x86 firmware selection to the complete boot-mode-specific label.
x86_match = """\tInfo=$(grep \"AutoBuild-${OP_REPO}-${TARGET_PROFILE}\" ${API_File} | grep \"${TARGET_FLAG}\" | awk 'BEGIN {MAX = 0} {if ($6+0 > MAX+0) {MAX=$6 ;content=$0} } END {print content}')\n"""
x86_exact = '''\tif [[ "${TARGET_BOARD}" == "x86" ]]; then
\t\tInfo=$(grep -F "AutoBuild-${OP_REPO}-${TARGET_PROFILE}-${TARGET_FLAG}-" ${API_File} | awk 'BEGIN {MAX = 0} {if ($6+0 > MAX+0) {MAX=$6 ;content=$0} } END {print content}')
\telse
\t\tInfo=$(grep "AutoBuild-${OP_REPO}-${TARGET_PROFILE}" ${API_File} | grep "${TARGET_FLAG}" | awk 'BEGIN {MAX = 0} {if ($6+0 > MAX+0) {MAX=$6 ;content=$0} } END {print content}')
\tfi
'''
if x86_match not in text:
    raise SystemExit('Unable to patch x86 firmware matching: upstream anchor not found')
text = text.replace(x86_match, x86_exact, 1)

# Add a final x86 asset-name guard immediately after the cloud firmware metadata is resolved.
cloud_anchor = '\tCLOUD_FW_Size=$(GET_FW_INFO 7)\n\tCLOUD_FW_Url=$(GET_FW_INFO 8)\n\t[[ ! ${CLOUD_FW_Name} || -z ${CLOUD_FW_Url} ]] && {\n'
cloud_guard = '''\tCLOUD_FW_Size=$(GET_FW_INFO 7)
\tCLOUD_FW_Url=$(GET_FW_INFO 8)
\t# DATOUT_X86_ASSET_GUARD
\tif [[ "${TARGET_BOARD}" == "x86" ]]; then
\t\tcase "${CLOUD_FW_Name}" in
\t\t\tAutoBuild-${OP_REPO}-${TARGET_PROFILE}-${TARGET_FLAG}-R*.img.gz)
\t\t\t\t;;
\t\t\t*)
\t\t\t\tECHO r "x86 固件启动模式不匹配,拒绝刷写: [${CLOUD_FW_Name}] (期望标签: ${TARGET_FLAG})"
\t\t\t\texit 2
\t\t\t;;
\t\tesac
\t\tLOGGER "x86 固件安全校验通过: [${CLOUD_FW_Name}]"
\tfi
\t[[ ! ${CLOUD_FW_Name} || -z ${CLOUD_FW_Url} ]] && {
'''
if cloud_anchor not in text:
    raise SystemExit('Unable to add x86 asset guard: upstream anchor not found')
text = text.replace(cloud_anchor, cloud_guard, 1)

# The bundled script carries project-specific patches, so do not replace it with an unpatched upstream copy.
if '# DATOUT_DISABLE_SELF_UPDATE' not in text:
    pattern = re.compile(r'(?m)^(\t\t-x\)\n\t\t\tshift\n)')
    replacement = (
        '\t\t-x)\n'
        '\t\t\t# DATOUT_DISABLE_SELF_UPDATE\n'
        '\t\t\tECHO y "autoupdate 脚本由固件编译项目维护,请通过固件更新获取新版脚本。"\n'
        '\t\t\texit 0\n'
    )
    text, count = pattern.subn(replacement, text, count=1)
    if count != 1:
        raise SystemExit('Unable to disable autoupdate self-update: anchor not found')

required = [
    '${Github_API}@@3',
    '/releases/tags/AutoUpdate',
    '# DATOUT_NORMALIZE_DISTRIB_TARGET',
    '# DATOUT_RUNTIME_BOOT_FLAG',
    '# DATOUT_DISABLE_SELF_UPDATE',
    '# DATOUT_X86_ASSET_GUARD',
    'base_target_flag="${TARGET_FLAG}"',
]
missing = [item for item in required if item not in text]
if missing:
    raise SystemExit('AutoUpdate patch verification failed: ' + ', '.join(missing))

path.write_text(text, encoding="utf-8")
PY

	if [[ $? -ne 0 ]]; then
		echo "autoupdate 主程序补丁失败"
		return 1
	fi
	if ! bash -n "${script}"; then
		echo "autoupdate 主程序补丁后语法检查失败"
		return 1
	fi

	# Replace the slow LuCI pages with local-file readers. Opening a page no longer launches
	# the full autoupdate shell program several times.
	install -m 0644 "${custom_root}/main.lua" \
		"${luci_root}/luasrc/model/cbi/autoupdate/main.lua" || return 1
	install -m 0644 "${custom_root}/manual.lua" \
		"${luci_root}/luasrc/model/cbi/autoupdate/manual.lua" || return 1
	install -m 0644 "${custom_root}/controller.lua" \
		"${luci_root}/luasrc/controller/autoupdate.lua" || return 1
	install -m 0755 "${custom_root}/autoupdate.init" \
		"${luci_root}/root/etc/init.d/autoupdate" || return 1

	chmod +x "${script}" || return 1
	echo "AutoUpdate 已适配新版配置、GitHub直连和x86启动模式"
}

function Diy_Part1() {
	find "${HOME_PATH}" -type d -name 'luci-app-autoupdate' -prune -exec rm -rf {} + 2>/dev/null || true
	rm -rf "${HOME_PATH}/package/autoupdate"

	local tmpdir
	tmpdir="$(mktemp -d)"
	if git clone -q --depth=1 https://github.com/Hyy2001X/AutoBuild-Packages "${tmpdir}"; then
		[[ -d "${tmpdir}/autoupdate" ]] || {
			echo "上游仓库缺少 autoupdate 目录"
			rm -rf "${tmpdir}"
			return 1
		}
		[[ -d "${tmpdir}/luci-app-autoupdate" ]] || {
			echo "上游仓库缺少 luci-app-autoupdate 目录"
			rm -rf "${tmpdir}"
			return 1
		}

		cp -a "${tmpdir}/autoupdate" "${HOME_PATH}/package/autoupdate"
		cp -a "${tmpdir}/luci-app-autoupdate" "${HOME_PATH}/package/luci-app-autoupdate"
		rm -rf "${tmpdir}"

		Patch_Autoupdate || return 1

		if ! grep -qw "luci-app-autoupdate" "${HOME_PATH}/include/target.mk"; then
			sed -i 's?DEFAULT_PACKAGES:=?DEFAULT_PACKAGES:=luci-app-autoupdate autoupdate luci-app-ttyd ?g' \
				"${HOME_PATH}/include/target.mk" || return 1
		fi
		echo "增加定时更新固件的插件下载完成"
	else
		rm -rf "${tmpdir}"
		echo "增加定时更新固件的插件下载失败"
		return 1
	fi
}

function Diy_Part2() {
	local repo_path version_base config_default author_name

	repo_path="${REPO_URL#https://github.com/}"
	repo_path="${repo_path%.git}"
	export OP_AUTHOR="${repo_path%%/*}"
	export OP_REPO="${repo_path##*/}"
	export OP_BRANCH="${REPO_BRANCH}"

	version_base="$(printf '%s' "${LUCI_EDITION}" | grep -Eo '[0-9]+([.][0-9]+)*' | head -n1)"
	[[ -n "${version_base}" ]] || version_base="0"

	export OP_VERSION="R${version_base}-${UPGRADE_DATE}"
	export TARGET_FLAG="$(printf '%s' "${SOURCE}" | tr -cd '[:alnum:]')"
	[[ -n "${TARGET_FLAG}" ]] || TARGET_FLAG="OpenWrt"

	export UPDATE_TAG="${AUTOUPDATE_TAG}"
	export GITHUB_RELEASE="${GITHUB_LINK}/releases/tag/${UPDATE_TAG}"
	export FIRMWARE_VERSION="${OP_VERSION}"
	author_name="${GIT_REPOSITORY%%/*}"
	[[ -n "${author_name}" ]] || author_name="${GIT_ACTOR}"

	case "${TARGET_BOARD}" in
		ramips|realtek|reltek|ath*|ipq*|bmips|kirkwood|mediatek|bcm4908|gemini|lantiq|layerscape|qualcommax|qualcommbe|siflower|silicon)
			export FIRMWARE_SUFFIX=".bin"
		;;
		bcm47xx)
			if echo "${TARGET_PROFILE}" | grep -Eq 'asus'; then
				export FIRMWARE_SUFFIX=".trx"
			elif echo "${TARGET_PROFILE}" | grep -Eq 'netgear'; then
				export FIRMWARE_SUFFIX=".chk"
			else
				export FIRMWARE_SUFFIX=".bin"
			fi
		;;
		x86|rockchip|bcm27xx|mxs|sunxi|zynq|loongarch64|omap|sifiveu|tegra|amlogic|mvebu)
			export FIRMWARE_SUFFIX=".img.gz"
		;;
		bcm53xx)
			if echo "${TARGET_PROFILE}" | grep -Eq 'mr32|tplink|dlink'; then
				export FIRMWARE_SUFFIX=".bin"
			elif echo "${TARGET_PROFILE}" | grep -Eq 'luxul'; then
				export FIRMWARE_SUFFIX=".lxl"
			elif echo "${TARGET_PROFILE}" | grep -Eq 'netgear'; then
				export FIRMWARE_SUFFIX=".chk"
			else
				export FIRMWARE_SUFFIX=".trx"
			fi
		;;
		octeon|oxnas|pistachio)
			export FIRMWARE_SUFFIX=".tar"
		;;
		*)
			export FIRMWARE_SUFFIX=".bin"
		;;
	esac

	config_default="${HOME_PATH}/package/autoupdate/files/etc/autoupdate/default"
	install -d -m 0755 "$(dirname "${config_default}")"
	cat > "${config_default}" <<EOF_CONFIG
# Generated by datout/Openwrt-Auto. User overrides are stored in /etc/autoupdate/custom.
Author=${author_name}
Github=${GITHUB_LINK}
TARGET_PROFILE=${TARGET_PROFILE}
TARGET_FLAG=${TARGET_FLAG}
OP_VERSION=${OP_VERSION}
OP_AUTHOR=${OP_AUTHOR}
OP_BRANCH=${OP_BRANCH}
OP_REPO=${OP_REPO}
Log_Path=/tmp
EOF_CONFIG

	# Remove the obsolete configuration consumed by old AutoUpdate releases.
	rm -f "${HOME_PATH}/package/base-files/files/etc/openwrt_update"

	{
		echo "UPDATE_TAG=${UPDATE_TAG}"
		echo "FIRMWARE_SUFFIX=${FIRMWARE_SUFFIX}"
		echo "AUTOUPDATE_VERSION=${AUTOUPDATE_VERSION}"
		echo "FIRMWARE_VERSION=${FIRMWARE_VERSION}"
		echo "GITHUB_RELEASE=${GITHUB_RELEASE}"
		echo "OP_AUTHOR=${OP_AUTHOR}"
		echo "OP_REPO=${OP_REPO}"
		echo "OP_BRANCH=${OP_BRANCH}"
		echo "OP_VERSION=${OP_VERSION}"
		echo "TARGET_FLAG=${TARGET_FLAG}"
	} >> "${GITHUB_ENV}"

	# Variables for deleting only the previous online-update assets of this source/device.
	install -m 0755 /dev/null "${GITHUB_WORKSPACE}/del_assets"
	{
		echo "UPDATE_TAG=\"${UPDATE_TAG}\""
		if [[ "${TARGET_BOARD}" == "x86" ]]; then
			echo "DELETE_PREFIX_1=\"AutoBuild-${OP_REPO}-${TARGET_PROFILE}-${TARGET_FLAG}Legacy-\""
			echo "DELETE_PREFIX_2=\"AutoBuild-${OP_REPO}-${TARGET_PROFILE}-${TARGET_FLAG}UEFI-\""
		else
			echo "DELETE_PREFIX_1=\"AutoBuild-${OP_REPO}-${TARGET_PROFILE}-${TARGET_FLAG}-\""
		fi
	} >> "${GITHUB_WORKSPACE}/del_assets"

	echo "AutoUpdate环境文件: ${config_default}"
	cat "${config_default}"
}

function _copy_autoupdate_firmware() {
	local source_file="$1"
	local target_flag="$2"
	local sha5 target_name

	[[ -f "${source_file}" ]] || return 1
	sha5="$(sha256sum "${source_file}" | awk '{print substr($1,1,5)}')"
	target_name="AutoBuild-${OP_REPO}-${TARGET_PROFILE}-${target_flag}-${OP_VERSION}-${sha5}${FIRMWARE_SUFFIX}"
	cp -f "${source_file}" "${BIN_PATH}/${target_name}"
	echo "在线更新固件: ${target_name}"
}

function Diy_Part3() {
	local up_file efi_file

	BIN_PATH="${HOME_PATH}/bin/Firmware"
	echo "BIN_PATH=${BIN_PATH}" >> "${GITHUB_ENV}"
	rm -rf "${BIN_PATH}"
	mkdir -p "${BIN_PATH}"

	cd "${FIRMWARE_PATH}" || return 1
	if compgen -G '*.img' >/dev/null && ! compgen -G '*.img.gz' >/dev/null; then
		gzip -f9n ./*.img
	fi

	case "${TARGET_BOARD}" in
		x86)
			efi_file="$(find . -maxdepth 1 -type f -name '*squashfs*efi*img.gz' \
				! -name '*.vmdk*' ! -name '*.vdi*' ! -name '*.vhd*' ! -name '*ext4*' \
				! -name '*rootfs*' ! -name '*factory*' ! -name '*kernel*' \
				| sort | head -n1)"
			up_file="$(find . -maxdepth 1 -type f -name '*squashfs*img.gz' ! -name '*efi*' \
				! -name '*.vmdk*' ! -name '*.vdi*' ! -name '*.vhd*' ! -name '*ext4*' \
				! -name '*rootfs*' ! -name '*factory*' ! -name '*kernel*' \
				| sort | head -n1)"

			if [[ -n "${up_file}" ]]; then
				_copy_autoupdate_firmware "${up_file}" "${TARGET_FLAG}Legacy"
			else
				echo "未找到x86 legacy squashfs img.gz固件"
			fi
			if [[ -n "${efi_file}" ]]; then
				_copy_autoupdate_firmware "${efi_file}" "${TARGET_FLAG}UEFI"
			else
				echo "未找到x86 UEFI squashfs img.gz固件"
			fi
		;;
		*)
			up_file="$(find . -maxdepth 1 -type f \
				\( -name "*${TARGET_PROFILE}*sysupgrade*${FIRMWARE_SUFFIX}" \
				-o -name "*${TARGET_PROFILE}*squashfs*${FIRMWARE_SUFFIX}" \
				-o -name "*${TARGET_PROFILE}*combined*${FIRMWARE_SUFFIX}" \
				-o -name "*${TARGET_PROFILE}*sdcard*${FIRMWARE_SUFFIX}" \) \
				! -name '*.vmdk*' ! -name '*.vdi*' ! -name '*.vhd*' ! -name '*factory*' ! -name '*kernel*' \
				| sort | head -n1)"
			if [[ -n "${up_file}" ]]; then
				_copy_autoupdate_firmware "${up_file}" "${TARGET_FLAG}"
			else
				echo "没找到在线升级可用的${FIRMWARE_SUFFIX}格式固件，或者没适配该机型"
			fi
		;;
	esac

	echo -e "\n\033[0;32m远程更新固件\033[0m"
	find "${BIN_PATH}" -maxdepth 1 -type f -printf '%f\n' | sort
	cd "${HOME_PATH}" || return 1
}
