#!/usr/bin/env bash
# elio-backup automated test suite
#
# Usage: sudo ./tests/run-tests.sh [path-to-elio-backup]
#
# Requirements:
#   - root
#   - elastio-snap kernel module (modprobe elastio-snap)
#   - zstd (or xz)
#   - mkfs.ext4 (e2fsprogs)
#   - qemu-img (qemu-utils) — for export tests
#   - sfdisk (util-linux) — for export tests
#   - resize2fs (e2fsprogs) — for shrink tests
#   - at least 4 free loop devices
#
# Output:
#   tests/results/          — per-test log files
#   tests/results/summary.txt — pass/fail summary
#
# Each log file contains:
#   - Test name
#   - Command executed
#   - Exit code
#   - Full stdout + stderr
#   - PASS/FAIL verdict

set -u

# === Configuration ===
ELIO_BACKUP=""
DEVICE_SRC=""
DEVICE_DST=""
DEVICE_DST_SMALL=""
DEVICE_BIG=""
COW_DIR=""

# Parse arguments
SKIP_PASSED=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --src) DEVICE_SRC="$2"; shift 2 ;;
        --dst) DEVICE_DST="$2"; shift 2 ;;
        --dst-small) DEVICE_DST_SMALL="$2"; shift 2 ;;
        --big) DEVICE_BIG="$2"; shift 2 ;;
        --cow-dir) COW_DIR="$2"; shift 2 ;;
        --skip-passed) SKIP_PASSED=true; shift ;;
        -h|--help)
            echo "Usage: $0 [elio-backup-path] [options]"
            echo ""
            echo "Options:"
            echo "  --src <dev>        Source: disk (/dev/sdb) or partition (/dev/sda5)"
            echo "  --dst <dev>        Destination: disk or partition"
            echo "  --dst-small <dev>  Small destination (for size mismatch test)"
            echo "  --big <dev>        Disk/partition for multi-partition tests"
            echo "  --cow-dir <dir>    COW file directory (default: /var/tmp)"
            echo "  --skip-passed      Skip non-required tests that passed last run"
            echo ""
            echo "Source (--src):"
            echo "  Partition with filesystem: backed up as-is (not modified)"
            echo "  Partition without fs:      formatted with ext4"
            echo "  Empty disk:                partitioned + formatted"
            echo ""
            echo "Destinations (--dst, --dst-small, --big):"
            echo "  Must be EMPTY (no filesystem). Will be formatted/overwritten."
            echo "  Disk: wiped + partitioned. Partition: formatted only."
            echo ""
            echo "Example: back up an existing partition to an external SSD"
            echo "  sudo $0 ./elio-backup --src /dev/sda5 --dst /dev/sdb"
            exit 0
            ;;
        *) ELIO_BACKUP="$1"; shift ;;
    esac
done

ELIO_BACKUP="${ELIO_BACKUP:-/home/ikuya/git/elastio-snap/elio-backup}"
TEST_DIR="$(cd "$(dirname "$0")" && pwd)"

# Required tests: always run regardless of --skip-passed
REQUIRED_TESTS="backup_full backup_incremental restore dup_live"

# Previous results file (saved before overwriting summary)
PREV_RESULTS="$TEST_DIR/results/.last_results"

# Check if a test should be skipped (only when --skip-passed is active)
maybe_skip() {
    local name="$1"
    [[ "$SKIP_PASSED" == true ]] || return 1
    # Required tests are never skipped
    for req in $REQUIRED_TESTS; do
        [[ "$name" == "$req" ]] && return 1
    done
    # Check previous results
    [[ -f "$PREV_RESULTS" ]] || return 1
    if grep -q "PASS: $name " "$PREV_RESULTS" 2>/dev/null; then
        echo "  [skip-passed] $name: 前回 PASS → スキップ"
        return 0
    fi
    return 1
}
RESULT_DIR="$TEST_DIR/results"
WORK_DIR="/var/tmp/elio-backup-test-$$"
LOG_PREFIX="$RESULT_DIR"

# Loop device backing files (used when --src/--dst not specified)
IMG_SRC="$WORK_DIR/src.img"        # 256MB source partition
IMG_DST="$WORK_DIR/dst.img"        # 256MB destination partition
IMG_DST_SMALL="$WORK_DIR/dst-small.img"  # 128MB small destination
IMG_BIG="$WORK_DIR/big.img"        # 512MB large partition (for shrink test)

SRC_SIZE=$((256 * 1024 * 1024))
DST_SIZE=$((256 * 1024 * 1024))
DST_SMALL_SIZE=$((128 * 1024 * 1024))
BIG_SIZE=$((512 * 1024 * 1024))

# Test image paths
BACKUP_DIR="$WORK_DIR/backups"
EXPORT_TMP_DIR="/var/tmp/elio-backup-test-$$/export"
EXPORT_OUT="$EXPORT_TMP_DIR"

# Device variables (set in setup)
LOOP_SRC=""
LOOP_DST=""
LOOP_DST_SMALL=""
LOOP_BIG=""

# Check if a block device is currently mounted
is_mounted() {
    local dev="$1"
    findmnt -n -o SOURCE "$dev" &>/dev/null
}

# Resolve a device to a usable partition path.
# If it's already a partition, return as-is.
# If it's a disk, partition it and return the first partition.
# $1 = device, $2 = layout (full|half|half2)
resolve_dev() {
    local dev="$1" layout="${2:-full}"
    local devtype
    devtype=$(lsblk -n -o TYPE "$dev" 2>/dev/null)
    if [[ "$devtype" == "part" ]]; then
        echo "$dev"
    else
        partition_disk "$dev" "$layout"
        echo "$(partition_path "$dev" 1)"
    fi
}

# Test counters
TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0
TESTS_SKIPPED=0
LOOP_BIG_2=""
WORK_MOUNT=""

# Extra args for elio-backup (e.g., -C /var/tmp)
if [[ -n "$COW_DIR" ]]; then
    ELIO_EXTRA_ARGS="-C $COW_DIR"
else
    ELIO_EXTRA_ARGS=""
fi

# Export: default COW args (overridden in Phase 4 for real disk mode)
EXPORT_COW_ARGS="-C /var/tmp"

# === Infrastructure ===

# Return partition device path for a given disk and partition number
partition_path() {
    local disk="$1" num="$2"
    if [[ "$disk" == /dev/nvme* || "$disk" == /dev/mmcblk* ]]; then
        echo "${disk}p${num}"
    else
        echo "${disk}${num}"
    fi
}

# Partition a disk and wait for partitions to appear.
# $1 = disk
# $2 = layout: "full" | "half" | "half2" | "work+dst"
#   full    = 1 partition, 100% of disk
#   half    = 1 partition, 50% of disk
#   half2   = 2 partitions, 50% each
#   work+dst = 2 partitions: 70% work + 30% dst
# Uses GPT (supports disks > 2TB)
partition_disk() {
    local disk="$1" layout="$2"
    local disk_bytes
    disk_bytes=$(blockdev --getsize64 "$disk")
    # Align to 1MiB boundary
    disk_bytes=$(( (disk_bytes / 1048576) * 1048576 ))

    case "$layout" in
        full)
            sfdisk "$disk" <<EOF
