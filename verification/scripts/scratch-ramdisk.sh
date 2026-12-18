#!/usr/bin/env bash
# Disposable RAM-backed scratch volume for model checking.
#
# WHY: TLC's fingerprint set and state queue are pure intermediates that it
# writes and re-reads continuously; on the large configurations they are
# the dominant I/O cost.  This machine has 128 GB, so they belong in RAM.
# Nothing durable is ever placed here -- models, ledgers and counterexamples
# stay on disk, under git.  A power cut loses only work that would have to
# be re-run anyway.
#
# Measured 2026-08-20 on this machine: 10.5 GB/s sequential write.
#
# USAGE
#   scratch-ramdisk.sh create [gigabytes]     # default 24
#   scratch-ramdisk.sh path                   # print mount point, or fail
#   scratch-ramdisk.sh destroy
#
# PLATFORM NOTE: `hdiutil attach -nomount` pads its output with trailing
# whitespace; using it unquoted or untrimmed yields "Unable to find disk
# for /dev/diskN   " (observed 2026-08-20).  Always pipe through tr -d.
set -euo pipefail

VOLUME_NAME="${ASHDB_SCRATCH_VOLUME_NAME:-ashdb-verification-scratch}"
MOUNT_POINT="/Volumes/${VOLUME_NAME}"
BLOCKS_PER_GIGABYTE=2097152 # 512-byte sectors

case "${1:-}" in
    create)
        gigabytes="${2:-24}"
        if [[ -d "${MOUNT_POINT}" ]]; then
            echo "scratch-ramdisk: already mounted at ${MOUNT_POINT}" >&2
            echo "${MOUNT_POINT}"
            exit 0
        fi
        blocks=$((gigabytes * BLOCKS_PER_GIGABYTE))
        device="$(hdiutil attach -nomount "ram://${blocks}" | tr -d '[:space:]')"
        [[ -n "${device}" ]] || {
            echo "scratch-ramdisk: hdiutil returned no device" >&2
            exit 1
        }
        if ! diskutil erasevolume HFS+ "${VOLUME_NAME}" "${device}" >/dev/null; then
            hdiutil detach "${device}" >/dev/null 2>&1 || true
            echo "scratch-ramdisk: erasevolume failed on ${device}" >&2
            exit 1
        fi
        # Assert the thing actually exists and is writable, rather than
        # trusting the exit codes above.
        probe="${MOUNT_POINT}/.write-probe"
        if ! printf 'probe\n' >"${probe}"; then
            echo "scratch-ramdisk: ${MOUNT_POINT} is not writable" >&2
            exit 1
        fi
        rm -f "${probe}"
        printf 'scratch-ramdisk: %s GiB at %s (device %s)\n' "${gigabytes}" "${MOUNT_POINT}" "${device}" >&2
        echo "${MOUNT_POINT}"
        ;;
    path)
        [[ -d "${MOUNT_POINT}" ]] || {
            echo "scratch-ramdisk: not mounted; run 'create' first" >&2
            exit 1
        }
        echo "${MOUNT_POINT}"
        ;;
    destroy)
        [[ -d "${MOUNT_POINT}" ]] || {
            echo "scratch-ramdisk: not mounted" >&2
            exit 0
        }
        device="$(df "${MOUNT_POINT}" | awk 'NR == 2 { print $1 }')"
        hdiutil detach "${device}"
        ;;
    *)
        sed -n '2,22p' "$0" >&2
        exit 2
        ;;
esac
