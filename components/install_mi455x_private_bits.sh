#!/bin/bash
set -euo pipefail

source "${UTILS_DIR}/utilities.sh"

bundle="$TOP_DIR/internal_bits/mi455x"
debs_dir="$bundle/debs"
dkms_dir="$bundle/dkms"

if [[ -d "$dkms_dir" ]]; then
    mkdir -p /etc/dkms
    cp -a "$dkms_dir/." /etc/dkms/
fi

shopt -s nullglob
packages=("$debs_dir"/*.deb)
if (( ${#packages[@]} == 0 )); then
    echo "ERROR: No .deb packages found in $debs_dir" >&2
    exit 1
fi

apt-get update
if ! apt-get install -y "linux-headers-$(uname -r)" dkms rdma-core libibverbs-dev librdmacm-dev "${packages[@]}"; then
    for build_log in /var/lib/dkms/*/*/build/make.log; do
        if [[ -f "$build_log" ]]; then
            echo "--- $build_log ---" >&2
            tail -n 100 "$build_log" >&2
        fi
    done
    exit 1
fi

# Verify every DKMS module shipped by the private .deb packages built for the running kernel.
declare -A dkms_modules=()
for deb in "${packages[@]}"; do
    pkg_name=$(dpkg-deb -f "$deb" Package)
    while IFS= read -r dkms_conf; do
        [[ -f "$dkms_conf" ]] || continue
        module_name=$(awk -F= '/^[[:space:]]*PACKAGE_NAME=/ {
            val = $2
            sub(/[[:space:]]*#.*/, "", val)
            gsub(/^[[:space:]]*["\047]?|["\047]?[[:space:]]*$/, "", val)
            print val
            exit
        }' "$dkms_conf")
        if [[ -z "$module_name" ]]; then
            echo "ERROR: Could not parse PACKAGE_NAME from $dkms_conf (package $pkg_name)" >&2
            exit 1
        fi
        dkms_modules["$module_name"]=1
    done < <(dpkg-query -L "$pkg_name" | grep -E '^/usr/src/[^/]+/dkms\.conf$' || true)
done

if (( ${#dkms_modules[@]} > 0 )); then
    mapfile -t sorted_dkms_modules < <(printf '%s\n' "${!dkms_modules[@]}" | LC_ALL=C sort)
    check_dkms_status "${sorted_dkms_modules[@]}"
fi

if dpkg-query -W -f='${Status}\n' ionic-dkms 2>/dev/null | grep -q "install ok installed"; then
    modinfo -k "$(uname -r)" ionic_rdma >/dev/null
    write_component_version AINIC "$(dpkg-query -W -f='${Version}' ionic-dkms)"
fi

if dpkg-query -W -f='${Status}\n' amdgpu-dkms 2>/dev/null | grep -q "install ok installed"; then
    write_component_version AMDGPU "$(dpkg-query -W -f='${Version}' amdgpu-dkms)"
fi
