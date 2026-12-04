#!/bin/bash
#================================================================================================
#
# This file is licensed under the terms of the GNU General Public
# License version 2. This program is licensed "as is" without any
# warranty of any kind, whether express or implied.
#
# This file is a part of the OpenWrt Image Builder workflow
# https://github.com/ophub/amlogic-s9xxx-openwrt
#
# Description: Build OpenWrt firmware using the official Image Builder
# Copyright (C) 2021~ https://github.com/unifreq/openwrt_packit
# Copyright (C) 2021~ https://github.com/ophub/amlogic-s9xxx-openwrt
# Copyright (C) 2021~ https://downloads.openwrt.org/releases
# Copyright (C) 2023~ https://downloads.immortalwrt.org/releases
#
# Download from: https://downloads.openwrt.org/releases
#                https://downloads.immortalwrt.org/releases
#
# Documentation: https://openwrt.org/docs/guide-user/additional-software/imagebuilder
#
# Command: ./config/imagebuilder/imagebuilder.sh <source:branch>
#          ./config/imagebuilder/imagebuilder.sh immortalwrt:23.05.7
#
# NOTE (23.05.x): ImmortalWrt 23.05 uses the Lua-based LuCI. The -js builds of
# luci-app-amlogic (and its luci-i18n-amlogic-zh-cn) target the JS-based LuCI
# (24.10+) and MUST NOT be baked into a 23.05 rootfs, otherwise `make image`
# fails at package_install (Error 255). By default this script does NOT embed
# luci-app-amlogic. Set EMBED_AMLOGIC=1 only if you provide a matching Lua-era
# ipk in config/imagebuilder/packages/.
#
#======================================== Functions list ========================================
#
# error_msg               : Output error message and abort
# download_imagebuilder   : Download and extract the OpenWrt Image Builder
# adjust_settings         : Adjust Image Builder .config settings
# custom_packages         : Download and add custom packages
# custom_config           : Load custom package configuration (add + remove)
# custom_files            : Add custom overlay files
# rebuild_firmware        : Build firmware using Image Builder
# custom_settings         : Apply post-build customizations
#
#================================ Set make environment variables ================================
#
make_path="${PWD}"
openwrt_dir="imagebuilder"
imagebuilder_path="${make_path}/${openwrt_dir}"
custom_files_path="${make_path}/config/imagebuilder/files"
custom_packages_path="${make_path}/config/imagebuilder/packages"
custom_config_file="${make_path}/config/imagebuilder/config"
output_path="${make_path}/output"
tmp_path="${imagebuilder_path}/tmp"
unpack_path="${tmp_path}/unpacked_rootfs"

# Whether to embed luci-app-amlogic. Default OFF for 23.05 (Lua LuCI).
EMBED_AMLOGIC="${EMBED_AMLOGIC:-0}"
# ImageBuilder PROFILE for armsr/armv8 (generic). Empty PROFILE breaks `make image`.
PROFILE_NAME="${PROFILE_NAME:-generic}"

STEPS="[\033[95m STEPS \033[0m]"
INFO="[\033[94m INFO \033[0m]"
SUCCESS="[\033[92m SUCCESS \033[0m]"
WARNING="[\033[93m WARNING \033[0m]"
ERROR="[\033[91m ERROR \033[0m]"
#
#================================================================================================

error_msg() {
    echo -e "${ERROR} ${1}"
    exit 1
}

