#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
UPGRADE_SH="${ROOT_DIR}/common/upgrade.sh"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT

extract_python_block() {
  local marker="$1" end="$2"
  awk -v marker="${marker}" -v end="${end}" '
    index($0, marker) {
      in_block=1
      rest=substr($0, index($0, marker) + length(marker))
      if (rest != "") {
        gsub(/\\t/, "\t", rest)
        print rest
      }
      next
    }
    in_block && $0 == end { exit }
    in_block {
      gsub(/\\t/, "\t")
      print
    }
  ' "${UPGRADE_SH}"
}

grep -q '# DATOUT_NORMALIZE_DISTRIB_TARGET' "${UPGRADE_SH}"
grep -q '# DATOUT_RUNTIME_BOOT_FLAG' "${UPGRADE_SH}"
grep -q '# DATOUT_X86_ASSET_GUARD' "${UPGRADE_SH}"
grep -q 'AutoBuild-${OP_REPO}-${TARGET_PROFILE}-${TARGET_FLAG}-' "${UPGRADE_SH}"

target_parse_block="$(extract_python_block "target_parse = r'''" "'''")"
x86_match_block="$(extract_python_block "x86_exact = '''" "'''")"
cloud_guard_block="$(extract_python_block "cloud_guard = '''" "'''")"
[[ -n "${target_parse_block}" && -n "${x86_match_block}" && -n "${cloud_guard_block}" ]] || {
  echo 'Unable to extract production AutoUpdate patch blocks' >&2
  exit 1
}

autoupdate_fixture="${WORK_DIR}/autoupdate"
{
  cat <<'FIXTURE'
#!/bin/bash
Github_API="https://api.github.com/repos/${Firmware_Author}/releases/latest"
Proxy_Type="All"
function LOGGER() { :; }
function ECHO() { :; }
function GET_VARIABLE() {
  [[ "$1" == "DISTRIB_TARGET" ]] || return 1
  printf '%s\n' "${FIXTURE_DISTRIB_TARGET:-'x86/64'}"
}
function LOAD_VARIABLE() {
FIXTURE
  printf '%s\n' "${target_parse_block}"
  cat <<'FIXTURE'
}
function GET_FW_INFO() {
FIXTURE
  printf '%s\n' "${x86_match_block}"
  cat <<'FIXTURE'
  Result="$(awk -v field="$1" '{print $field}' <<< "${Info}")"
  echo "${Result}"
}
function UPGRADE() {
  CLOUD_FW_Name=$(GET_FW_INFO 1)
  CLOUD_FW_Format=$(GET_FW_INFO 2)
  CLOUD_FW_Size=$(GET_FW_INFO 7)
  CLOUD_FW_Url=$(GET_FW_INFO 8)
FIXTURE
  printf '%s\n' "${cloud_guard_block}"
  cat <<'FIXTURE'
    ECHO r "没有找到匹配的固件或下载地址"
    exit 1
  }
}
FIXTURE
} > "${autoupdate_fixture}"

# Redirect only hardware-specific paths to fixtures. The production code itself is unchanged.
sed -i \
  -e "s@/sys/firmware/efi@${WORK_DIR}/fake-efi@g" \
  -e "s@/sys/class/block/@${WORK_DIR}/fake-class-block/@g" \
  -e "s@/proc/cmdline@${WORK_DIR}/fake-cmdline@g" \
  "${autoupdate_fixture}"
bash -n "${autoupdate_fixture}"

mkdir -p "${WORK_DIR}/bin" \
  "${WORK_DIR}/fake-bus/sda/sda1" \
  "${WORK_DIR}/fake-bus/sda/sda2" \
  "${WORK_DIR}/fake-class-block"
printf 'root=PARTUUID=11111111-02\n' > "${WORK_DIR}/fake-cmdline"
printf 'PARTUUID=11111111-02\n' > "${WORK_DIR}/fake-bus/sda/sda2/uevent"
printf '1\n' > "${WORK_DIR}/fake-bus/sda/sda1/partition"
ln -s "${WORK_DIR}/fake-bus/sda/sda2" "${WORK_DIR}/fake-class-block/sda2"
cat > "${WORK_DIR}/bin/blkid" <<'MOCK_BLKID'
#!/bin/sh
printf '%s\n' "${FAKE_BOOTFS:-ext4}"
MOCK_BLKID
chmod +x "${WORK_DIR}/bin/blkid"