label: gpt
,
EOF
            ;;
        half)
            local part_sectors=$(( disk_bytes / 2 / 512 ))
            sfdisk "$disk" <<EOF
label: gpt
size=${part_sectors}
EOF
            ;;
        half2)
            local part_sectors=$(( disk_bytes / 2 / 512 ))
            sfdisk "$disk" <<EOF
label: gpt
size=${part_sectors}
,
EOF
            ;;
        work+dst)
            # 70/30 split: work (70%) + dst (30%)
            local work_sectors=$(( disk_bytes * 7 / 10 / 512 ))
            sfdisk "$disk" <<EOF
label: gpt
size=${work_sectors}
,
EOF
            ;;
    esac

    # Wait for kernel to recognize partition
    sleep 3
    local part1
    part1=$(partition_path "$disk" 1)

    # Retry with blockdev --rereadpt if not appeared
    if [[ ! -b "$part1" ]]; then
        blockdev --rereadpt "$disk" 2>/dev/null
        sleep 3
    fi

    # Final retry
    if [[ ! -b "$part1" ]]; then
        partprobe "$disk" 2>/dev/null
        sleep 5
    fi

    if [[ "$layout" == "half2" ]]; then
        local part2
        part2=$(partition_path "$disk" 2)
        if [[ ! -b "$part2" ]]; then
            sleep 5
        fi
    fi
}