# Downloading OpenWrt ImageBuilder
download_imagebuilder() {
    cd ${make_path}
    echo -e "${STEPS} Downloading OpenWrt ImageBuilder..."

    if [[ "${op_sourse}" == "immortalwrt" ]]; then
        download_url="downloads.immortalwrt.org"
    else
        download_url="downloads.openwrt.org"
    fi

    # 23.05.x ships .tar.xz; 24.10+ ships .tar.zst. Probe both so the script
    # keeps working if you later bump the branch.
    base="${op_sourse}-imagebuilder-${op_branch}-armsr-armv8.Linux-x86_64"
    download_file=""
    for ext in xz zst; do
        url="https://${download_url}/releases/${op_branch}/targets/armsr/armv8/${base}.tar.${ext}"
        if curl -fsSIL "${url}" | grep -qi "HTTP/.* 200"; then
            download_file="${url}"
            break
        fi
    done
    [[ -n "${download_file}" ]] || error_msg "ImageBuilder not found for [ ${op_sourse}:${op_branch} ]"
    echo -e "${INFO} Downloading: ${download_file}"

    curl -fsSOJL "${download_file}"
    [[ "${?}" -eq "0" ]] || error_msg "Failed to download: [ ${download_file} ]"

    # Clean any stale imagebuilder dir before extracting
    rm -rf "${openwrt_dir}" *-imagebuilder-* 2>/dev/null || true
    case "${download_file}" in
        *.tar.zst) tar --zstd -xf "${base}".tar.zst || tar -I zstd -xf "${base}".tar.zst ;;
        *.tar.xz)  tar -xJf "${base}".tar.xz ;;
        *)         error_msg "Unknown archive format: ${download_file}" ;;
    esac
    rm -f "${base}".tar.*
    sync
    mv -f *-imagebuilder-* "${openwrt_dir}" 2>/dev/null || true
    [[ -d "${imagebuilder_path}" ]] || error_msg "ImageBuilder directory not ready: ${imagebuilder_path}"

    echo -e "${INFO} [ ${make_path} ] directory contents: \n$(ls -lh . 2>/dev/null)"
}

# Adjust related files in the ImageBuilder directory
adjust_settings() {
    cd ${imagebuilder_path}
    echo -e "${STEPS} Adjusting ImageBuilder .config settings..."

    if [[ -s ".config" ]]; then
        sed -i "s|CONFIG_TARGET_ROOTFS_CPIOGZ=.*|# CONFIG_TARGET_ROOTFS_CPIOGZ is not set|g" .config
        sed -i "s|CONFIG_TARGET_ROOTFS_EXT4FS=.*|# CONFIG_TARGET_ROOTFS_EXT4FS is not set|g" .config
        sed -i "s|CONFIG_TARGET_ROOTFS_SQUASHFS=.*|# CONFIG_TARGET_ROOTFS_SQUASHFS is not set|g" .config
        sed -i "s|CONFIG_TARGET_IMAGES_GZIP=.*|# CONFIG_TARGET_IMAGES_GZIP is not set|g" .config
        # Make sure targz rootfs is enabled (this is what we actually consume)
        grep -q "^CONFIG_TARGET_ROOTFS_TARGZ=y" .config || echo "CONFIG_TARGET_ROOTFS_TARGZ=y" >> .config
    else
        echo -e "${INFO} [ ${imagebuilder_path} ] directory contents: \n$(ls -lh . 2>/dev/null)"
        error_msg "No .config file found in ImageBuilder."
    fi

    echo -e "${INFO} Available profiles:"
    make info 2>/dev/null | grep -iA2 "profile" | head -30 || true

    echo -e "${INFO} [ ${imagebuilder_path} ] directory contents: \n$(ls -lh . 2>/dev/null)"
}