# Regression for the real /etc/openwrt_release format: the value is quoted.
# The old tests hard-coded TARGET_BOARD=x86 and therefore missed this failure.
mkdir -p "${WORK_DIR}/fake-efi"
printf '#!/bin/sh\nexit 1\n' > "${WORK_DIR}/bin/dmesg"
chmod +x "${WORK_DIR}/bin/dmesg"
for raw_target in "'x86/64'" '"x86/64"' "' x86 / 64 '" 'x86/64'; do
  FIXTURE_DISTRIB_TARGET="${raw_target}" PATH="${WORK_DIR}/bin:${PATH}" \
    bash -c '
      source "$1"
      TARGET_FLAG=LedeLegacy
      LOAD_VARIABLE
      [[ "$DISTRIB_TARGET" == "x86/64" ]]
      [[ "$TARGET_BOARD" == "x86" ]]
      [[ "$TARGET_SUBTARGET" == "64" ]]
      [[ "$TARGET_FLAG" == "LedeUEFI" ]]
    ' _ "${autoupdate_fixture}"
done

# Non-x86 targets are normalized too, but do not receive an x86 boot suffix.
FIXTURE_DISTRIB_TARGET="'mediatek / filogic'" PATH="${WORK_DIR}/bin:${PATH}" \
  bash -c '
    source "$1"
    TARGET_FLAG=Immortalwrt
    LOAD_VARIABLE
    [[ "$DISTRIB_TARGET" == "mediatek/filogic" ]]
    [[ "$TARGET_BOARD" == "mediatek" ]]
    [[ "$TARGET_SUBTARGET" == "filogic" ]]
    [[ "$TARGET_FLAG" == "Immortalwrt" ]]
  ' _ "${autoupdate_fixture}"

# A malformed target must stop before it can fall through to generic matching.
set +e
FIXTURE_DISTRIB_TARGET="'x86'" PATH="${WORK_DIR}/bin:${PATH}" \
  bash -c 'source "$1"; TARGET_FLAG=Lede; LOAD_VARIABLE; echo WRONG_SUCCESS' _ "${autoupdate_fixture}" \
  > "${WORK_DIR}/invalid-target.out" 2>&1
result=$?
set -e
[[ "${result}" == 2 ]] && ! grep -q 'WRONG_SUCCESS' "${WORK_DIR}/invalid-target.out" || {
  echo "Malformed DISTRIB_TARGET was not rejected (exit ${result})" >&2
  exit 1
}

# UEFI: sysfs is the primary boot-mode signal.
rmdir "${WORK_DIR}/fake-efi"
mkdir -p "${WORK_DIR}/fake-efi"
FIXTURE_DISTRIB_TARGET="'x86/64'" PATH="${WORK_DIR}/bin:${PATH}" \
  bash -c 'source "$1"; TARGET_FLAG=ImmortalwrtLegacy; LOAD_VARIABLE; test "$TARGET_FLAG" = ImmortalwrtUEFI' _ "${autoupdate_fixture}"
rmdir "${WORK_DIR}/fake-efi"

# UEFI: an EFI boot message is accepted when the sysfs interface is unavailable.
printf '#!/bin/sh\necho "[    0.000] efi: EFI v2.70"\n' > "${WORK_DIR}/bin/dmesg"
FIXTURE_DISTRIB_TARGET='"x86/64"' PATH="${WORK_DIR}/bin:${PATH}" \
  bash -c 'source "$1"; TARGET_FLAG=LedeLegacy; LOAD_VARIABLE; test "$TARGET_FLAG" = LedeUEFI' _ "${autoupdate_fixture}"