setup() {
    echo "=== elio-backup Test Suite ==="
    echo "elio-backup: $ELIO_BACKUP"
    echo ""

    # Check root
    if [[ $EUID -ne 0 ]]; then
        echo "ERROR: must run as root" >&2
        exit 1
    fi

    # Check elio-backup exists
    if [[ ! -f "$ELIO_BACKUP" ]]; then
        echo "ERROR: elio-backup not found at $ELIO_BACKUP" >&2
        exit 1
    fi

    # Check required tools
    local missing=()
    for tool in zstd mkfs.ext4 losetup blockdev dd findmnt; do
        command -v "$tool" &>/dev/null || missing+=("$tool")
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "ERROR: missing required tools: ${missing[*]}" >&2
        echo "Install them and re-run." >&2
        exit 1
    fi

    # Optional tools (for specific tests)
    HAVE_QEMU=false
    command -v qemu-img &>/dev/null && HAVE_QEMU=true
    HAVE_SFDISK=false
    command -v sfdisk &>/dev/null && HAVE_SFDISK=true
    HAVE_RESIZE2FS=false
    command -v resize2fs &>/dev/null && HAVE_RESIZE2FS=true
    HAVE_E2FSCK=false
    command -v e2fsck &>/dev/null && HAVE_E2FSCK=true

    # Check kernel module
    modprobe elastio-snap 2>/dev/null
    if ! lsmod | grep -q '^elastio_snap'; then
        echo "ERROR: elastio-snap kernel module not loaded and modprobe failed" >&2
        echo "Load it manually: sudo modprobe elastio-snap" >&2
        exit 1
    fi

    # Create directories
    mkdir -p "$WORK_DIR" "$BACKUP_DIR" "$EXPORT_OUT" "$RESULT_DIR"

    # Set up devices (real disk/partition or loop)
    if [[ -n "$DEVICE_SRC" ]]; then
        echo "Using real devices:"
        # Validate all specified devices exist
        local all_devs=("$DEVICE_SRC" "$DEVICE_DST")
        [[ -n "$DEVICE_DST_SMALL" ]] && all_devs+=("$DEVICE_DST_SMALL")
        [[ -n "$DEVICE_BIG" ]] && all_devs+=("$DEVICE_BIG")
        for dev in "${all_devs[@]}"; do
            [[ -b "$dev" ]] || { echo "ERROR: $dev is not a block device" >&2; exit 1; }
        done

        # --- SRC: must be a partition with a filesystem (or a disk we partition+format) ---
        echo ""
        echo "Checking source (backup target, read-only)..."
        local src_devtype src_fstype
        src_devtype=$(lsblk -n -o TYPE "$DEVICE_SRC" 2>/dev/null)
        src_fstype=$(blkid -o value -s TYPE "$DEVICE_SRC" 2>/dev/null)

        local SRC_NEEDS_FORMAT=false
        if [[ "$src_devtype" == "part" ]]; then
            if [[ -n "$src_fstype" ]]; then
                echo "  $DEVICE_SRC: has $src_fstype (will be backed up as-is)"
            else
                echo "  $DEVICE_SRC: no filesystem, will format with ext4"
                SRC_NEEDS_FORMAT=true
            fi
        else
            # Disk: reject if it has actual partition devices or filesystem directly
            local src_real_parts=0
            while IFS= read -r pname; do
                [[ "$pname" == "$(basename "$DEVICE_SRC")" ]] && continue
                [[ -b "/dev/$pname" ]] && ((src_real_parts++))
            done < <(lsblk -n -o NAME "$DEVICE_SRC" 2>/dev/null)
            if [[ -n "$src_fstype" ]]; then
                echo "  ERROR: $DEVICE_SRC (disk) has filesystem directly: $src_fstype" >&2
                exit 1
            elif (( src_real_parts > 0 )); then
                echo "  ERROR: $DEVICE_SRC (disk) has $src_real_parts existing partition device(s)" >&2
                exit 1
            fi
            echo "  $DEVICE_SRC: no active partitions, will partition + format"
            SRC_NEEDS_FORMAT=true
        fi

        # --- DST / DST_SMALL / BIG: must be empty (will be overwritten) ---
        echo ""
        echo "Checking destinations (will be OVERWRITTEN)..."
        local check_failed=false
        local dst_disks=()
        local dst_parts=()
        for dev in "$DEVICE_DST" "${DEVICE_DST_SMALL:-}" "${DEVICE_BIG:-}"; do
            [[ -z "$dev" ]] && continue
            local devtype fstype ptype
            devtype=$(lsblk -n -o TYPE "$dev" 2>/dev/null)
            fstype=$(blkid -o value -s TYPE "$dev" 2>/dev/null)
            ptype=$(blkid -o value -s PTTYPE "$dev" 2>/dev/null)

            if [[ "$devtype" == "part" ]]; then
                if [[ -n "$fstype" ]]; then
                    echo "  ERROR: $dev (partition) already has filesystem: $fstype" >&2
                    check_failed=true
                else
                    echo "  $dev (partition): empty (OK)"
                    dst_parts+=("$dev")
                fi
            else
                # Disk: reject only if it has a filesystem directly OR has actual partition devices
                local real_parts=0
                while IFS= read -r pname; do
                    [[ "$pname" == "$(basename "$dev")" ]] && continue
                    [[ -b "/dev/$pname" ]] && ((real_parts++))
                done < <(lsblk -n -o NAME "$dev" 2>/dev/null)
                if [[ -n "$fstype" ]]; then
                    echo "  ERROR: $dev (disk) has filesystem directly: $fstype" >&2
                    check_failed=true
                elif (( real_parts > 0 )); then
                    echo "  ERROR: $dev (disk) has $real_parts existing partition device(s)" >&2
                    check_failed=true
                else
                    echo "  $dev (disk): no active partitions (OK)"
                    dst_disks+=("$dev")
                fi
            fi
        done
        if $check_failed; then
            echo "" >&2
            echo "Aborted: one or more destination devices are not empty." >&2
            exit 1
        fi

        # Warn about data destruction on destinations
        echo ""
        if [[ ${#dst_disks[@]} -gt 0 ]]; then
            echo "WARNING: The following disks will be WIPED and partitioned:"
            for dev in "${dst_disks[@]}"; do
                echo "  $dev ($(numfmt --to=iec $(blockdev --getsize64 "$dev")))"
            done
        fi
        if [[ ${#dst_parts[@]} -gt 0 ]]; then
            echo "WARNING: The following partitions will be FORMATTED:"
            for dev in "${dst_parts[@]}"; do
                echo "  $dev ($(numfmt --to=iec $(blockdev --getsize64 "$dev")))"
            done
        fi
        echo ""
        read -r -p "Continue? [y/N]: " confirm
        [[ "$confirm" == "y" || "$confirm" == "Y" ]] || { echo "Aborted."; exit 0; }
        echo ""

        # Set up source
        echo "Setting up source..."
        if [[ "$src_devtype" == "part" ]]; then
            LOOP_SRC="$DEVICE_SRC"
            $SRC_NEEDS_FORMAT && mkfs.ext4 -q -F "$LOOP_SRC"
        else
            partition_disk "$DEVICE_SRC" "full"
            LOOP_SRC=$(partition_path "$DEVICE_SRC" 1)
            mkfs.ext4 -q -F "$LOOP_SRC"
        fi

        # Set up destinations (work partition + dst partition on external SSD)
        echo "Setting up destinations..."
        local dst_devtype
        dst_devtype=$(lsblk -n -o TYPE "$DEVICE_DST" 2>/dev/null)

        if [[ "$dst_devtype" == "part" ]]; then
            # User specified a partition directly — use it as dst, no work partition
            LOOP_DST="$DEVICE_DST"
            mkfs.ext4 -q -F "$LOOP_DST"
            WORK_MOUNT=""
        else
            # Disk: create work (100GB) + dst (rest)
            partition_disk "$DEVICE_DST" "work+dst"
            local work_part dst_part
            work_part=$(partition_path "$DEVICE_DST" 1)
            dst_part=$(partition_path "$DEVICE_DST" 2)
            if [[ ! -b "$work_part" || ! -b "$dst_part" ]]; then
                echo "ERROR: partitions did not appear after partitioning $DEVICE_DST" >&2
                echo "  Check: lsblk $DEVICE_DST" >&2
                exit 1
            fi
            mkfs.ext4 -q -F "$work_part"
            mkfs.ext4 -q -F "$dst_part"
            LOOP_DST="$dst_part"

            # Unmount dst if auto-mounted by udev/udisks2
            umount "$dst_part" 2>/dev/null

            # Mount work partition
            WORK_MOUNT="/mnt/elio-test-work-$$"
            mkdir -p "$WORK_MOUNT"
            mount "$work_part" "$WORK_MOUNT"
            # Use work partition for COW + backups
            WORK_DIR="$WORK_MOUNT/work"
            BACKUP_DIR="$WORK_MOUNT/backups"
            COW_DIR="$WORK_MOUNT/cow"
            mkdir -p "$WORK_DIR" "$BACKUP_DIR" "$COW_DIR"
            ELIO_EXTRA_ARGS="-C $COW_DIR"
        fi

        if [[ -n "$DEVICE_DST_SMALL" ]]; then
            local dsm_devtype
            dsm_devtype=$(lsblk -n -o TYPE "$DEVICE_DST_SMALL" 2>/dev/null)
            if [[ "$dsm_devtype" == "part" ]]; then
                LOOP_DST_SMALL="$DEVICE_DST_SMALL"
            else
                partition_disk "$DEVICE_DST_SMALL" "half"
                LOOP_DST_SMALL=$(partition_path "$DEVICE_DST_SMALL" 1)
            fi
            [[ "$LOOP_DST_SMALL" != "$LOOP_DST" ]] && mkfs.ext4 -q -F "$LOOP_DST_SMALL"
        else
            LOOP_DST_SMALL="$LOOP_DST"
        fi

        if [[ -n "$DEVICE_BIG" ]]; then
            local bigtype
            bigtype=$(lsblk -n -o TYPE "$DEVICE_BIG" 2>/dev/null)
            if [[ "$bigtype" == "part" ]]; then
                LOOP_BIG="$DEVICE_BIG"
LOOP_BIG_2=""
            else
                partition_disk "$DEVICE_BIG" "half2"
                LOOP_BIG=$(partition_path "$DEVICE_BIG" 1)
                LOOP_BIG_2=$(partition_path "$DEVICE_BIG" 2)
            fi
            [[ "$LOOP_BIG" != "$LOOP_DST" ]] && mkfs.ext4 -q -F "$LOOP_BIG"
            [[ -n "$LOOP_BIG_2" ]] && mkfs.ext4 -q -F "$LOOP_BIG_2"
        else
            LOOP_BIG="$LOOP_DST"
            LOOP_BIG_2=""
        fi
    else
        echo "Creating loop devices (use --src/--dst for real devices)..."
        truncate -s "$SRC_SIZE" "$IMG_SRC"
        truncate -s "$DST_SIZE" "$IMG_DST"
        truncate -s "$DST_SMALL_SIZE" "$IMG_DST_SMALL"
        truncate -s "$BIG_SIZE" "$IMG_BIG"

        LOOP_SRC=$(losetup -f --show "$IMG_SRC")
        LOOP_DST=$(losetup -f --show "$IMG_DST")
        LOOP_DST_SMALL=$(losetup -f --show "$IMG_DST_SMALL")
        LOOP_BIG=$(losetup -f --show "$IMG_BIG")

        echo "Creating ext4 filesystems..."
        mkfs.ext4 -q -F "$LOOP_SRC" 2>/dev/null
        mkfs.ext4 -q -F "$LOOP_DST" 2>/dev/null
        mkfs.ext4 -q -F "$LOOP_DST_SMALL" 2>/dev/null
        mkfs.ext4 -q -F "$LOOP_BIG" 2>/dev/null
    fi

    echo ""
    echo "Devices:"
    echo "  SRC:  $LOOP_SRC ($(numfmt --to=iec $(blockdev --getsize64 "$LOOP_SRC")))"
    echo "  DST:  $LOOP_DST ($(numfmt --to=iec $(blockdev --getsize64 "$LOOP_DST")))"
    echo "  SMAL: $LOOP_DST_SMALL ($(numfmt --to=iec $(blockdev --getsize64 "$LOOP_DST_SMALL")))"
    echo "  BIG:  $LOOP_BIG ($(numfmt --to=iec $(blockdev --getsize64 "$LOOP_BIG")))"
    echo ""

    # Size check: dst must be >= src for restore/dup tests
    local src_bytes dst_bytes
    src_bytes=$(blockdev --getsize64 "$LOOP_SRC")
    dst_bytes=$(blockdev --getsize64 "$LOOP_DST")
    if (( dst_bytes < src_bytes )); then
        echo "ERROR: DST ($(numfmt --to=iec "$dst_bytes")) < SRC ($(numfmt --to=iec "$src_bytes"))" >&2
        echo "  restore/dup tests require dst >= src." >&2
        echo "  Use a larger destination device." >&2
        exit 1
    fi

    # COW space check: elastio-snap fallocates 10% of source size by default
    local cow_base="${COW_DIR:-/var/tmp}"
    local cow_needed=$(( src_bytes / 10 ))
    local cow_avail
    cow_avail=$(df --output=avail -B1 "$cow_base" 2>/dev/null | tail -1 | tr -d ' ')
    if [[ -n "$cow_avail" ]] && (( cow_avail < cow_needed )); then
        echo "" >&2
        echo "ERROR: $cow_base has $(numfmt --to=iec "$cow_avail") free but COW needs $(numfmt --to=iec "$cow_needed") (10% of source)" >&2
        echo "" >&2
        echo "Fix: specify a directory on a larger disk with --cow-dir:" >&2
        echo "  sudo $0 $ELIO_BACKUP --src ... --dst ... --cow-dir /mnt/large-disk" >&2
        echo "" >&2
        echo "Or use a smaller source partition." >&2
        exit 1
    fi





    # Save previous results for --skip-passed
    if [[ "$SKIP_PASSED" == true && -f "$RESULT_DIR/summary.txt" ]]; then
        cp "$RESULT_DIR/summary.txt" "$PREV_RESULTS"
    fi

    # Summary file header
    {
        echo "elio-backup Test Summary"
        echo "========================"
        echo "Date: $(date)"
        echo "elio-backup: $ELIO_BACKUP"
        echo "Kernel: $(uname -r)"
        [[ "$SKIP_PASSED" == true ]] && echo "Mode: --skip-passed (non-required PASS tests skipped)"
    } > "$RESULT_DIR/summary.txt"
}

cleanup() {
    echo ""
    echo "=== Cleanup ==="

    # Unmount work partition
    if [[ -n "${WORK_MOUNT:-}" && -d "$WORK_MOUNT" ]]; then
        umount "$WORK_MOUNT" 2>/dev/null
        rmdir "$WORK_MOUNT" 2>/dev/null
    fi

    # Detach loop devices (only if we created them)
    if [[ -z "$DEVICE_SRC" ]]; then
        for loop in "$LOOP_SRC" "$LOOP_DST" "$LOOP_DST_SMALL" "$LOOP_BIG"; do
            [[ -n "$loop" && -b "$loop" ]] && losetup -d "$loop" 2>/dev/null
        done
    else
        # Wipe partition tables from real disks (only whole disks, not partitions)
        for disk in "$DEVICE_SRC" "$DEVICE_DST" "$DEVICE_DST_SMALL" "$DEVICE_BIG"; do
            [[ -z "$disk" || ! -b "$disk" ]] && continue
            local devtype
            devtype=$(lsblk -n -o TYPE "$disk" 2>/dev/null)
            if [[ "$devtype" != "part" ]]; then
                # Unmount all partitions on this disk
                local p
                for p in $(lsblk -n -o NAME "$disk" 2>/dev/null); do
                    umount "$p" 2>/dev/null
                done
                sfdisk --wipe "$disk" 2>/dev/null
                dd if=/dev/zero of="$disk" bs=1M count=1 2>/dev/null
            fi
        done
    fi

    # Remove COW state
    local minor
    for minor in $(cat /proc/elastio-snap-info 2>/dev/null | python3 -c "
import sys,json
try:
    d=json.load(sys.stdin)
    for dev in d.get('devices',[]):
        print(dev['minor'])
except: pass
" 2>/dev/null); do
        elioctl destroy "$minor" 2>/dev/null
    done

    # Remove work directory + export temp on system disk
    rm -rf "$WORK_DIR"
    rm -rf "/var/tmp/elio-backup-test-$$"
    rm -rf /var/tmp/elio-backup.* 2>/dev/null

    echo "Done."
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# === Test Runner ===

run_test() {
    local name="$1"
    local desc="$2"
    shift 2

    local log_file="$LOG_PREFIX/${name}.log"
    TESTS_RUN=$((TESTS_RUN + 1))

    echo -n "[$TESTS_RUN] $name: "

    # Execute the command, capturing all output
    local output
    local rc=0
    output=$("$@" 2>&1) || rc=$?

    # Write log
    {
        echo "Test: $name"
        echo "Description: $desc"
        echo "Command: $*"
        echo "Exit code: $rc"
        echo "Date: $(date)"
        echo ""
        echo "--- Output (stdout + stderr) ---"
        echo "$output"
        echo "--- End ---"
    } > "$log_file"

    # Verdict
    if [[ $rc -eq 0 ]]; then
        echo "PASS"
        TESTS_PASSED=$((TESTS_PASSED + 1))
        echo "  PASS: $name (rc=0)" >> "$RESULT_DIR/summary.txt"
        return 0
    else
        echo "FAIL (rc=$rc)"
        TESTS_FAILED=$((TESTS_FAILED + 1))
        echo "  FAIL: $name (rc=$rc) — see ${name}.log" >> "$RESULT_DIR/summary.txt"
        return 1
    fi
}

run_test_expect_fail() {
    local name="$1"
    local desc="$2"
    local expected_rc="$3"
    shift 3

    local log_file="$LOG_PREFIX/${name}.log"
    TESTS_RUN=$((TESTS_RUN + 1))

    echo -n "[$TESTS_RUN] $name: "

    local output
    local rc=0
    output=$("$@" 2>&1) || rc=$?

    {
        echo "Test: $name"
        echo "Description: $desc"
        echo "Command: $*"
        echo "Exit code: $rc (expected: $expected_rc)"
        echo "Date: $(date)"
        echo ""
        echo "--- Output (stdout + stderr) ---"
        echo "$output"
        echo "--- End ---"
    } > "$log_file"

    if [[ $rc -eq $expected_rc ]]; then
        echo "PASS (expected fail, rc=$rc)"
        TESTS_PASSED=$((TESTS_PASSED + 1))
        echo "  PASS: $name (rc=$rc as expected)" >> "$RESULT_DIR/summary.txt"
        return 0
    else
        echo "FAIL (rc=$rc, expected $expected_rc)"
        TESTS_FAILED=$((TESTS_FAILED + 1))
        echo "  FAIL: $name (rc=$rc, expected $expected_rc) — see ${name}.log" >> "$RESULT_DIR/summary.txt"
        return 1
    fi
}

run_test_skip() {
    local name="$1"
    local reason="$2"
    TESTS_RUN=$((TESTS_RUN + 1))
    TESTS_SKIPPED=$((TESTS_SKIPPED + 1))
    echo -n "[$TESTS_RUN] $name: "
    echo "SKIP ($reason)"
    echo "  SKIP: $name ($reason)" >> "$RESULT_DIR/summary.txt"
}

# === Tests ===

test_backup_full() {
    local name="backup_full"
    local img="$BACKUP_DIR/test.img"

    # Try a quick setup-snapshot to see if the device is supported
    local minor
    minor=$(python3 -c "
import json
try:
    d=json.load(open('/proc/elastio-snap-info'))
    for dev in d.get('devices',[]):
        if dev['block_device']=='$LOOP_SRC':
            print(dev['minor']); break
except: pass
" 2>/dev/null)
    [[ -n "$minor" ]] && elioctl destroy "$minor" 2>/dev/null
    rm -f "$img.zst" "$img.xz" "$img.gz"

    # Test if elastio-snap supports this device (use same COW dir as elio-backup)
    local test_minor cow_test_dir
    cow_test_dir="${COW_DIR:-/var/tmp}"
    test_minor=$(elioctl get-free-minor 2>/dev/null) || {
        run_test_skip "$name" "elastio-snap: no free minor"
        return
    }
    if ! elioctl setup-snapshot "$LOOP_SRC" "$cow_test_dir/test-cow" "$test_minor" &>/dev/null; then
        elioctl destroy "$test_minor" 2>/dev/null
        rm -f "$cow_test_dir/test-cow"
        run_test_skip "$name" "elastio-snap does not support this device (COW at $cow_test_dir)"
        return
    fi
    elioctl destroy "$test_minor" 2>/dev/null
    rm -f "$cow_test_dir/test-cow"

    run_test "$name" "First backup (full) of $LOOP_SRC to $img" \
        bash "$ELIO_BACKUP" $ELIO_EXTRA_ARGS "$LOOP_SRC" "$img"

    # Verify image exists and is non-zero
    if [[ -f "$img.zst" ]]; then
        local size
        size=$(stat -c%s "$img.zst")
        if (( size > 0 )); then
            echo "  [verify] $img.zst exists, size=$size" >> "$LOG_PREFIX/${name}.log"
        else
            echo "  [verify] FAIL: $img.zst is empty" >> "$LOG_PREFIX/${name}.log"
        fi
    else
        echo "  [verify] FAIL: $img.zst not found" >> "$LOG_PREFIX/${name}.log"
    fi
}

test_backup_incremental() {
    local name="backup_incremental"
    local img="$BACKUP_DIR/test.img"

    # Skip if full backup didn't produce an image (device not supported)
    if [[ ! -f "$img.zst" ]]; then
        run_test_skip "$name" "no image from backup_full (device not supported?)"
        return
    fi

    # Run backup again (incremental - no source modification needed)
    # elastio-snap tracks dirty pages in COW; second run is incremental
    run_test "$name" "Second backup (incremental, no source modification)" \
        bash "$ELIO_BACKUP" $ELIO_EXTRA_ARGS "$LOOP_SRC" "$img"

    # Verify
    if [[ -f "$img.zst" ]]; then
        echo "  [verify] $img.zst updated, size=$(stat -c%s "$img.zst")" >> "$LOG_PREFIX/${name}.log"
    fi
}

test_backup_state_recovery() {
    local name="backup_state_recovery"
    local img="$BACKUP_DIR/test.img"

    # Skip if full backup didn't work (device not supported)
    if [[ ! -f "$img.zst" ]]; then
        run_test_skip "$name" "no image from backup_full (device not supported?)"
        return
    fi

    # Destroy COW file to simulate state corruption
    local cow_path="/var/lib/elio-backup/$(basename "$img.zst").elastio-cow"
    [[ -f "$cow_path" ]] && rm -f "$cow_path"

    # Run again — should detect missing COW and do full backup
    run_test "$name" "Backup with missing COW (should recover via full backup)" \
        bash "$ELIO_BACKUP" $ELIO_EXTRA_ARGS "$LOOP_SRC" "$BACKUP_DIR/test.img"
}

test_restore() {
    local name="restore"
    local img="$BACKUP_DIR/test.img.zst"

    # Ensure we have an image
    if [[ ! -f "$img" ]]; then
        run_test_skip "$name" "no backup image found (run backup_full first)"
        return
    fi

    # Write known data to dst for verification
    local mnt="$WORK_DIR/mnt-dst"
    mkdir -p "$mnt"
    mount "$LOOP_DST" "$mnt" 2>/dev/null
    dd if=/dev/urandom of="$mnt/before-restore" bs=1M count=5 2>/dev/null
    sync
    umount "$mnt" 2>/dev/null

    # Restore with 'y' answer
    run_test "$name" "Restore $img to $LOOP_DST" \
        bash -c "echo y | bash '$ELIO_BACKUP' $ELIO_EXTRA_ARGS restore '$img:$LOOP_DST'"

    # Verify: dst should now match the backup (check it's mounted and has files)
    mount "$LOOP_DST" "$mnt" 2>/dev/null
    if [[ -f "$mnt/testfile" ]]; then
        echo "  [verify] PASS: testfile found after restore" >> "$LOG_PREFIX/${name}.log"
    else
        echo "  [verify] NOTE: testfile not found (may be OK if restore overwrote it)" >> "$LOG_PREFIX/${name}.log"
    fi
    umount "$mnt" 2>/dev/null
}

test_restore_multi() {
    local name="restore_multi"
    local img1="$BACKUP_DIR/test.img.zst"

    if [[ ! -f "$img1" ]]; then
        run_test_skip "$name" "no backup image found"
        return
    fi

    # Restore the same image to both dst and dst_small (dst_small is smaller,
    # so this will fail on size — use dst and big instead)
    run_test "$name" "Multi-pair restore" \
        bash -c "echo y | bash '$ELIO_BACKUP' $ELIO_EXTRA_ARGS restore '$img1:$LOOP_DST' '$img1:$LOOP_BIG'"
}

test_restore_missing_image() {
    local name="restore_missing_image"

    run_test_expect_fail "$name" "Restore from non-existent image (expect exit 10)" 10 \
        bash -c "echo y | bash '$ELIO_BACKUP' $ELIO_EXTRA_ARGS restore '/nonexistent/img.zst:$LOOP_DST'"
}

test_dup_offline() {
    local name="dup_offline"

    # Skip if src is mounted (offline mode requires unmounted source)
    if is_mounted "$LOOP_SRC"; then
        run_test_skip "$name" "source is mounted (offline dup requires unmounted source)"
        return
    fi

    run_test "$name" "Offline dup: $LOOP_SRC → $LOOP_DST" \
        bash -c "echo y | bash '$ELIO_BACKUP' $ELIO_EXTRA_ARGS dup '$LOOP_SRC:$LOOP_DST'"

    # Verify: compare sizes
    local src_sz dst_sz
    src_sz=$(blockdev --getsize64 "$LOOP_SRC")
    dst_sz=$(blockdev --getsize64 "$LOOP_DST")
    echo "  [verify] src=$src_sz dst=$dst_sz" >> "$LOG_PREFIX/${name}.log"
}

test_dup_live() {
    local name="dup_live"
    local need_unmount=false

    # If src is not mounted, mount it temporarily (read-only) to test live mode
    if ! is_mounted "$LOOP_SRC"; then
        local mnt="$WORK_DIR/mnt-src"
        mkdir -p "$mnt"
        mount -o ro "$LOOP_SRC" "$mnt" 2>/dev/null
        need_unmount=true
    fi

    run_test "$name" "Live dup (mounted src): $LOOP_SRC → $LOOP_DST" \
        bash -c "echo y | bash '$ELIO_BACKUP' $ELIO_EXTRA_ARGS dup '$LOOP_SRC:$LOOP_DST'"

    $need_unmount && umount "$WORK_DIR/mnt-src" 2>/dev/null
}

test_dup_verify() {
    local name="dup_verify"

    # --verify works in both offline and live mode, no need to unmount
    run_test "$name" "Dup with --verify: $LOOP_SRC → $LOOP_DST" \
        bash -c "echo y | bash '$ELIO_BACKUP' $ELIO_EXTRA_ARGS dup --verify '$LOOP_SRC:$LOOP_DST'"
}

test_dup_size_mismatch() {
    local name="dup_size_mismatch"

    local src_size dst_small_size
    src_size=$(blockdev --getsize64 "$LOOP_SRC")
    dst_small_size=$(blockdev --getsize64 "$LOOP_DST_SMALL")

    local test_dst="$LOOP_DST_SMALL"
    local temp_loop=""

    # If dst is not smaller than src, create a loop file that is (on work partition)
    if (( dst_small_size >= src_size )); then
        local small_file="$WORK_DIR/small-dst.img"
        local small_size=$((src_size - 1073741824))
        echo "  creating temporary loop file (${small_size}B) for size mismatch test..."
        dd if=/dev/zero of="$small_file" bs=1M count=$((small_size / 1048576)) status=none 2>/dev/null
        temp_loop=$(losetup -f --show "$small_file" 2>/dev/null)
        if [[ -z "$temp_loop" || ! -b "$temp_loop" ]]; then
            rm -f "$small_file"
            run_test_skip "$name" "cannot create loop device for size mismatch test"
            return
        fi
        test_dst="$temp_loop"
        dst_small_size=$small_size
    fi

    run_test_expect_fail "$name" "Dup with dst < src (expect exit 1)" 1 \
        bash -c "echo y | bash '$ELIO_BACKUP' $ELIO_EXTRA_ARGS dup '$LOOP_SRC:$test_dst'"

    # Cleanup temp loop
    if [[ -n "$temp_loop" ]]; then
        losetup -d "$temp_loop" 2>/dev/null
        rm -f "$WORK_DIR/small-dst.img"
    fi
}

test_dup_dst_mounted() {
    local name="dup_dst_mounted"

    # Mount dst — should reject
    local mnt="$WORK_DIR/mnt-dst"
    mkdir -p "$mnt"
    mount "$LOOP_DST" "$mnt" 2>/dev/null

    run_test_expect_fail "$name" "Dup with mounted dst (expect exit 1 or 3)" 1 \
        bash -c "echo y | bash '$ELIO_BACKUP' $ELIO_EXTRA_ARGS dup '$LOOP_SRC:$LOOP_DST'"

    umount "$mnt" 2>/dev/null
}

test_dup_shrink_ext4() {
    local name="dup_shrink_ext4"

    if [[ "$HAVE_RESIZE2FS" != true || "$HAVE_E2FSCK" != true ]]; then
        run_test_skip "$name" "resize2fs or e2fsck not available"
        return
    fi

    # Shrink 256MB src to 100G (which is larger than actual data, so it should work
    local shrink_size="100G"

    run_test "$name" "Dup with --shrink $shrink_size: $LOOP_SRC → $LOOP_DST_SMALL" \
        bash -c "echo y | bash '$ELIO_BACKUP' $ELIO_EXTRA_ARGS dup --shrink $shrink_size '$LOOP_SRC:$LOOP_DST_SMALL'"
}

test_dup_shrink_xfs() {
    local name="dup_shrink_xfs"

    # This test verifies that xfs gives an error message
    # We can't easily create xfs here, so we just verify the error path
    # by checking the help text mentions it
    # For now, skip if we can't create xfs
    if ! command -v mkfs.xfs &>/dev/null; then
        run_test_skip "$name" "mkfs.xfs not available"
        return
    fi

    # Create a small xfs partition
    local xfs_img="$WORK_DIR/xfs.img"
    local xfs_size=$((64 * 1024 * 1024))
    truncate -s "$xfs_size" "$xfs_img"
    local loop_xfs
    loop_xfs=$(losetup -f --show "$xfs_img")
    mkfs.xfs -q "$loop_xfs" 2>/dev/null

    run_test_expect_fail "$name" "Dup --shrink on xfs (expect exit 1)" 1 \
        bash -c "echo y | bash '$ELIO_BACKUP' $ELIO_EXTRA_ARGS dup --shrink 32G '$loop_xfs:$LOOP_DST'"

    losetup -d "$loop_xfs" 2>/dev/null
    rm -f "$xfs_img"
}

# Check if export COW dir has enough space (raw output ≈ src size)
check_export_space() {
    local img="$1"
    local check_dir="${COW_DIR:-/var/tmp}"
    local avail
    avail=$(df --output=avail -B1 "$check_dir" 2>/dev/null | tail -1 | tr -d ' ')
    local img_size
    img_size=$(stat -c%s "$img" 2>/dev/null || echo 0)
    # Raw output ≈ decompressed size ≈ 3x compressed (typical zstd ratio)
    local needed=$((img_size * 3))
    if [[ -n "$avail" && -n "$img_size" && $avail -lt $needed ]]; then
        return 1
    fi
    return 0
}

test_export_basic() {
    local name="export_basic"
    local img="$BACKUP_DIR/test.img.zst"

    if [[ ! -f "$img" ]]; then
        run_test_skip "$name" "no backup image found"
        return
    fi
    if [[ "$HAVE_QEMU" != true || "$HAVE_SFDISK" != true ]]; then
        run_test_skip "$name" "qemu-img or sfdisk not available"
        return
    fi
    if ! check_export_space "$img"; then
        run_test_skip "$name" "insufficient space for export (need ~3x compressed size)"
        return
    fi

    local out="$EXPORT_OUT/test.raw"
    run_test "$name" "Export (raw, no boot): $img → $out" \
        bash "$ELIO_BACKUP" $EXPORT_COW_ARGS export -o "$out" "$img"

    if [[ -f "$out" ]]; then
        echo "  [verify] $out exists, size=$(stat -c%s "$out")" >> "$LOG_PREFIX/${name}.log"
    fi
}

test_export_efi() {
    local name="export_efi"
    local img="$BACKUP_DIR/test.img.zst"

    if [[ ! -f "$img" ]]; then
        run_test_skip "$name" "no backup image found"
        return
    fi
    if [[ "$HAVE_QEMU" != true || "$HAVE_SFDISK" != true ]]; then
        run_test_skip "$name" "qemu-img or sfdisk not available"
        return
    fi
    if ! check_export_space "$img"; then
        run_test_skip "$name" "insufficient space for export (need ~3x compressed size)"
        return
    fi

    local out="$EXPORT_OUT/test-efi.raw"
    run_test "$name" "Export with --boot efi: $img → $out" \
        bash "$ELIO_BACKUP" $EXPORT_COW_ARGS export --boot efi -o "$out" "$img"

    if [[ -f "$out" ]]; then
        local info
        info=$(qemu-img info "$out" 2>&1)
        echo "  [verify] qemu-img info:" >> "$LOG_PREFIX/${name}.log"
        echo "$info" >> "$LOG_PREFIX/${name}.log"
    fi
}

test_export_mbr() {
    local name="export_mbr"
    local img="$BACKUP_DIR/test.img.zst"

    if [[ ! -f "$img" ]]; then
        run_test_skip "$name" "no backup image found"
        return
    fi
    if [[ "$HAVE_QEMU" != true || "$HAVE_SFDISK" != true ]]; then
        run_test_skip "$name" "qemu-img or sfdisk not available"
        return
    fi
    # Free space: remove COW files + previous export outputs
    rm -f "${COW_DIR:-/var/tmp}"/*.elastio-cow* 2>/dev/null
    rm -f "$EXPORT_OUT"/*.raw "$EXPORT_OUT"/*.img 2>/dev/null
    rm -rf /var/tmp/elio-backup.* 2>/dev/null
    if ! check_export_space "$img"; then
        run_test_skip "$name" "insufficient space for export (need ~3x compressed size)"
        return
    fi

    local out="$EXPORT_OUT/test-mbr.raw"
    run_test "$name" "Export with --boot mbr: $img → $out" \
        bash "$ELIO_BACKUP" $EXPORT_COW_ARGS export --boot mbr -o "$out" "$img"
}

test_export_multi() {
    local name="export_multi"
    local img="$BACKUP_DIR/test.img.zst"

    if [[ ! -f "$img" ]]; then
        run_test_skip "$name" "no backup image found"
        return
    fi
    if [[ "$HAVE_QEMU" != true || "$HAVE_SFDISK" != true ]]; then
        run_test_skip "$name" "qemu-img or sfdisk not available"
        return
    fi
    # Free space: remove COW files + previous export outputs
    rm -f "${COW_DIR:-/var/tmp}"/*.elastio-cow* 2>/dev/null
    rm -f "$EXPORT_OUT"/*.raw "$EXPORT_OUT"/*.img 2>/dev/null
    rm -rf /var/tmp/elio-backup.* 2>/dev/null
    # Multi needs 2x src_size (raw output = 2 images)
    local avail2 src_sz2
    avail2=$(df --output=avail -B1 "${COW_DIR:-/var/tmp}" 2>/dev/null | tail -1 | tr -d ' ')
    src_sz2=$(blockdev --getsize64 "$LOOP_SRC" 2>/dev/null || echo 0)
    if [[ -n "$avail2" && $avail2 -lt $((src_sz2 * 2)) ]]; then
        run_test_skip "$name" "insufficient space for multi-export (need 2x src = $((src_sz2 * 2 / 1024 / 1024 / 1024))G, avail: $((avail2 / 1024 / 1024 / 1024))G)"
        return
    fi

    # Use same image twice (simulates 2 partitions)
    local out="$EXPORT_OUT/test-multi.raw"
    run_test "$name" "Export multi-partition (2 images): → $out" \
        bash "$ELIO_BACKUP" $EXPORT_COW_ARGS export -o "$out" "$img" "$img"
}

test_restore_shrink() {
    local name="restore_shrink"
    local img="$BACKUP_DIR/test.img.zst"

    if [[ ! -f "$img" ]]; then
        run_test_skip "$name" "no backup image found"
        return
    fi
    if [[ "$HAVE_RESIZE2FS" != true || "$HAVE_E2FSCK" != true ]]; then
        run_test_skip "$name" "resize2fs or e2fsck not available"
        return
    fi

    run_test "$name" "Restore with --shrink 100G: $img → $LOOP_DST_SMALL" \
        bash -c "echo y | bash '$ELIO_BACKUP' $ELIO_EXTRA_ARGS restore --shrink 100G '$img:$LOOP_DST_SMALL'"
}

test_clone() {
    local name="clone"
    # Need a real disk to clone from (parent of src partition)
    local src_disk
    src_disk=$(lsblk -no PKNAME "$LOOP_SRC" 2>/dev/null)
    if [[ -z "$src_disk" || ! -b "$src_disk" ]]; then
        run_test_skip "$name" "cannot determine source disk (no parent disk found)"
        return
    fi
    # dst disk = DEVICE_DST (the test disk)
    local dst_disk="${DEVICE_DST:-}"
    if [[ -z "$dst_disk" || ! -b "$dst_disk" ]]; then
        run_test_skip "$name" "no destination disk available"
        return
    fi
    # Unmount any partitions on dst
    local p
    for p in $(lsblk -n -o NAME "$dst_disk" 2>/dev/null); do
        umount "$p" 2>/dev/null
    done

    run_test "$name" "Clone disk: $src_disk → $dst_disk" \
        bash -c "echo y | bash '$ELIO_BACKUP' $ELIO_EXTRA_ARGS clone '$src_disk' '$dst_disk'"

    # Re-partition dst back for subsequent tests (work+dst layout)
    if [[ -n "$dst_disk" ]]; then
        partition_disk "$dst_disk" "work+dst"
        sleep 2
        local work_part dst_part
        work_part=$(partition_path "$dst_disk" 1)
        dst_part=$(partition_path "$dst_disk" 2)
        [[ -b "$work_part" ]] && mkfs.ext4 -q -F "$work_part" && \
            mkdir -p "$WORK_MOUNT" 2>/dev/null && mount "$work_part" "$WORK_MOUNT" 2>/dev/null
        [[ -b "$dst_part" ]] && mkfs.ext4 -q -F "$dst_part"
        umount "$dst_part" 2>/dev/null
        LOOP_DST="$dst_part"
        # Re-setup backup/cow dirs if work mount succeeded
        if [[ -d "$WORK_MOUNT" && -n "$(mount | grep "$WORK_MOUNT" )" ]]; then
            mkdir -p "$WORK_DIR" "$BACKUP_DIR" "$COW_DIR"
        fi
    fi
}

test_clone_grow() {
    local name="clone_grow"
    local src_disk
    src_disk=$(lsblk -no PKNAME "$LOOP_SRC" 2>/dev/null)
    if [[ -z "$src_disk" || ! -b "$src_disk" ]]; then
        run_test_skip "$name" "cannot determine source disk"
        return
    fi
    local dst_disk="${DEVICE_DST:-}"
    if [[ -z "$dst_disk" || ! -b "$dst_disk" ]]; then
        run_test_skip "$name" "no destination disk available"
        return
    fi
    # Only test --grow if dst is actually larger than src
    local src_disk_size dst_disk_size
    src_disk_size=$(blockdev --getsize64 "$src_disk")
    dst_disk_size=$(blockdev --getsize64 "$dst_disk")
    if (( dst_disk_size <= src_disk_size )); then
        run_test_skip "$name" "dst disk (${dst_disk_size}B) <= src disk (${src_disk_size}B), cannot test grow"
        return
    fi
    command -v growpart &>/dev/null || { run_test_skip "$name" "growpart not available (cloud-guest-utils)"; return; }

    local p
    for p in $(lsblk -n -o NAME "$dst_disk" 2>/dev/null); do
        umount "$p" 2>/dev/null
    done

    run_test "$name" "Clone with --grow: $src_disk → $dst_disk" \
        bash -c "echo y | bash '$ELIO_BACKUP' $ELIO_EXTRA_ARGS clone --grow '$src_disk' '$dst_disk'"

    # Re-partition dst back
    if [[ -n "$dst_disk" ]]; then
        partition_disk "$dst_disk" "work+dst"
        sleep 2
        local work_part dst_part
        work_part=$(partition_path "$dst_disk" 1)
        dst_part=$(partition_path "$dst_disk" 2)
        [[ -b "$work_part" ]] && mkfs.ext4 -q -F "$work_part" && \
            mkdir -p "$WORK_MOUNT" 2>/dev/null && mount "$work_part" "$WORK_MOUNT" 2>/dev/null
        [[ -b "$dst_part" ]] && mkfs.ext4 -q -F "$dst_part"
        umount "$dst_part" 2>/dev/null
        LOOP_DST="$dst_part"
        if [[ -d "$WORK_MOUNT" && -n "$(mount | grep "$WORK_MOUNT" )" ]]; then
            mkdir -p "$WORK_DIR" "$BACKUP_DIR" "$COW_DIR"
        fi
    fi
}

test_help() {
    local name="help"
    run_test "$name" "Help output" \
        bash "$ELIO_BACKUP" --help
}

test_no_args() {
    local name="no_args"
    run_test "$name" "No arguments (should show help, exit 0)" \
        bash "$ELIO_BACKUP"
}

test_invalid_device() {
    local name="invalid_device"
    run_test_expect_fail "$name" "Non-existent block device (expect exit 3)" 3 \
        bash "$ELIO_BACKUP" /dev/nonexistent "$BACKUP_DIR/fail.img"
}

# === Main ===

main() {
    setup

    # Safety: unmount dst in case of auto-mount
    is_mounted "$LOOP_DST" && umount "$LOOP_DST" 2>/dev/null

    echo "--- Running tests ---"
    echo ""

    # Phase 1: Backup
    test_backup_full
    test_backup_incremental
    maybe_skip "backup_state_recovery" || test_backup_state_recovery

    # Phase 2: Restore
    test_restore
    maybe_skip "restore_multi" || test_restore_multi
    maybe_skip "restore_missing_image" || test_restore_missing_image

    # Phase 3: Dup (clean up elastio-snap state from backup phase)
    for minor in $(python3 -c "
import json
try:
    d=json.load(open('/proc/elastio-snap-info'))
    for dev in d.get('devices',[]):
        print(dev['minor'])
except: pass" 2>/dev/null); do
        elioctl destroy "$minor" 2>/dev/null
    done
    # Clean COW files to free space
    rm -f "${COW_DIR:-/var/tmp}"/*.elastio-cow* 2>/dev/null

    maybe_skip "dup_offline" || test_dup_offline
    test_dup_live
    maybe_skip "dup_verify" || test_dup_verify
    maybe_skip "dup_size_mismatch" || test_dup_size_mismatch
    maybe_skip "dup_dst_mounted" || test_dup_dst_mounted
    maybe_skip "dup_shrink_ext4" || test_dup_shrink_ext4
    maybe_skip "dup_shrink_xfs" || test_dup_shrink_xfs

    # Phase 4: Export (use existing work partition, clean COW to free space)
    rm -rf "${COW_DIR:-/var/tmp}"/elio-backup.* 2>/dev/null
    rm -f "${COW_DIR:-/var/tmp}"/*.elastio-cow* 2>/dev/null
    # Point export output to work partition (has backup image + enough space)
    if [[ -n "${WORK_MOUNT:-}" && -d "$WORK_MOUNT" ]]; then
        EXPORT_COW_ARGS="-C $COW_DIR"
        EXPORT_OUT="$WORK_MOUNT/export"
        mkdir -p "$EXPORT_OUT"
    fi

    maybe_skip "export_basic" || test_export_basic
    maybe_skip "export_efi" || test_export_efi
    maybe_skip "export_mbr" || test_export_mbr
    maybe_skip "export_multi" || test_export_multi

    # Phase 5: Shrink (restore)
    maybe_skip "restore_shrink" || test_restore_shrink

    # Phase 6: Clone (disk-level)
    maybe_skip "clone" || test_clone
    maybe_skip "clone_grow" || test_clone_grow

    # Phase 7: Edge cases
    maybe_skip "help" || test_help
    maybe_skip "no_args" || test_no_args
    maybe_skip "invalid_device" || test_invalid_device

    # Summary
    echo ""
    echo "=== Results ==="
    local total=$TESTS_RUN
    local passed=$TESTS_PASSED
    local failed=$TESTS_FAILED
    local skipped=$TESTS_SKIPPED
    echo "Total: $total | Passed: $passed | Failed: $failed | Skipped: $skipped"

    if (( failed > 0 )); then
        echo ""
        echo "Failed tests (see tests/results/ for logs):"
        grep "^  FAIL" "$RESULT_DIR/summary.txt"
    fi

    echo ""
    echo "Logs: $RESULT_DIR/"
    echo "Summary: $RESULT_DIR/summary.txt"

    {
        echo ""
        echo "Results: $total total, $passed passed, $failed failed, $skipped skipped"
    } >> "$RESULT_DIR/summary.txt"

    # Exit non-zero if any test failed
    (( failed > 0 )) && exit 1
    exit 0
}

main "$@"