# Add custom packages
custom_packages() {
    cd ${imagebuilder_path}
    echo -e "${STEPS} Handling custom packages..."

    [[ -d "packages" ]] || mkdir packages
    cd packages

    if [[ "${EMBED_AMLOGIC}" == "1" ]]; then
        echo -e "${WARNING} EMBED_AMLOGIC=1: you must place a Lua-era luci-app-amlogic*.ipk"
        echo -e "${WARNING} (NOT the -js build) into config/imagebuilder/packages/ yourself."
        # Copy locally provided ipk(s), if any
        if [[ -d "${custom_packages_path}" ]]; then
            cp -f "${custom_packages_path}"/*.ipk . 2>/dev/null || true
        fi
    else
        echo -e "${INFO} EMBED_AMLOGIC=0 -> not embedding luci-app-amlogic (correct for 23.05 Lua LuCI)."
        echo -e "${INFO} Install it at runtime instead: curl -fsSL git.io/luci-app-amlogic | bash"
    fi

    # Trim to the right package manager for this ImageBuilder
    if grep -q "CONFIG_USE_APK=y" ../.config; then
        echo -e "${INFO} APK-based ImageBuilder detected. Removing .ipk files..."
        rm -f *.ipk
    else
        echo -e "${INFO} OPKG-based ImageBuilder detected. Removing .apk files..."
        rm -f *.apk
    fi

    echo -e "${INFO} [ packages ] directory contents: \n$(ls -lh . 2>/dev/null)"
}

# Add custom packages, lib, theme, app and i18n, etc.
custom_config() {
    cd ${imagebuilder_path}
    echo -e "${STEPS} Loading custom package configuration..."

    config_list=""
    remove_list=""
    if [[ -s "${custom_config_file}" ]]; then
        config_list="$(sed -n 's/^CONFIG_PACKAGE_\(.*\)=y$/\1/p' "${custom_config_file}" | tr '\n' ' ')"
        remove_list="$(sed -n 's/^CONFIG_REMOVE_\(.*\)=y$/\1/p' "${custom_config_file}" | sed 's/^/-/' | tr '\n' ' ')"
        echo -e "${INFO} Custom add list: \n$(echo "${config_list}" | tr ' ' '\n')"
        [[ -n "${remove_list}" ]] && echo -e "${INFO} Custom remove list: \n$(echo "${remove_list}" | tr ' ' '\n')"
    else
        echo -e "${INFO} No custom configuration file found, skipped."
    fi
}

# Add custom files
custom_files() {
    cd ${imagebuilder_path}
    echo -e "${STEPS} Adding custom files..."

    if [[ -d "${custom_files_path}" ]]; then
        [[ -d "files" ]] || mkdir -p files
        cp -rf "${custom_files_path}"/* files 2>/dev/null || true
        echo -e "${INFO} [ files ] directory contents: \n$(ls -lh files/ 2>/dev/null)"
    else
        echo -e "${INFO} No custom files added, skipped."
    fi
}

# Rebuild OpenWrt firmware
rebuild_firmware() {
    cd ${imagebuilder_path}
    echo -e "${STEPS} Building OpenWrt firmware with Image Builder..."

    # Minimal base that is guaranteed to exist in the 23.05 armsr/armv8 repos.
    # luci-app-amlogic / luci-i18n-amlogic-zh-cn are intentionally NOT listed:
    # they are not in the official 23.05 feeds and break package_install.
    local amlogic_pkgs=""
    if [[ "${EMBED_AMLOGIC}" == "1" ]]; then
        amlogic_pkgs="luci-app-amlogic"
    fi

    my_packages="\
        base-files busybox ca-bundle block-mount \
        uhttpd uhttpd-mod-ubus \
        ppp ppp-mod-pppoe \
        wget-ssl uclient-fetch curl \
        zoneinfo-asia zoneinfo-core \
        \
        luci luci-base luci-compat \
        luci-lib-base luci-lib-ip luci-lib-ipkg luci-lib-jsonc luci-lib-nixio \
        luci-mod-admin-full luci-mod-network luci-mod-status luci-mod-system \
        luci-i18n-base-zh-cn \
        \
        ${amlogic_pkgs} \
        ${config_list} ${remove_list} \
        "

    echo -e "${INFO} PROFILE=${PROFILE_NAME}"
    echo -e "${INFO} PACKAGES=${my_packages}"

    make image PROFILE="${PROFILE_NAME}" PACKAGES="${my_packages}" FILES="files"
    local rc="${?}"
    # Fail fast instead of printing a fake "build completed"
    [[ "${rc}" -eq "0" ]] || error_msg "make image failed (exit ${rc}). See the 'Installing'/'Cannot satisfy' lines above."
    # Verify the artifact we actually need was produced
    ls bin/targets/*/*/*rootfs.tar.gz >/dev/null 2>&1 || error_msg "make image exited 0 but no rootfs.tar.gz produced."

    echo -e "${INFO} Firmware build completed. \n$(ls -lh bin/targets/*/*/ 2>/dev/null)"
}