# Legacy: require kernel log plus an ext4 partition-1 layout, not just missing EFI sysfs.
printf '#!/bin/sh\necho "[    0.000] Linux version 6.6.1"\n' > "${WORK_DIR}/bin/dmesg"
FIXTURE_DISTRIB_TARGET="'x86/64'" PATH="${WORK_DIR}/bin:${PATH}" \
  bash -c 'source "$1"; TARGET_FLAG=LedeUEFI; LOAD_VARIABLE; test "$TARGET_FLAG" = LedeLegacy' _ "${autoupdate_fixture}"
FIXTURE_DISTRIB_TARGET="'x86/64'" PATH="${WORK_DIR}/bin:${PATH}" \
  bash -c 'source "$1"; TARGET_FLAG=ImmortalwrtUEFI; LOAD_VARIABLE; test "$TARGET_FLAG" = ImmortalwrtLegacy' _ "${autoupdate_fixture}"

# A UEFI-style FAT boot partition without EFI sysfs must never be classified as Legacy.
set +e
FAKE_BOOTFS=vfat FIXTURE_DISTRIB_TARGET="'x86/64'" PATH="${WORK_DIR}/bin:${PATH}" \
  bash -c 'source "$1"; TARGET_FLAG=LedeUEFI; LOAD_VARIABLE; echo WRONG_SUCCESS' _ "${autoupdate_fixture}" \
  > "${WORK_DIR}/bad-layout.out" 2>&1
result=$?
set -e
[[ "${result}" == 2 ]] && ! grep -q 'WRONG_SUCCESS' "${WORK_DIR}/bad-layout.out" || {
  echo "UEFI-style boot partition wrongly accepted as Legacy (exit ${result})" >&2
  exit 1
}

# Missing or unusable partition evidence must stop the upgrade too.
printf 'root=PARTUUID=nonexistent-02\n' > "${WORK_DIR}/fake-cmdline"
set +e
FIXTURE_DISTRIB_TARGET="'x86/64'" PATH="${WORK_DIR}/bin:${PATH}" \
  bash -c 'source "$1"; TARGET_FLAG=LedeLegacy; LOAD_VARIABLE; echo WRONG_SUCCESS' _ "${autoupdate_fixture}" \
  > "${WORK_DIR}/missing-root.out" 2>&1
result=$?
set -e
[[ "${result}" == 2 ]] && ! grep -q 'WRONG_SUCCESS' "${WORK_DIR}/missing-root.out" || {
  echo "Missing root-partition evidence wrongly accepted as Legacy (exit ${result})" >&2
  exit 1
}
printf 'root=PARTUUID=11111111-02\n' > "${WORK_DIR}/fake-cmdline"

# Unknown mode: failed/restricted dmesg, empty logs, or truncated logs must stop.
for dmesg_fixture in 'exit 1' 'exit 0' 'echo "[1234.00] ordinary driver message"'; do
  printf '#!/bin/sh\n%s\n' "${dmesg_fixture}" > "${WORK_DIR}/bin/dmesg"
  set +e
  FIXTURE_DISTRIB_TARGET="'x86/64'" PATH="${WORK_DIR}/bin:${PATH}" \
    bash -c 'source "$1"; TARGET_FLAG=LedeLegacy; LOAD_VARIABLE; echo WRONG_SUCCESS' _ "${autoupdate_fixture}" \
    > "${WORK_DIR}/unknown-mode.out" 2>&1
  result=$?
  set -e
  if [[ "${result}" != 2 ]] || grep -q 'WRONG_SUCCESS' "${WORK_DIR}/unknown-mode.out"; then
    echo "Unrecognized boot mode did not abort safely: ${dmesg_fixture}, exit ${result}" >&2
    exit 1
  fi
done

