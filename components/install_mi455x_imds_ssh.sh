#!/bin/bash
set -ex

if [[ "${SKU:-}" != "MI455X" || "${TARGET_NODE_TYPE:-}" != "baremetal_1p" ]]; then
    exit 0
fi

install -d -m 0755 /usr/local/libexec

cat > /usr/local/libexec/azhpc-imds-ssh-keys.py <<'PYEOF'
#!/usr/bin/env python3
"""Fetch SSH public keys from Azure IMDS for specialized MI455X BMIv2 nodes."""

import argparse
import json
import os
import pwd
import re
import sys
import tempfile
import time
import urllib.error
import urllib.request

IMDS_PUBLIC_KEYS_URL = (
    "http://169.254.169.254/metadata/instance/compute/publicKeys"
    "?api-version=2021-02-01"
)
IMDS_INSTANCE_URL = (
    "http://169.254.169.254/metadata/instance?api-version=2023-11-15"
)

ALLOWED_KEY_PREFIXES = (
    "ssh-ed25519 ",
    "ssh-rsa ",
    "ecdsa-sha2-nistp256 ",
    "ecdsa-sha2-nistp384 ",
    "ecdsa-sha2-nistp521 ",
    "sk-ssh-ed25519@openssh.com ",
    "sk-ecdsa-sha2-nistp256@openssh.com ",
)
CONTROL_CHAR_RE = re.compile(r"[\x00-\x1f\x7f]")


def log(msg: str) -> None:
    print(f"azhpc-imds-ssh-keys: {msg}", flush=True)


def fetch_json(url: str, req_timeout: float) -> object:
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    req = urllib.request.Request(url, headers={"Metadata": "true"})
    with opener.open(req, timeout=req_timeout) as resp:
        body = resp.read().decode("utf-8", errors="replace").strip()
    if not body:
        return []
    parsed = json.loads(body)
    # Tolerate extra-quoted JSON strings observed on BMIv2 IMDS responses.
    if isinstance(parsed, str):
        inner = parsed.strip()
        if inner.startswith("[") or inner.startswith("{"):
            try:
                parsed = json.loads(inner)
            except json.JSONDecodeError:
                pass
    return parsed


def fetch_public_keys_payload(total_timeout: float, interval: float, req_timeout: float):
    deadline = time.monotonic() + total_timeout
    last_err = None
    attempt = 0

    while True:
        attempt += 1
        try:
            payload = fetch_json(IMDS_PUBLIC_KEYS_URL, req_timeout)
            if isinstance(payload, list):
                return payload
            if isinstance(payload, dict) and isinstance(payload.get("publicKeys"), list):
                return payload["publicKeys"]
            log(f"Unexpected publicKeys response type ({type(payload).__name__}); checking instance metadata")
        except urllib.error.HTTPError as err:
            last_err = err
            if err.code == 404:
                try:
                    inst = fetch_json(IMDS_INSTANCE_URL, req_timeout)
                    if isinstance(inst, dict):
                        pkeys = inst.get("compute", {}).get("publicKeys")
                        if isinstance(pkeys, list):
                            return pkeys
                        return []
                except Exception as fallback_err:
                    last_err = fallback_err
        except Exception as err:
            last_err = err

        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise RuntimeError(
                f"IMDS unreachable after {attempt} attempt(s): {last_err}"
            )
        time.sleep(min(interval, remaining))


def extract_valid_keys(entries) -> list[str]:
    if not isinstance(entries, list):
        return []

    seen = set()
    valid_keys = []

    for entry in entries:
        if isinstance(entry, dict):
            raw_path = str(entry.get("path") or "").strip().strip('"').strip("'")
            if raw_path and (raw_path == "/root" or raw_path.startswith("/root/")):
                log(f"Skipping disallowed root key path: {raw_path}")
                continue
            raw_data = entry.get("keyData")
        elif isinstance(entry, str):
            raw_data = entry
        else:
            continue

        if not isinstance(raw_data, str):
            continue

        cleaned_block = raw_data.strip()
        if len(cleaned_block) >= 2 and cleaned_block[0] == cleaned_block[-1] and cleaned_block[0] in ('"', "'"):
            cleaned_block = cleaned_block[1:-1]

        for line in cleaned_block.replace("\r\n", "\n").replace("\r", "\n").split("\n"):
            key = line.strip()
            if not key or key.startswith("#"):
                continue
            if len(key) >= 2 and key[0] == key[-1] and key[0] in ('"', "'"):
                key = key[1:-1].strip()
            if CONTROL_CHAR_RE.search(key):
                log("Skipping key line containing control characters")
                continue
            if not any(key.startswith(prefix) for prefix in ALLOWED_KEY_PREFIXES):
                log("Skipping unrecognized SSH key format")
                continue
            if key not in seen:
                seen.add(key)
                valid_keys.append(key)

    return valid_keys


