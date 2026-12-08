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

if dpkg-query -W -f='${Status}\n' ionic-dkms 2>/dev/null | grep -q "install ok installed"; then
    check_dkms_status ionic
    modinfo -k "$(uname -r)" ionic_rdma >/dev/null
    write_component_version AINIC "$(dpkg-query -W -f='${Version}' ionic-dkms)"
fi

if dpkg-query -W -f='${Status}\n' amdgpu-dkms 2>/dev/null | grep -q "install ok installed"; then
    check_dkms_status amdgpu
    write_component_version AMDGPU "$(dpkg-query -W -f='${Version}' amdgpu-dkms)"
fi