# Asset matching: Legacy is deliberately newer. UEFI must still select only UEFI.
cat > "${WORK_DIR}/api" <<'API'
AutoBuild-Openwrt-Auto-x86-64-LedeLegacy-R24.10.5-1795508906-aaaaa.img.gz img.gz 0 aaaaa R24.10.5-1795508906 202611301500 100 https://example.invalid/legacy
AutoBuild-Openwrt-Auto-x86-64-LedeUEFI-R24.10.5-1795508906-bbbbb.img.gz img.gz 0 bbbbb R24.10.5-1795508906 202611291500 100 https://example.invalid/uefi
AutoBuild-Openwrt-Auto-x86-64-ImmortalwrtLegacy-R24.10.5-1795508906-ccccc.img.gz img.gz 0 ccccc R24.10.5-1795508906 202611301600 100 https://example.invalid/legacy
AutoBuild-Openwrt-Auto-x86-64-ImmortalwrtUEFI-R24.10.5-1795508906-ddddd.img.gz img.gz 0 ddddd R24.10.5-1795508906 202611291600 100 https://example.invalid/uefi
API
mkdir -p "${WORK_DIR}/fake-efi"
printf '#!/bin/sh\nexit 1\n' > "${WORK_DIR}/bin/dmesg"
for base_flag in Lede Immortalwrt; do
  FIXTURE_DISTRIB_TARGET="'x86/64'" PATH="${WORK_DIR}/bin:${PATH}" \
    bash -c '
      source "$1"
      TARGET_FLAG="$2"
      TARGET_PROFILE=x86-64
      OP_REPO=Openwrt-Auto
      API_File="$3"
      LOAD_VARIABLE
      selected="$(GET_FW_INFO 1)"
      [[ "$selected" == "AutoBuild-Openwrt-Auto-x86-64-${TARGET_FLAG}-"* ]]
      [[ "$selected" == *UEFI* ]]
    ' _ "${autoupdate_fixture}" "${base_flag}" "${WORK_DIR}/api"
done

# If the release has only a Legacy image, the UEFI device must refuse it.
cat > "${WORK_DIR}/legacy-only-api" <<'API'
AutoBuild-Openwrt-Auto-x86-64-LedeLegacy-R24.10.5-1795508906-aaaaa.img.gz img.gz 0 aaaaa R24.10.5-1795508906 202611301500 100 https://example.invalid/legacy
API
set +e
FIXTURE_DISTRIB_TARGET="'x86/64'" PATH="${WORK_DIR}/bin:${PATH}" \
  bash -c 'source "$1"; TARGET_FLAG=Lede; TARGET_PROFILE=x86-64; OP_REPO=Openwrt-Auto; API_File="$2"; LOAD_VARIABLE; UPGRADE; echo WRONG_SUCCESS' \
  _ "${autoupdate_fixture}" "${WORK_DIR}/legacy-only-api" > "${WORK_DIR}/missing-uefi.out" 2>&1
result=$?
set -e
[[ "${result}" == 2 ]] && ! grep -q 'WRONG_SUCCESS' "${WORK_DIR}/missing-uefi.out" || {
  echo "x86 selection failed to reject missing UEFI asset (exit ${result})" >&2
  exit 1
}

# Independently exercise the final guard with deliberately wrong metadata.
set +e
FIXTURE_DISTRIB_TARGET="'x86/64'" PATH="${WORK_DIR}/bin:${PATH}" \
  bash -c '
    source "$1"
    TARGET_FLAG=Lede
    TARGET_PROFILE=x86-64
    OP_REPO=Openwrt-Auto
    LOAD_VARIABLE
    GET_FW_INFO() {
      if [[ "$1" == 1 ]]; then
        echo "AutoBuild-Openwrt-Auto-x86-64-LedeLegacy-R24.10.5-1795508906-aaaaa.img.gz"
      elif [[ "$1" == 8 ]]; then
        echo "https://example.invalid/legacy"
      fi
    }
    UPGRADE
    echo WRONG_SUCCESS
  ' _ "${autoupdate_fixture}" > "${WORK_DIR}/wrong-asset.out" 2>&1
result=$?
set -e
[[ "${result}" == 2 ]] && ! grep -q 'WRONG_SUCCESS' "${WORK_DIR}/wrong-asset.out" || {
  echo "x86 final asset guard accepted a Legacy image on UEFI (exit ${result})" >&2
  exit 1
}

echo 'AutoUpdate x86 target parsing, UEFI/Legacy selection and asset guard: OK'