# Custom settings after rebuild
custom_settings() {
    cd ${imagebuilder_path}
    echo -e "${STEPS} Applying post-build customizations..."

    [[ -d "${tmp_path}" ]] && rm -rf "${tmp_path:?}"/* || mkdir -p "${tmp_path}"
    [[ -d "${output_path}" ]] && rm -rf "${output_path:?}"/* || mkdir -p "${output_path}"

    original_archive="$(ls -1 bin/targets/*/*/*rootfs.tar.gz 2>/dev/null | head -n 1)"
    if [[ ! -f "${original_archive}" ]]; then
        error_msg "No rootfs.tar.gz archive found in build output."
    fi

    echo -e "${INFO} Found rootfs archive: ${original_archive}"
    original_filename="$(basename "${original_archive}")"
    mkdir -p "${unpack_path}"
    tar -xzpf "${original_archive}" -C "${unpack_path}"

    release_file="${unpack_path}/etc/openwrt_release"
    if [[ -f "${release_file}" ]]; then
        echo -e "${INFO} Updating etc/openwrt_release..."
        {
            echo "DISTRIB_SOURCEREPO='github.com/${op_sourse}/${op_sourse}'"
            echo "DISTRIB_SOURCECODE='${op_sourse}'"
            echo "DISTRIB_SOURCEBRANCH='${op_branch}'"
        } >>"${release_file}"
    else
        error_msg "${release_file} not found."
    fi

    echo -e "${INFO} Repacking into ${original_filename}..."
    (cd "${unpack_path}" && tar --numeric-owner --owner=0 --group=0 -czpf "${tmp_path}/${original_filename}" ./)
    mv -f "${tmp_path}/${original_filename}" "${output_path}/"
    cp -f .config "${output_path}/config" || true

    # Keep the targz only; drop bulky image artifacts we do not consume
    rm -f bin/targets/*/*/*.img* bin/targets/*/*/*combined* 2>/dev/null || true

    cd ${make_path}
    rm -rf "${imagebuilder_path}"
    echo -e "${INFO} [ ${output_path} ] directory contents: \n$(ls -lh ${output_path}/ 2>/dev/null)"
    echo -e "${INFO} Post-build customizations applied successfully."
}

#================================================================================================
# Entrypoint
#================================================================================================
echo -e "${STEPS} Welcome to the OpenWrt Image Builder."
[[ -x "${0}" ]] || error_msg "Please grant execution permission: [ chmod +x ${0} ]"
[[ -n "${1}" ]] && error_msg "Please specify the OpenWrt source and branch, e.g. [ ${0} immortalwrt:23.05.7 ]"
[[ "${1}" =~ ^[A-Za-z0-9._-]+:[A-Za-z0-9._-]+$ ]] || error_msg "Invalid parameter format. Expected <source:branch>, e.g. immortalwrt:23.05.7"
op_sourse="${1%:*}"
op_branch="${1#*:}"
echo -e "${INFO} Working directory: [ ${PWD} ]"
echo -e "${INFO} Source: [ ${op_sourse} ], Branch: [ ${op_branch} ]"
echo -e "${INFO} EMBED_AMLOGIC: [ ${EMBED_AMLOGIC} ], PROFILE: [ ${PROFILE_NAME} ]"
echo -e "${INFO} Server disk usage before build: \n$(df -hT ${make_path}) \n"

download_imagebuilder
adjust_settings
custom_packages
custom_config
custom_files
rebuild_firmware
custom_settings

echo -e "${SUCCESS} OpenWrt Image Builder completed successfully."
echo -e "${INFO} Server disk usage after build: \n$(df -hT ${make_path}) \n"