def ensure_owned_dir(path: str, uid: int, gid: int, mode: int = 0o700) -> None:
    if os.path.islink(path):
        raise RuntimeError(f"Refusing to traverse symlink directory: {path}")
    if not os.path.exists(path):
        os.makedirs(path, mode=mode, exist_ok=True)
    elif not os.path.isdir(path):
        raise RuntimeError(f"Expected directory but found non-directory: {path}")
    os.chown(path, uid, gid)
    os.chmod(path, mode)


def install_keys(username: str, keys: list[str], dry_run: bool = False) -> None:
    pw = pwd.getpwnam(username)
    home = pw.pw_dir
    ssh_dir = os.path.join(home, ".ssh")
    keys_dir = os.path.join(ssh_dir, "authorized_keys.d")
    target = os.path.join(keys_dir, "imds")

    if dry_run:
        log(f"[dry-run] Would write {len(keys)} key(s) to {target} (owner={username})")
        for k in keys:
            print(k)
        return

    ensure_owned_dir(ssh_dir, pw.pw_uid, pw.pw_gid, 0o700)
    ensure_owned_dir(keys_dir, pw.pw_uid, pw.pw_gid, 0o700)

    if os.path.islink(target):
        raise RuntimeError(f"Refusing to overwrite symlink: {target}")

    if not keys:
        if os.path.exists(target):
            os.unlink(target)
            log(f"Removed {target} (IMDS returned zero SSH keys)")
        else:
            log("IMDS returned zero SSH keys; nothing to write")
        return

    fd, tmp_path = tempfile.mkstemp(prefix=".imds.", dir=keys_dir)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write("# Managed by azhpc-imds-ssh-keys.service — do not edit\n")
            for k in keys:
                fh.write(k + "\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.chown(tmp_path, pw.pw_uid, pw.pw_gid)
        os.chmod(tmp_path, 0o600)
        os.replace(tmp_path, target)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise

    log(f"Installed {len(keys)} SSH key(s) into {target}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--user", default="azhpcuser", help="Target local username")
    parser.add_argument("--timeout", type=float, default=60.0, help="Total IMDS wait timeout (seconds)")
    parser.add_argument("--interval", type=float, default=2.0, help="Retry interval (seconds)")
    parser.add_argument("--req-timeout", type=float, default=3.0, help="Per-request HTTP timeout (seconds)")
    parser.add_argument("--from-file", default=None, help="Read IMDS JSON payload from a local file (for testing)")
    parser.add_argument("--dry-run", action="store_true", help="Parse and print keys without writing files")
    args = parser.parse_args()

    try:
        if args.from_file:
            with open(args.from_file, "r", encoding="utf-8") as fh:
                raw = json.load(fh)
            if isinstance(raw, str):
                raw = json.loads(raw)
            if isinstance(raw, dict):
                entries = raw.get("compute", {}).get("publicKeys", raw.get("publicKeys", []))
            else:
                entries = raw
        else:
            entries = fetch_public_keys_payload(args.timeout, args.interval, args.req_timeout)
    except Exception as err:
        log(f"WARNING: {err}; leaving SSH keys unchanged so boot can proceed")
        return 0

    keys = extract_valid_keys(entries)
    install_keys(args.user, keys, dry_run=args.dry_run)
    return 0


if __name__ == "__main__":
    sys.exit(main())
PYEOF

chmod 0755 /usr/local/libexec/azhpc-imds-ssh-keys.py
python3 -m py_compile /usr/local/libexec/azhpc-imds-ssh-keys.py

install -d -m 0755 /etc/ssh/sshd_config.d
# Prefix with 10- so first-match OpenSSH directives override any 50-*/60-* cloud-init drop-ins.
cat > /etc/ssh/sshd_config.d/10-mi455x-imds-keys.conf <<'EOF'
AuthorizedKeysFile .ssh/authorized_keys .ssh/authorized_keys.d/imds
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
EOF
chmod 0644 /etc/ssh/sshd_config.d/10-mi455x-imds-keys.conf

sshd -t

cat > /etc/systemd/system/azhpc-ssh-host-keys.service <<'EOF'
[Unit]
Description=Regenerate missing OpenSSH host keys on first boot
ConditionPathExistsGlob=!/etc/ssh/ssh_host_*_key
Before=ssh.service ssh.socket
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/usr/bin/ssh-keygen -A
RemainAfterExit=yes
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 /etc/systemd/system/azhpc-ssh-host-keys.service

cat > /etc/systemd/system/azhpc-imds-ssh-keys.service <<'EOF'
[Unit]
Description=Fetch SSH authorized keys from Azure IMDS (MI455X BMIv2)
After=network-online.target systemd-networkd.service
Wants=network-online.target
Before=ssh.service ssh.socket

[Service]
Type=oneshot
ExecStart=/usr/local/libexec/azhpc-imds-ssh-keys.py --user azhpcuser
TimeoutStartSec=90
RemainAfterExit=yes
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 /etc/systemd/system/azhpc-imds-ssh-keys.service

systemctl daemon-reload
systemctl enable systemd-networkd-wait-online.service
systemctl enable azhpc-ssh-host-keys.service
systemctl enable azhpc-imds-ssh-keys.service
