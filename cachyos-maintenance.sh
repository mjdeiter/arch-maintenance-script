#!/bin/bash
# archOS / CachyOS System Cleanup and Update Script - ENTERPRISE EDITION
# Version: 4.3.3
#
# Optimizations & Fixes:
#   - Added command-line argument support
#   - Fixed arithmetic errors from whitespace in update counters
#   - Hardened numeric coercion for all counters
#   - AUR-aware update counting AND execution (paru/yay, non-interactive)
#   - Wayland / cron identical behavior (TTY-independent)
#   - Clean Btrfs pre/post snapshot hooks with pruning
#   - Defensive defaults, strict error handling, cron-safe output
#   - Optional file logging (--log-file)
#   - Container + VM graceful shutdown before reboot, containers restored after boot
#   - Kernel mismatch / reboot detection
#   - Optional interactive reboot prompt (--interactive)
#   - Broken shared library scan with timed interactive prompt (--skip-broken-links)
#
# v4.3.3 (HP setup opens by itself for a staged BIOS):
# - A staged BIOS only installs from HP's setup screen, and Fast Boot leaves almost
#   no time to catch F10. The --interactive reboot can now ask the firmware to open
#   setup on its own (request_firmware_setup, via `bootctl reboot-to-firmware`).
# - HP setup waits for someone at the keyboard, so it takes an answer typed at a
#   terminal or the new --bios-setup option. A piped "yes" alone reboots normally,
#   so a remote reboot can't leave the server sitting in setup (want_bios_setup).
#
# v4.3.2 fix (HP BIOS check): platform ID now comes from DMI board_name; catalog is
# pcbios/<ID>/<ID>.xml and the .bin is SHA256-verified before staging.
#
# v4.3.0 (reboot prep rewrite, Alexa check fix, .pacnew check):
# - The --interactive reboot path no longer runs `docker compose down`. That
#   removed the containers, so nothing came back after the reboot. It now
#   (shutdown_for_reboot) records the running containers, `docker stop`s them
#   (apps first, databases second), then shuts down the libvirt VMs, and a
#   small systemd unit (archos-restore-containers.service, installed on first
#   use) runs `--restore-containers` after boot to start the recorded list.
#   Needed because docker has live-restore on and libvirt-guests is disabled:
#   a plain reboot stops neither, and `docker stop`ped containers with an
#   unless-stopped restart policy do not return by themselves.
# - VMs: homeassistant and mailcow never honored the ACPI request (mailcow's
#   Devuan guest has no acpid; neither VM has a guest agent channel), so each
#   host reboot hard-killed them. vm_soft_shutdown() now asks the guest to stop
#   itself over SSH (`ha host shutdown` / `poweroff`), `virsh shutdown` follows
#   as a fallback, and a VM still running after VM_SHUTDOWN_TIMEOUT is destroyed.
# - check_alexa_media_patch(): "HA unreachable" and "reapply_patch.sh missing"
#   are now separate cases. Dec 3 2026: HA was fine; the Nov 26 HACS update to
#   alexa_media 5.23.0 had replaced the integration folder (and the patch
#   script inside it). The missing-script warning fires once per alexa_media
#   version (state in DATA_DIR/alexa_media.version), then drops to INFO.
# - check_pacnew(): lists unmerged .pacnew/.pacsave files under /etc.
# - --ignore-pkg short flag is now -I: -i was matched by --interactive first,
#   so the old -i|--ignore-pkg branch could never run via -i.
#
# v4.2.21 fix (reboot detection missed pkgrel-only kernel bumps):
# - check_reboot_needed(): reduced the installed kernel to its first dash-field
#   (pacman 7.3.6-3 -> "7.3.6") and substring-matched it against uname -r, so a
#   pkgrel-only bump (running 7.3.6-1-cachyos, installed 7.3.6-3) compared
#   "7.3.6" with "7.3.6" and logged "No reboot required" on Dec 3 2026 while the
#   running kernel's /usr/lib/modules dir had already been removed. It now
#   compares the full running release (uname -r) with the newest installed
#   kernel of the same pkgbase, read from /usr/lib/modules/*/pkgbase (same
#   method check_coral_dkms uses), and also flags a reboot outright when the
#   running kernel's module dir no longer exists. The old substring check
#   remains as a fallback only when no pkgbase dir can be found, and the
#   comparison is skipped (with a debug note) if the running kernel belongs to
#   a different kernel package than the one detected.
# - handle_reboot(): the --interactive "Reboot now?" read now tolerates having
#   no stdin/TTY (cron, nohup, remote exec). Previously EOF made read return
#   non-zero and set -e could abort the run right after the kernel check; it
#   now falls through to "Reboot skipped".
#
# v4.2.20 additions (Plasma / SonicDE version skew):
# - Incident: the Oct 21 2026 -Syu pulled upstream Plasma 6.8.1 builds of
#   powerdevil, plasma-vault, print-manager and milou onto a SonicDE base that
#   is still Plasma 6.7.x. Those applets link libPlasma.so.8, which Sonic does
#   not provide (it ships libPlasma.so.7), so they failed to load and showed up
#   as "Unknown" entries in the system tray.
# - check_plasma_sonic_skew(): pre-upgrade guard, called from update_system().
#   Any pending plasma-group update whose version is on the same major but a
#   higher minor than the installed sonic-workspace is added to IGNORE_PKGS for
#   this run and logged. Override with --allow-plasma-skew.
# - check_plasma_applets(): post-upgrade, read-only. ldd's every .so under
#   /usr/lib/qt6/plugins/plasma and warns on unresolved libraries, naming the
#   owning package. Catches this class of breakage whatever caused it.
# - check_plasma_pins(): warns when an IgnorePkg pin on a plasma-group package
#   is no longer needed because Sonic has caught up. Warn-only; it never edits
#   /etc/pacman.conf.
# - count_repo_updates(): no longer counts "[ignored]" lines from pacman -Qu, so
#   pinned packages don't inflate "Repo updates applied: N / M available".
#
# v4.2.19 fix (noisy Btrfs warning):
# - check_btrfs_health(): warned whenever metadata chunks were >80% full
#   (90.25% on the Oct 21 run, 85.9% on Oct 24) even with ~660 GiB of the
#   device unallocated. That percentage is measured against chunks that are
#   already allocated, and Btrfs just allocates another one when it needs it;
#   the real ENOSPC precursor is running out of UNALLOCATED space. The
#   warning now keys off that (BTRFS_UNALLOC_WARN_GIB, default 20). A high
#   metadata percentage with room to grow is logged at INFO instead
#   (BTRFS_META_NOTE_PCT) and no longer suggests a balance -- a metadata
#   balance is heavy I/O and not worth risking for a cosmetic number. If the
#   unallocated figure can't be read, the old percentage-only warning is the
#   fallback. Usage is now read once with `btrfs filesystem usage -b` (raw
#   bytes) so the comparison is exact integer math.
#
# v4.2.18 fixes (false alarms):
# - check_coral_dkms(): was targeting `uname -r` (the RUNNING kernel). It runs
#   only when a kernel mismatch is detected, i.e. after an update but before
#   reboot -- exactly when the running kernel's /usr/lib/modules dir and
#   headers are already gone, so the build could never succeed and warned
#   "DKMS build failed" even though the new kernel was fine. It now resolves
#   the NEWEST installed linux-cachyos kernel via /usr/lib/modules/*/pkgbase,
#   verifies that kernel's headers (build/ symlink) exist before attempting a
#   build, only modprobes when target == running, and reports a missing
#   /dev/apex_0 as expected-until-reboot instead of an error when the running
#   kernel already has the modules loaded.
# - check_pydantic_compat(): imports were tested as whoever ran the script
#   (root under sudo/cron), but these services run as `matt` with
#   --user-installed packages under ~/.local, which root's python3 cannot see
#   -- a guaranteed false alarm for letta-mcp-http/cachetools. Imports are
#   now tested as the unit's configured User= (via sudo -n -u, HOME set),
#   and skipped with a debug note if that user can't be assumed.
#
# v4.2.17 additions:
# - check_pydantic_compat(): after tonight's incident where a system Python
#   version bump silently broke pydantic/pydantic-core for elitebook-exec and
#   llm-memory, and a separate cachetools/py-key-value-aio[memory] gap
#   crash-looped letta-mcp-http, neither was caught until the services were
#   already down. This check tries importing each known service's
#   compiled-extension modules under the current python3 and warns before
#   they crash-loop, instead of after.
# - check_port_conflicts(): now tails the last journalctl error line (or last
#   log line if none at err level) for any flagged crash-looping unit, so a
#   flagged service comes with an actual pointer instead of requiring a
#   manual journalctl dig every time.
#
# v4.2.16 fix:
# - check_root(): AUR_USER fallback only covered the sudo-invocation path
#   (SUDO_USER). A bare `--dry-run` with no sudo at all left AUR_USER empty
#   even though a real non-root user was running it. Added a fallback to
#   $USER/$LOGNAME when not root and SUDO_USER is unset, so AUR checks work
#   on this single-user machine regardless of invocation style. Does not
#   apply when actually running as root (e.g. root cron) with no SUDO_USER.
#
# v4.2.15 fix:
# - check_root(): AUR_USER detection from SUDO_USER was only reached after
#   the dry-run early-return, so --dry-run could never report AUR updates
#   even when invoked via sudo. Moved SUDO_USER detection ahead of the
#   dry-run check.
# - sync_databases(): pacman -Sy requires root to write the synced DB
#   files. When the script was invoked without sudo (including plain
#   --dry-run runs), the sync failed silently (stderr suppressed) and the
#   entire update check was skipped with no indication why. Now falls back
#   to non-interactive `sudo -n` when EUID != 0.
#
# v4.2.14 fix:
# - Reduced MAX_SNAPSHOTS from 10 to 3 (pre/post rollback subvols under
#   SNAPSHOT_DIR). These are a second, separate set of full read-only Btrfs
#   subvolumes layered on top of snapper's own pre/post snapshots of the
#   same pacman transactions -- snapper already covers durable rollback
#   history (NUMBER_LIMIT=15, correctly pruning). The script's own subvols
#   only need to cover "did the last run itself break something," not deep
#   history, and every extra one adds to Btrfs metadata-tree overhead.
#   Found while investigating metadata usage sitting at 90.64% (same
#   signature as the July 11 nested-subvolume incident, though this time
#   snapper cleanup was completing successfully -- just generic churn from
#   accumulated snapshot count). Existing excess subvols pruned manually
#   same day, followed by a metadata-targeted balance.
#
# v4.2.13 fix:
# - scan_broken_links(): excluded /usr/share/kicad/ from the pacman-Ql file
#   list BEFORE the `file -L` pass, via a new SCAN_EXCLUDE_PATHS prefilter.
#   KiCad's footprint/symbol libraries add tens of thousands of small
#   non-ELF files that were previously run through `file -L` anyway before
#   being dropped by the ELF filter. Note: this is a different mechanism
#   from SENTRY_IGNORE_PATHS below, which only skips ldd checks on files
#   already confirmed to be ELF -- that array can't speed up this step
#   because the expensive part (file -L on every pacman-owned file) already
#   ran before it's consulted.
#
# v4.2.12 fix:
# - scan_broken_links(): added /opt/zen-browser-bin/ and /usr/lib/floorp/ to
#   SENTRY_IGNORE_PATHS. Both are Gecko-based browsers whose bundled libs
#   (libgkcodecs.so, libmozavutil.so, libmozsqlite3.so, libmozgtk.so,
#   libmozsandbox.so, libmozwayland.so, liblgpllibs.so) resolve at runtime via
#   xul.so's internal relative loading, not ld.so's default search path --
#   same false-positive pattern as the wine/syslinux/systemd entries below.
#
# v4.2.11 fixes:
# - update_repo_packages(): added STATS[repo_applied], tracked separately from
#   STATS[updates_repo] (which is the pre-run available count). Previously the
#   summary printed the available count as "applied" even when the pacman
#   transaction failed outright (e.g. untrusted-key abort) and 0 packages were
#   actually installed. Summary and rolling-log now report repo_applied.
# - scan_broken_links(): added /usr/lib/syslinux/ and /usr/lib/systemd/ to
#   SENTRY_IGNORE_PATHS. syslinux .c32 modules use their own COM32 loader, not
#   ld.so, and systemd's private plugin libs (e.g. libsystemd-core ->
#   libsystemd-shared) resolve via $ORIGIN at runtime despite living outside
#   ld.so's default search path. Both were previously flagged as false-positive
#   broken links on every run.
#
# v4.2.10 fix:
# - update_repo_packages() call in update_system() is now only reached through
#   an outer guarded call (update_system || { ... continue ... }), so a pacman
#   failure no longer aborts AUR updates / BIOS check / Alexa check / cleanup.
#
# v4.2.9 fix:
# - check_btrfs_health(): orphaned-subvolume grep pipeline appended with `|| true`
#   so a no-match result (exit 1) no longer aborts the script under set -e.
#
# v4.2.7 additions:
# - check_alexa_media_patch(): verifies the alexa_media custom_components
#   update_last_called() no-op patch (workaround for upstream issue #3019/#3132,
#   TypeError: Cannot serialize non-str key None) is still present on the HA host
#   (192.168.4.222). If a HACS update overwrote it, reruns reapply_patch.sh
#   remotely and flags that an HA core restart is needed.
#
# v4.2.5 fix:
# - scan_broken_links(): added /usr/lib/wine/ to SENTRY_IGNORE_PATHS. Wine's
#   x86_64-unix .so files reference ntdll.so/win32u.so internally rather than
#   via ld.so's default search path, flagging as a false-positive broken link
#   on every run.
# - check_bios_update(): added timeout 30 to fwupdmgr get-updates, which could
#   hang indefinitely with no network path to HP's firmware catalog.
# - Dry-run hardening: BIOS check now skips cleanly without root, snapshot
#   directory creation guarded against already existing.
#
# v4.1.3 additions:
# - resolve_aur_dep_conflicts(): auto-detects AUR pkgs blocking repo soname bumps,
#   rebuilds via yay, retries pacman -Su on success
# - pacman -Su call wrapped with dep-conflict stderr capture + retry logic
#
# v4.1.1 fixes:
#   - error(): ((STATS[error_count]++)) caused set -e exit when counter was 0
#   - with_pacman_lock: flock timeout now returns early instead of silently proceeding
#   - count_aur_updates: guard against empty AUR_USER to avoid sudo -u "" errors
#   - remove_orphans: replaced unsafe $orphans word-split with mapfile + array expansion
#   - version_gt: replaced fragile local IFS=. array expansion with read -ra
#   - get_hp_platform_id: eliminated UUOC (cat file | tr → tr < file)
#
# No interactive prompts by default. Safe for cron/systemd timers.
# Use --interactive to enable reboot/scan prompts and Docker shutdown.

set -euo pipefail
shopt -s nullglob

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

#######################################
# CONSTANTS & CONFIGURATION
#######################################
readonly SCRIPT_NAME="archOS Cleanup"
readonly SCRIPT_VERSION="4.3.3"

readonly DATA_DIR="/var/lib/archos-cleanup"
readonly SNAPSHOT_DIR="${DATA_DIR}/snapshots"
readonly PREREBOOT_DIR="${DATA_DIR}/prereboot"
readonly RESTORE_UNIT="/etc/systemd/system/archos-restore-containers.service"
SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
readonly SCRIPT_PATH
readonly CONTAINER_STOP_TIMEOUT=30      # docker stop grace per container (databases get double)
readonly VM_SHUTDOWN_TIMEOUT=240        # seconds a VM gets to stop before it is destroyed
readonly RESTORE_DB_SETTLE_SECS=20      # pause between starting databases and starting apps
readonly DB_CONTAINER_RE='(postgres|mariadb|mysql|(^|[-_])db($|[-_])|redis|valkey|indexer|winboat)'
readonly AUTO_LOG_DIR="/var/log/archos-cleanup"

readonly SYSTEM_LOG_DIR="/var/log"
readonly VAR_TMP_DIR="/var/tmp"

readonly MAX_SNAPSHOTS=3
readonly LOG_RETENTION_DAYS=7
readonly CACHE_VERSIONS=3

# Btrfs health thresholds (check_btrfs_health)
readonly BTRFS_UNALLOC_WARN_GIB=20  # WARN when unallocated space (room for new chunks) drops below this
readonly BTRFS_META_NOTE_PCT=80     # INFO-note metadata chunks fuller than this percent

# HP BIOS update settings
readonly HP_DEVFW_PATH="/boot/EFI/HP/DEVFW"
readonly HP_FTP_BASE="https://ftp.hp.com/pub"

ENABLE_BACKUPS=true
LOG_LEVEL="INFO"
DRY_RUN=false
SKIP_UPDATE=false
SKIP_BIOS_CHECK=false
BIOS_SETUP=false  # --bios-setup: open HP setup on the reboot to install a staged BIOS, without asking
SKIP_BROKEN_LINKS=false
ALLOW_PLASMA_SKEW=false  # --allow-plasma-skew: don't hold back Plasma pkgs ahead of the SonicDE base
IGNORE_PKGS=()  # packages to pass to pacman --ignore
INTERACTIVE=false
RESTORE_CONTAINERS=false  # --restore-containers: boot-time mode used by archos-restore-containers.service
LOG_FILE=""
AUTO_LOG_FILE=""
AUR_USER=""
BIOS_UPDATE_STAGED=false

declare -A STATS=(
  [packages_before]=0
  [packages_after]=0
  [packages_removed]=0
  [updates_repo]=0
  [repo_applied]=0
  [updates_aur]=0
  [bios_staged]=0
  [dkms_rebuilt]=0
  [alexa_patch_reapplied]=0
  [pydantic_issues]=0
  [plasma_held]=0
  [plasma_broken]=0
  [pacnew_files]=0
  [error_count]=0
)

declare -A PLASMA_GROUP=()  # names in the repo 'plasma' group (filled by load_plasma_group)

#######################################
# HELP & USAGE
#######################################
show_help() {
  cat << EOF
$SCRIPT_NAME v$SCRIPT_VERSION

Usage: $(basename "$0") [OPTIONS]

OPTIONS:
  -h, --help              Show this help message
  -v, --verbose           Enable verbose (DEBUG) logging
  -d, --dry-run           Perform dry run (no actual changes)
  -s, --skip-update       Skip system updates
  -n, --no-backups        Disable Btrfs snapshots
  -i, --interactive       Enable interactive mode (reboot prompt + container/VM shutdown)
  -l, --log-file <path>   Also write log output to a file
      --skip-bios-check   Skip HP BIOS update check
      --bios-setup        With --interactive: open HP setup on the reboot to install a
                          staged BIOS, without asking. Only use it at the laptop.
      --skip-broken-links Skip broken shared library scan (also skips the prompt)
      --allow-plasma-skew Don't hold back Plasma pkgs newer than the SonicDE base
  -I, --ignore-pkg PKG    Skip a package during update (repeatable; comma-sep ok)
      --restore-containers Start the containers saved before the last --interactive reboot
                          (run automatically at boot by archos-restore-containers.service)
  -V, --version           Show version information

EXAMPLES:
  $(basename "$0") --verbose                        # Run with debug output
  $(basename "$0") --dry-run                        # Preview what would be done
  $(basename "$0") -v -d                            # Verbose dry run
  $(basename "$0") --skip-update                    # Only clean, don't update
  $(basename "$0") --interactive                    # Prompt for reboot if needed
  $(basename "$0") -i -l /var/log/maintenance.log   # Interactive + log file

NOTE: Must be run as root (sudo).
      --interactive enables the reboot prompt plus the container/VM shutdown before it.
      Without it, reboot recommendations are logged but no action is taken.
      If a BIOS update is staged, it also asks whether to open HP setup on that reboot.
      Setup waits for someone at the keyboard, so say no when rebooting remotely.
EOF
  exit 0
}

show_version() {
  echo "$SCRIPT_NAME v$SCRIPT_VERSION"
  exit 0
}

#######################################
# ARGUMENT PARSING
#######################################
parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -h|--help)
        show_help
        ;;
      -v|--verbose)
        LOG_LEVEL="DEBUG"
        ;;
      -d|--dry-run)
        DRY_RUN=true
        ;;
      -s|--skip-update)
        SKIP_UPDATE=true
        ;;
      -n|--no-backups)
        ENABLE_BACKUPS=false
        ;;
      -i|--interactive)
        INTERACTIVE=true
        ;;
      --skip-bios-check)
        SKIP_BIOS_CHECK=true
        ;;
      --bios-setup)
        BIOS_SETUP=true
        ;;
      --skip-broken-links)
        SKIP_BROKEN_LINKS=true
        ;;
      --allow-plasma-skew)
        ALLOW_PLASMA_SKEW=true
        ;;
      -I|--ignore-pkg)
        [[ $# -gt 1 ]] || { echo "Error: --ignore-pkg requires a package name"; exit 1; }
        IFS="," read -ra _pkgs <<< "$2"
        IGNORE_PKGS+=("${_pkgs[@]}")
        shift
        ;;
      -l|--log-file)
        [[ $# -gt 1 ]] || { echo "Error: --log-file requires a path argument"; exit 1; }
        LOG_FILE="$2"
        shift
        ;;
      --restore-containers)
        RESTORE_CONTAINERS=true
        ;;
      -V|--version)
        show_version
        ;;
      *)
        echo "Error: Unknown option '$1'"
        echo "Use --help for usage information"
        exit 1
        ;;
    esac
    shift
  done
}

#######################################
# LOGGING
#######################################
declare -A LOG_LEVELS=([DEBUG]=0 [INFO]=1 [WARN]=2 [ERROR]=3)
log() {
  local level="$1"; shift
  [[ ${LOG_LEVELS[$level]} -lt ${LOG_LEVELS[$LOG_LEVEL]} ]] && return
  local msg
  msg="$(date '+%F %T') [$level] $*"
  echo "$msg" >&2
  if [[ -n "$AUTO_LOG_FILE" ]]; then
    echo "$msg" >> "$AUTO_LOG_FILE"
  fi
  if [[ -n "$LOG_FILE" ]]; then
    echo "$msg" >> "$LOG_FILE"
  fi
}
debug(){ log DEBUG "$*"; }
info(){ log INFO "$*"; }
warn(){ log WARN "$*"; }
error(){
  local _ec=$(( STATS[error_count] + 1 ))
  STATS[error_count]=$_ec
  log ERROR "$*"
}

#######################################
# SAFETY
#######################################
check_root() {
  if [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]]; then
    AUR_USER="$SUDO_USER"
  elif [[ $EUID -ne 0 && -n "${USER:-${LOGNAME:-}}" && "${USER:-${LOGNAME:-}}" != "root" ]]; then
    # v4.2.16: not invoked via sudo (e.g. bare --dry-run) — fall back to the
    # invoking non-root user so AUR checks still work on this single-user box.
    AUR_USER="${USER:-${LOGNAME}}"
  fi
  $DRY_RUN && { warn "Dry-run mode: skipping root check"; return; }
  [[ $EUID -eq 0 ]] || { echo "Must be run as root"; exit 1; }
  if [[ -z "$AUR_USER" ]]; then
    warn "SUDO_USER not set or is root — AUR updates will be skipped"
  fi
}

with_pacman_lock() {
  local lock="/var/lib/pacman/.cleanup.lock"
  debug "Acquiring pacman lock: $lock"
  exec {fd}>>"$lock"
  flock -w 300 "$fd" || { warn "Timed out waiting for pacman lock"; exec {fd}>&-; return 1; }
  "$@"
  local rc=$?
  debug "Released pacman lock"
  exec {fd}>&-
  return $rc
}

#######################################
# UPDATE COUNTING (SANITIZED)
#######################################
check_pacman_lock() {
  if [[ -f /var/lib/pacman/db.lck ]]; then
    warn "Pacman database is locked by another process"
    return 1
  fi
  return 0
}

count_repo_updates() {
  debug "Counting repository updates..."
  check_pacman_lock || { echo 0; return; }

  local count output rc
  output=$(timeout 60 pacman -Qu 2>&1)
  rc=$?

  if [[ $rc -eq 124 ]]; then
    warn "Update check timed out after 60 seconds"
    echo 0
    return
  fi

  count=$(echo "$output" | grep -v "^::" | grep -v "^$" | grep -v "\[ignored\]" | wc -l | tr -d '[:space:]')
  [[ -z "$count" || "$count" == "0" ]] && count=0

  debug "Found $count repository updates (exit code: $rc)"
  echo "$count"
}

count_aur_updates() {
  debug "Counting AUR updates..."
  local count=0

  if [[ -z "$AUR_USER" ]]; then
    debug "No AUR_USER set; skipping AUR update count"
    echo 0
    return
  fi

  if command -v paru >/dev/null 2>&1; then
    count=$(timeout 30 sudo -u "$AUR_USER" paru -Qua 2>/dev/null | wc -l | tr -d '[:space:]') || count=0
  elif command -v yay >/dev/null 2>&1; then
    count=$(timeout 30 sudo -u "$AUR_USER" yay -Qua 2>/dev/null | wc -l | tr -d '[:space:]') || count=0
  fi

  echo "$count"
}

#######################################
# BTRFS SNAPSHOTS
#######################################
is_btrfs_root() {
  findmnt -n -o FSTYPE / | grep -qx btrfs
}

snapshot_prune() {
  debug "Pruning old snapshots (keeping $MAX_SNAPSHOTS of each type)"
  local prefix candidates
  for prefix in pre post; do
    mapfile -t candidates < <(ls -1d "${SNAPSHOT_DIR}/${prefix}-"* 2>/dev/null | sort -r | tail -n +$((MAX_SNAPSHOTS + 1)))
    for path in "${candidates[@]}"; do
      if btrfs subvolume show "$path" &>/dev/null; then
        debug "Deleting old snapshot: $path"
        btrfs subvolume delete "$path"
      else
        warn "Non-subvolume entry found, removing: $path"
        rm -rf "$path"
      fi
    done
  done
}

snapshot_pre() {
  $ENABLE_BACKUPS || return
  is_btrfs_root || { debug "Not on Btrfs, skipping snapshot"; return; }
  local snap="${SNAPSHOT_DIR}/pre-$(date +%F_%H-%M-%S)"
  info "Creating pre-update snapshot: $snap"
  $DRY_RUN && { info "[DRY RUN] Would create: $snap"; return; }
  mkdir -p "$SNAPSHOT_DIR"
  btrfs subvolume snapshot -r / "$snap"
  snapshot_prune
}

snapshot_post() {
  $ENABLE_BACKUPS || return
  is_btrfs_root || { debug "Not on Btrfs, skipping snapshot"; return; }
  local snap="${SNAPSHOT_DIR}/post-$(date +%F_%H-%M-%S)"
  info "Creating post-update snapshot: $snap"
  $DRY_RUN && { info "[DRY RUN] Would create: $snap"; return; }
  btrfs subvolume snapshot -r / "$snap"
}

#######################################
# REBOOT PREP: CONTAINERS + VMS
#######################################
# v4.3.0: replaces detect_compose_stacks()/stop_compose_stacks() (`compose down`).
virsh_sys() {
  if [[ $EUID -eq 0 ]]; then virsh -c qemu:///system "$@"; else sudo -n virsh -c qemu:///system "$@"; fi
}

# Ask a guest to stop itself. Best effort: the exit status is ignored because
# the SSH session usually dies as the guest powers off.
vm_soft_shutdown() {
  local vm="$1" key_home
  key_home=$(getent passwd "${AUR_USER:-root}" | cut -d: -f6)
  local -a so=(-o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new)
  case "$vm" in
    homeassistant)
      debug "VM: asking HAOS to shut itself down (ha host shutdown)"
      timeout 30 ssh "${so[@]}" root@192.168.4.222 "ha host shutdown" >/dev/null 2>&1 || true
      ;;
    mailcow)
      debug "VM: asking the mailcow guest to power off over SSH"
      timeout 30 ssh "${so[@]}" -i "${key_home}/.ssh/id_ed25519_ansible" matt@192.168.4.225 "sudo -n /sbin/poweroff" >/dev/null 2>&1 || true
      ;;
    *)
      debug "VM: no soft-shutdown helper for ${vm}; relying on the ACPI request"
      ;;
  esac
}

stop_containers_for_reboot() {
  command -v docker >/dev/null 2>&1 || { debug "Docker not installed, skipping container shutdown"; return 0; }

  local -a running=() phase1=() phase2=() left=()
  local c
  mapfile -t running < <(docker ps --format '{{.Names}}' 2>/dev/null | sort)
  if (( ${#running[@]} == 0 )); then
    info "No running containers to stop"
    return 0
  fi
  for c in "${running[@]}"; do
    if [[ "$c" =~ $DB_CONTAINER_RE ]]; then phase2+=("$c"); else phase1+=("$c"); fi
  done

  info "Stopping ${#running[@]} container(s): ${#phase1[@]} app, ${#phase2[@]} database/stateful (databases last)"
  if $DRY_RUN; then
    info "[DRY RUN] Would save the running list to ${PREREBOOT_DIR}/containers-running.txt, then docker stop apps first and databases second"
    return 0
  fi

  install -d -m 0755 "$PREREBOOT_DIR"
  printf '%s\n' "${running[@]}" > "${PREREBOOT_DIR}/containers-running.txt"

  if (( ${#phase1[@]} > 0 )); then
    printf '%s\n' "${phase1[@]}" | xargs -r -P 8 -n 1 docker stop -t "$CONTAINER_STOP_TIMEOUT" >/dev/null 2>&1 || true
  fi
  if (( ${#phase2[@]} > 0 )); then
    printf '%s\n' "${phase2[@]}" | xargs -r -P 4 -n 1 docker stop -t "$(( CONTAINER_STOP_TIMEOUT * 2 ))" >/dev/null 2>&1 || true
  fi

  mapfile -t left < <(docker ps --format '{{.Names}}' 2>/dev/null | sort)
  if (( ${#left[@]} > 0 )); then
    warn "Still running after docker stop: ${left[*]}"
  else
    info "All ${#running[@]} containers stopped cleanly"
  fi
}

shutdown_vms_for_reboot() {
  command -v virsh >/dev/null 2>&1 || { debug "libvirt not installed, skipping VM shutdown"; return 0; }

  local _out vm waited=0
  local -a vms=() left=()
  if ! _out=$(virsh_sys list --name 2>&1); then
    warn "Cannot query libvirt (${_out}) — skipping VM shutdown"
    return 0
  fi
  mapfile -t vms < <(printf '%s\n' "$_out" | sed '/^$/d')
  if (( ${#vms[@]} == 0 )); then
    info "No running VMs to shut down"
    return 0
  fi

  info "Shutting down ${#vms[@]} VM(s): ${vms[*]} (graceful for up to ${VM_SHUTDOWN_TIMEOUT}s each, then forced power-off)"
  for vm in "${vms[@]}"; do
    if virsh_sys dominfo "$vm" 2>/dev/null | grep -qiE '^Autostart:[[:space:]]+disable'; then
      warn "VM ${vm} has autostart disabled — it will NOT come back after the reboot on its own"
    fi
  done
  if $DRY_RUN; then
    for vm in "${vms[@]}"; do info "[DRY RUN] Would shut down VM: ${vm} (SSH soft shutdown, then ACPI, then destroy after ${VM_SHUTDOWN_TIMEOUT}s)"; done
    return 0
  fi

  install -d -m 0755 "$PREREBOOT_DIR"
  printf '%s\n' "${vms[@]}" > "${PREREBOOT_DIR}/vms-running.txt"
  for vm in "${vms[@]}"; do
    vm_soft_shutdown "$vm"
    virsh_sys shutdown "$vm" >/dev/null 2>&1 || true
  done

  while (( waited < VM_SHUTDOWN_TIMEOUT )); do
    mapfile -t left < <(virsh_sys list --name 2>/dev/null | sed '/^$/d')
    (( ${#left[@]} == 0 )) && break
    sleep 5
    waited=$(( waited + 5 ))
  done

  mapfile -t left < <(virsh_sys list --name 2>/dev/null | sed '/^$/d')
  for vm in "${left[@]}"; do
    warn "VM ${vm} did not shut down within ${VM_SHUTDOWN_TIMEOUT}s — forcing power-off"
    virsh_sys destroy "$vm" >/dev/null 2>&1 || warn "virsh destroy ${vm} failed"
  done
  if (( ${#left[@]} == 0 )); then info "All VMs shut down cleanly (${waited}s)"; fi
}

ensure_restore_unit() {
  if $DRY_RUN; then
    info "[DRY RUN] Would ensure ${RESTORE_UNIT} exists and is enabled (restarts the saved containers after boot)"
    return 0
  fi
  local tmp
  tmp=$(mktemp) || return 1
  cat > "$tmp" <<UNIT
[Unit]
Description=Restart Docker containers that were running before a maintenance reboot
Documentation=file://${SCRIPT_PATH}
After=docker.service libvirtd.service network-online.target
Wants=network-online.target
Requires=docker.service
ConditionPathExists=${PREREBOOT_DIR}/containers-running.txt

[Service]
Type=oneshot
ExecStart=${SCRIPT_PATH} --restore-containers
TimeoutStartSec=900

[Install]
WantedBy=multi-user.target
UNIT
  if ! cmp -s "$tmp" "$RESTORE_UNIT" 2>/dev/null; then
    if ! install -m 0644 "$tmp" "$RESTORE_UNIT"; then
      rm -f "$tmp"
      warn "Could not write ${RESTORE_UNIT}"
      return 1
    fi
    systemctl daemon-reload || true
    info "Installed ${RESTORE_UNIT}"
  fi
  rm -f "$tmp"
  if ! systemctl is-enabled archos-restore-containers.service >/dev/null 2>&1; then
    systemctl enable archos-restore-containers.service >/dev/null 2>&1 || { warn "Could not enable archos-restore-containers.service"; return 1; }
    info "Enabled archos-restore-containers.service"
  fi
}

shutdown_for_reboot() {
  # Unit first: stopping containers without a way to bring them back is the failure this replaces.
  if ! ensure_restore_unit; then
    error "Post-boot restore unit unavailable — not stopping containers (unless-stopped ones would not return after the reboot)"
    return 1
  fi
  stop_containers_for_reboot || warn "Container shutdown step failed - continuing"
  shutdown_vms_for_reboot    || warn "VM shutdown step failed - continuing"
  $DRY_RUN || info "If the reboot does not happen, bring the containers back with: sudo ${SCRIPT_PATH} --restore-containers"
}

# Boot-time (or manual) counterpart: start whatever shutdown_for_reboot recorded.
restore_containers_after_boot() {
  local list="${PREREBOOT_DIR}/containers-running.txt"
  if [[ ! -s "$list" ]]; then
    info "No pre-reboot container list at ${list} — nothing to restore"
    return 0
  fi
  command -v docker >/dev/null 2>&1 || { warn "Docker not installed — cannot restore containers"; return 1; }

  local i c r
  for i in $(seq 1 30); do
    docker info >/dev/null 2>&1 && break
    sleep 2
  done
  docker info >/dev/null 2>&1 || { warn "Docker daemon not responding after 60s — leaving ${list} in place"; return 1; }

  local -a want=() running=() todo_db=() todo_app=() still=()
  local -A is_up=()
  mapfile -t want < "$list"
  mapfile -t running < <(docker ps --format '{{.Names}}' 2>/dev/null)
  for r in "${running[@]}"; do is_up[$r]=1; done
  for c in "${want[@]}"; do
    [[ -n "$c" ]] || continue
    [[ -n "${is_up[$c]:-}" ]] && continue
    if [[ "$c" =~ $DB_CONTAINER_RE ]]; then todo_db+=("$c"); else todo_app+=("$c"); fi
  done

  info "Restoring containers: ${#todo_db[@]} database/stateful + ${#todo_app[@]} app to start (${#want[@]} recorded, the rest are already running)"
  if $DRY_RUN; then
    info "[DRY RUN] Would start: ${todo_db[*]:-} ${todo_app[*]:-}"
    return 0
  fi

  if (( ${#todo_db[@]} > 0 )); then
    printf '%s\n' "${todo_db[@]}" | xargs -r -P 4 -n 1 docker start >/dev/null 2>&1 || true
    sleep "$RESTORE_DB_SETTLE_SECS"
  fi
  if (( ${#todo_app[@]} > 0 )); then
    printf '%s\n' "${todo_app[@]}" | xargs -r -P 8 -n 1 docker start >/dev/null 2>&1 || true
  fi
  sleep 15

  is_up=()
  mapfile -t running < <(docker ps --format '{{.Names}}' 2>/dev/null)
  for r in "${running[@]}"; do is_up[$r]=1; done
  for c in "${want[@]}"; do
    if [[ -n "$c" && -z "${is_up[$c]:-}" ]]; then still+=("$c"); fi
  done
  if (( ${#still[@]} > 0 )); then
    warn "Not running after restore: ${still[*]} (list kept at ${list})"
    return 1
  fi
  mv -f "$list" "${list}.done"
  info "All ${#want[@]} recorded containers are running again"
}

#######################################
# CORAL TPU DKMS CHECK
#######################################
# After a kernel upgrade the gasket/apex DKMS modules must be rebuilt or
# /dev/apex_0 will be absent at next boot and Frigate will crash-loop.
# This runs automatically when a kernel mismatch is detected.
#
# HISTORICAL NOTE (resolved 2026-08-30): kernel 7.1.1 briefly broke
# gasket/apex DKMS by removing the zap_vma_ptes() symbol the driver
# relied on. /etc/pacman.conf carried an IgnorePkg hold on
# linux-cachyos/linux-cachyos-headers as a workaround from then until
# 2026-08-30. The gasket-dkms-git AUR package was patched upstream on
# 2026-07-27 (commit b1c1958) to use zap_special_vma_range on newer
# kernels with a fallback to zap_vma_ptes on older ones, so the fix now
# lives in the driver itself and isn't tied to holding back a specific
# kernel version. The IgnorePkg hold was removed 2026-08-30 — this
# function's normal DKMS-rebuild-on-mismatch handling is expected to be
# sufficient going forward; no kernel pin should be needed again for
# this reason.
check_coral_dkms() {
  local running target dkms_ver
  running=$(uname -r)

  # Check if gasket is registered with DKMS at all
  if ! dkms status gasket 2>/dev/null | grep -q "gasket/"; then
    debug "CORAL: gasket not registered with DKMS — skipping"
    return
  fi

  # Target = newest installed linux-cachyos kernel (the one we will boot next).
  # Identify by pkgbase so other kernel dirs / leftovers are ignored. After an
  # update the RUNNING kernel's module dir and headers are already gone, so it
  # must not be used as the build target.
  target=$(grep -lx 'linux-cachyos' /usr/lib/modules/*/pkgbase 2>/dev/null \
    | xargs -r -n1 dirname | xargs -r -n1 basename | sort -V | tail -n1)
  if [[ -z "$target" ]]; then
    debug "CORAL: Cannot detect installed linux-cachyos module dir — skipping DKMS check"
    return
  fi
  debug "CORAL: running=${running} target=${target}"

  dkms_ver=$(dkms status gasket 2>/dev/null | awk -F'[/,: ]+' '{print $2}' | head -1)

  # Already built/installed for the target kernel?
  if dkms status "gasket/${dkms_ver}" -k "$target" 2>/dev/null | grep -q "installed"; then
    info "CORAL: gasket/${dkms_ver} already installed for kernel ${target} — skipping"
    return
  fi

  # Secondary: confirm .ko files actually exist on disk for the target kernel
  if [[ -f "/usr/lib/modules/${target}/updates/dkms/gasket.ko.zst" ]] || \
     [[ -f "/usr/lib/modules/${target}/updates/dkms/gasket.ko" ]]; then
    info "CORAL: gasket .ko present on disk for ${target} — skipping rebuild"
    return
  fi

  # DKMS needs the target kernel's headers; without them a build cannot succeed.
  if [[ ! -e "/usr/lib/modules/${target}/build" ]]; then
    warn "CORAL: headers for ${target} are not installed (linux-cachyos-headers) — cannot build gasket yet"
    return
  fi

  info "CORAL: gasket/${dkms_ver} not built for kernel ${target} — rebuilding now..."
  $DRY_RUN && { info "[DRY RUN] Would run: dkms install gasket/${dkms_ver} -k ${target}"; return; }

  if sudo dkms install "gasket/${dkms_ver}" -k "$target" 2>&1 | while IFS= read -r line; do debug "CORAL: $line"; done; then
    local _r=$(( STATS[dkms_rebuilt] + 1 ))
    STATS[dkms_rebuilt]=$_r
    if [[ "$target" == "$running" ]]; then
      info "CORAL: Build succeeded — loading modules"
      sudo modprobe gasket 2>/dev/null && sudo modprobe apex 2>/dev/null || warn "CORAL: modprobe failed — modules will load on next boot"
    else
      info "CORAL: Build succeeded for ${target} — modules will load after reboot (running ${running})"
    fi
  else
    warn "CORAL: DKMS build failed for ${target} — /dev/apex_0 will be absent after reboot until manually rebuilt"
  fi
}

#######################################
# REMOTE: HOME ASSISTANT ALEXA_MEDIA PATCH
#######################################
check_alexa_media_patch() {
  local ha_host="root@192.168.4.222"
  local am_dir="/homeassistant/custom_components/alexa_media"
  local patch_script="${am_dir}/reapply_patch.sh"
  local ha_label="192.168.4.222"
  local ver_file="${DATA_DIR}/alexa_media.version"
  local -a ssh_opts=(-o BatchMode=yes -o ConnectTimeout=5)

  debug "ALEXA: Checking alexa_media update_last_called patch on ${ha_label}"

  # v4.3.0: "HA unreachable" and "patch script gone" are different problems.
  if ! ssh "${ssh_opts[@]}" "$ha_host" true 2>/dev/null; then
    warn "ALEXA: Cannot reach ${ha_label} over SSH — skipping"
    return
  fi

  local _ver="" _last=""
  _ver=$(ssh "${ssh_opts[@]}" "$ha_host" "cat '${am_dir}/manifest.json'" 2>/dev/null | awk -F'"' '/"version"/ {print $4; exit}') || true
  if [[ -z "$_ver" ]]; then
    info "ALEXA: alexa_media is not installed on ${ha_label} — nothing to check"
    return
  fi
  debug "ALEXA: alexa_media v${_ver} on ${ha_label}"

  if ! ssh "${ssh_opts[@]}" "$ha_host" "test -x '$patch_script'" 2>/dev/null; then
    [[ -r "$ver_file" ]] && _last=$(<"$ver_file")
    if [[ "$_last" != "$_ver" ]]; then
      warn "ALEXA: alexa_media v${_ver} on ${ha_label} has no reapply_patch.sh (a HACS update replaces the integration folder) — patch check skipped; confirm update_last_called still works, or restore the script"
      $DRY_RUN || { mkdir -p "$DATA_DIR" && printf '%s\n' "$_ver" > "$ver_file"; } || true
    else
      info "ALEXA: alexa_media v${_ver}: reapply_patch.sh still absent (already flagged for this version) — skipping"
    fi
    return
  fi

  if $DRY_RUN; then
    info "[DRY RUN] Would run reapply_patch.sh on ${ha_label}"
    return
  fi

  local _output
  if ! _output=$(ssh "${ssh_opts[@]}" "$ha_host" "$patch_script" 2>&1); then
    warn "ALEXA: reapply_patch.sh exited non-zero on ${ha_label} — manual check needed:"
    while IFS= read -r line; do warn "ALEXA: $line"; done <<< "$_output"
    return
  fi

  if echo "$_output" | grep -q "already present"; then
    debug "ALEXA: update_last_called patch already in place — no action needed"
  else
    warn "ALEXA: alexa_media patch was missing on ${ha_label} and has been reapplied (likely overwritten by a HACS update) — HA core restart required to take effect"
    while IFS= read -r line; do info "ALEXA: $line"; done <<< "$_output"
    local _r=$(( STATS[alexa_patch_reapplied] + 1 ))
    STATS[alexa_patch_reapplied]=$_r
  fi
}

#######################################
# UNMERGED CONFIG FILES (.pacnew / .pacsave)
#######################################
check_pacnew() {
  debug "PACNEW: Looking for unmerged .pacnew/.pacsave files under /etc"
  local -a files=()
  local f
  mapfile -t files < <(find /etc -xdev \( -name '*.pacnew' -o -name '*.pacsave' \) -not -path '/etc/pacman.d/gnupg/*' 2>/dev/null | sort)
  STATS[pacnew_files]=${#files[@]}
  if (( ${#files[@]} == 0 )); then
    debug "PACNEW: none found"
    return 0
  fi
  warn "PACNEW: ${#files[@]} unmerged config file(s) — compare with 'diff' or 'sudo pacdiff', then merge or delete:"
  for f in "${files[@]}"; do
    warn "PACNEW:   ${f} ($(date -r "$f" '+%F' 2>/dev/null || echo '?'))"
  done
}

#######################################
# REBOOT DETECTION
#######################################
check_reboot_needed() {
  local current_kernel installed_kernel reboot_needed=0

  current_kernel=$(uname -r)

  # Try known CachyOS/Arch kernel packages in priority order
  local kernel_pkg=""
  for pkg in linux-cachyos linux-cachyos-lts linux linux-lts linux-zen linux-hardened; do
    if pacman -Q "$pkg" >/dev/null 2>&1; then
      kernel_pkg="$pkg"
      break
    fi
  done

  if [[ -z "$kernel_pkg" ]]; then
    debug "Could not detect installed kernel package; skipping reboot check"
    echo 0
    return
  fi

  # v4.2.21: compare the FULL running release (uname -r, e.g. 7.3.6-1-cachyos)
  # with the newest installed kernel of the same pkgbase. Cutting the pacman
  # version at the first dash dropped pkgrel, so 7.3.6-1 -> 7.3.6-3 looked equal.
  local newest_dir="" running_base=""
  newest_dir=$(grep -lx "$kernel_pkg" /usr/lib/modules/*/pkgbase 2>/dev/null \
    | xargs -r -n1 dirname | xargs -r -n1 basename | sort -V | tail -n1) || true

  if [[ -d "/usr/lib/modules/${current_kernel}" ]]; then
    running_base=$(cat "/usr/lib/modules/${current_kernel}/pkgbase" 2>/dev/null) || true
  elif [[ -n "$newest_dir" ]]; then
    # The running kernel's module dir is gone: the package was replaced under it.
    reboot_needed=1
    debug "Running kernel ${current_kernel} has no /usr/lib/modules dir (replaced by ${newest_dir}) — reboot recommended"
  fi

  if [[ "$reboot_needed" -eq 0 ]]; then
    if [[ -n "$newest_dir" ]]; then
      debug "Running kernel: $current_kernel | Newest installed ($kernel_pkg): $newest_dir"
      if [[ -n "$running_base" && "$running_base" != "$kernel_pkg" ]]; then
        debug "Running kernel belongs to ${running_base}, not ${kernel_pkg} — skipping version comparison"
      elif [[ "$current_kernel" != "$newest_dir" ]]; then
        reboot_needed=1
        debug "Kernel mismatch detected (running ${current_kernel}, installed ${newest_dir}) — reboot recommended"
      fi
    else
      # Fallback: no pkgbase dir found; use the old version-prefix comparison
      # (e.g. 6.12.4.cachyos-1 -> 6.12.4.cachyos). Cannot see pkgrel-only bumps.
      installed_kernel=$(pacman -Q "$kernel_pkg" 2>/dev/null | awk '{print $2}' | cut -d- -f1)
      debug "Running kernel: $current_kernel | Installed ($kernel_pkg): $installed_kernel (fallback comparison)"
      if [[ "$current_kernel" != *"$installed_kernel"* ]]; then
        reboot_needed=1
        debug "Kernel mismatch detected — reboot recommended"
      fi
    fi
  fi

  echo "$reboot_needed"
}

# Should this reboot stop in HP's setup screen to install the staged BIOS?
# Setup waits for someone at the keyboard. If a remote reboot landed there by accident, the
# server and everything on it would stay down until somebody walked over. So a piped "yes"
# is not enough: it takes an answer typed at a terminal, or the --bios-setup option.
want_bios_setup() {
  if $BIOS_SETUP; then
    return 0
  fi
  # -t 0 is true only when a real terminal is attached, meaning a person is there to answer
  if [[ ! -t 0 ]]; then
    info "BIOS stays staged — not opening HP setup, because nobody is at a terminal to confirm (use --bios-setup)"
    return 1
  fi
  local answer=""
  read -rp "Open HP setup on this reboot to install the BIOS? Only say yes if you're at the laptop. (y/N): " answer || answer=""
  [[ "$answer" =~ ^[Yy]$ ]]
}

# Ask the firmware to open its setup screen on the next start, so nobody has to catch F10.
# The request clears itself after one start. Returns 1 if the firmware didn't accept it.
request_firmware_setup() {
  if $DRY_RUN; then
    info "[DRY RUN] Would ask the firmware to open HP setup"
    return 0
  fi
  bootctl reboot-to-firmware true >/dev/null 2>&1 || return 1
  # Read it back: bootctl prints "active" only when the request is really set
  [[ "$(bootctl reboot-to-firmware 2>/dev/null)" == "active" ]]
}

handle_reboot() {
  local reboot_needed open_setup=false
  reboot_needed=$(check_reboot_needed)

  # Also flag reboot if a BIOS update was staged
  if $BIOS_UPDATE_STAGED; then
    reboot_needed=1
    warn "HP BIOS update staged — it installs from HP setup during a reboot"
  fi

  if [[ "$reboot_needed" -eq 1 ]]; then
    check_coral_dkms
    if $INTERACTIVE; then
      warn "Kernel update detected — a reboot is recommended"
      choice=""
      read -rp "Reboot now? (containers and VMs are shut down first; containers restart after boot) (y/N): " choice || choice=""
      if [[ "$choice" =~ ^[Yy]$ ]]; then
        if $BIOS_UPDATE_STAGED && want_bios_setup; then
          open_setup=true
          # Shown now because the screen is dark by the time setup opens
          info "In HP setup, choose: Update System BIOS → Update System and Supported Device Firmware Using Local Media"
        fi
        shutdown_for_reboot || { warn "Reboot aborted — the pre-reboot shutdown could not be prepared"; return; }
        # Done last, so an aborted shutdown can't send some later, unrelated reboot into setup
        if $open_setup; then
          if request_firmware_setup; then
            info "HP setup will open by itself on this reboot"
          else
            warn "The firmware didn't accept the request to open setup — tap F10 as the laptop starts"
          fi
        fi
        info "Rebooting system..."
        $DRY_RUN && { info "[DRY RUN] Would reboot now"; return; }
        sync
        systemctl reboot
      else
        info "Reboot skipped by user"
      fi
    else
      warn "Kernel update detected — reboot recommended (run with --interactive to be prompted)"
    fi
  else
    info "No reboot required"
  fi
}

#######################################
# CORE FUNCTIONS
#######################################
sync_databases() {
  debug "Syncing package databases..."
  # Always sync DB even in dry-run — it is read-only and needed for accurate update counts
  # v4.2.15 fix: pacman -Sy requires root to write synced DB files. In dry-run
  # mode (or if invoked without sudo generally) EUID may not be 0, in which
  # case the sync silently failed and the whole update check was skipped.
  # Fall back to sudo -n (non-interactive) when not already root.
  local sync_cmd=(pacman -Sy --noconfirm)
  if [[ $EUID -ne 0 ]]; then
    sync_cmd=(sudo -n pacman -Sy --noconfirm)
  fi
  if ! timeout 60 "${sync_cmd[@]}" 2>/dev/null; then
    warn "Failed to sync package databases"
    return 1
  fi
  return 0
}


# -----------------------------------------------------------------------------
# resolve_aur_dep_conflicts [v4.1.3]
# Parses pacman dep-conflict stderr, identifies AUR-only offenders, rebuilds
# them via yay against freshly updated repo libs (e.g. boost/openssl soname
# bumps). Returns 0 if ≥1 package was rebuilt so the caller can retry.
# -----------------------------------------------------------------------------
resolve_aur_dep_conflicts() {
  local pacman_stderr="$1"

  local conflict_pkgs
  conflict_pkgs=$(echo "$pacman_stderr"     | grep -oP "required by \K[a-zA-Z0-9@._+\-]+"     | sort -u)

  if [[ -z "$conflict_pkgs" ]]; then
    warn "Dep-conflict detected but could not parse offending package names"
    return 1
  fi

  local aur_pkgs=()
  while IFS= read -r pkg; do
    if ! pacman -Si "$pkg" &>/dev/null; then
      aur_pkgs+=("$pkg")
    fi
  done <<< "$conflict_pkgs"

  if [[ ${#aur_pkgs[@]} -eq 0 ]]; then
    warn "Dep-conflict packages are all from repos — cannot auto-resolve"
    return 1
  fi

  info "AUR dep-conflict: rebuilding [${aur_pkgs[*]}] against new repo libs..."
  local rebuilt=0
  for pkg in "${aur_pkgs[@]}"; do
    debug "  yay --rebuild $pkg"
    if sudo -u "$AUR_USER" yay -S --rebuild --noconfirm --noprogressbar "$pkg"; then
      info "  [OK] $pkg rebuilt successfully"
      (( rebuilt++ )) || true
    else
      warn "  [FAIL] Could not rebuild $pkg — skipping"
    fi
  done

  [[ $rebuilt -gt 0 ]]
}
update_repo_packages() {
  if (( STATS[updates_repo] > 0 )); then
    info "Updating ${STATS[updates_repo]} repo package(s)..."
    # v4.1.3: dep-conflict auto-rebuild wrapper
    # pacman writes dep-resolution errors to stdout. We tee both streams to a
    # tempfile for post-run parsing while still showing output live.
    # set +e guards the pipeline so set -euo pipefail doesn't kill the script
    # before we can inspect the exit code and captured output.
    local _pac_tmp _pac_rc=0
    _pac_tmp=$(mktemp /tmp/pacman-upgrade.XXXXXX)
    set +e
    local _ignore_flag=""
    if [[ ${#IGNORE_PKGS[@]} -gt 0 ]]; then
      _ignore_flag="--ignore $(IFS=,; echo "${IGNORE_PKGS[*]}")"
      info "Ignoring packages: ${IGNORE_PKGS[*]}"
    fi
    LANG=C with_pacman_lock pacman -Su --noconfirm $_ignore_flag 2>&1 | tee "$_pac_tmp"
    _pac_rc=${PIPESTATUS[0]}
    set -e
    local _pac_output
    _pac_output=$(cat "$_pac_tmp")
    rm -f "$_pac_tmp"
    if [[ $_pac_rc -ne 0 ]]; then
      if echo "$_pac_output" | grep -q "could not satisfy dependencies"; then
        warn "Dep-conflict detected — attempting AUR auto-rebuild..."
        if resolve_aur_dep_conflicts "$_pac_output"; then
          info "Rebuild succeeded — retrying repo upgrade..."
          with_pacman_lock pacman -Su --noconfirm $_ignore_flag
          STATS[repo_applied]=${STATS[updates_repo]}
        else
          warn "Auto-rebuild failed — manual intervention required"
          return 1
        fi
      else
        warn "pacman upgrade failed (rc=$_pac_rc)"
        return 1
      fi
    else
      STATS[repo_applied]=${STATS[updates_repo]}
    fi
  else
    info "No repo updates to apply"
  fi
}

update_aur_packages() {
  if (( STATS[updates_aur] == 0 )); then
    info "No AUR updates to apply"
    return
  fi

  info "Updating ${STATS[updates_aur]} AUR package(s)..."

  # -Sua = AUR-only update (don't redo repo packages we already updated)
  if command -v paru >/dev/null 2>&1; then
    sudo -u "$AUR_USER" paru -Sua --noconfirm || warn "paru AUR update encountered errors"
  elif command -v yay >/dev/null 2>&1; then
    sudo -u "$AUR_USER" yay -Sua --noconfirm || warn "yay AUR update encountered errors"
  else
    debug "No AUR helper found; skipping AUR updates"
  fi
}

update_system() {
  if $SKIP_UPDATE; then
    info "Skipping system updates (--skip-update)"
    return
  fi

  sync_databases || {
    warn "Skipping update check due to sync failure"
    return
  }

  debug "Checking for system updates..."
  STATS[updates_repo]=$(count_repo_updates)
  STATS[updates_aur]=$(count_aur_updates)

  # Defensive numeric coercion
  STATS[updates_repo]=$((STATS[updates_repo] + 0))
  STATS[updates_aur]=$((STATS[updates_aur] + 0))

  # v4.2.20: hold back Plasma pkgs that are ahead of the SonicDE base (adds to IGNORE_PKGS)
  check_plasma_sonic_skew || true

  info "Repo updates available: ${STATS[updates_repo]}"
  info "AUR updates available:  ${STATS[updates_aur]}"

  if $DRY_RUN; then
    local _dry_ignore=""
    [[ ${#IGNORE_PKGS[@]} -gt 0 ]] && _dry_ignore=" (ignoring: ${IGNORE_PKGS[*]})"
    info "[DRY RUN] Would update ${STATS[updates_repo]} repo + ${STATS[updates_aur]} AUR packages${_dry_ignore}"
    return
  fi

  snapshot_pre
  update_repo_packages
  update_aur_packages
  snapshot_post
}

clean_cache() {
  info "Cleaning package cache (keeping $CACHE_VERSIONS versions)..."
  $DRY_RUN && { info "[DRY RUN] Would run: paccache -r -k$CACHE_VERSIONS"; return; }
  with_pacman_lock paccache -r -k"$CACHE_VERSIONS" || true
}

remove_orphans() {
  debug "Checking for orphaned packages..."
  local orphans
  orphans=$(pacman -Qtdq 2>/dev/null || true)
  if [[ -z "$orphans" ]]; then
    debug "No orphaned packages found"
    return
  fi
  local count
  count=$(echo "$orphans" | wc -l)
  info "Found $count orphaned package(s)"
  $DRY_RUN && { info "[DRY RUN] Would remove: $(echo "$orphans" | tr '\n' ' ')"; return; }
  # Read into array to avoid word-splitting surprises
  local -a orphan_list
  mapfile -t orphan_list <<< "$orphans"
  # shellcheck disable=SC2086
  with_pacman_lock pacman -Rns --noconfirm "${orphan_list[@]}"
}

clean_logs() {
  info "Cleaning old log files (older than $LOG_RETENTION_DAYS days)..."
  $DRY_RUN && { info "[DRY RUN] Would clean logs older than $LOG_RETENTION_DAYS days"; return; }
  find "$SYSTEM_LOG_DIR" -type f -name "*.log" -mtime +"$LOG_RETENTION_DAYS" -delete 2>/dev/null || true
  journalctl --vacuum-time="${LOG_RETENTION_DAYS}d" 2>/dev/null || true
}

clean_user_cache() {
  info "Cleaning user cache directories..."
  $DRY_RUN && { info "[DRY RUN] Would clean temporary files"; return; }
  systemd-tmpfiles --clean || true
  find "$VAR_TMP_DIR" -type f -mtime +7 -delete 2>/dev/null || true
}

#######################################
# HP BIOS UPDATE CHECK
#######################################

# Compare two dot-separated version strings. Returns 0 if $1 > $2.
version_gt() {
  local ver_a="$1" ver_b="$2"
  local -a a b
  IFS='.' read -ra a <<< "$ver_a"
  IFS='.' read -ra b <<< "$ver_b"
  local i
  for ((i=0; i<${#a[@]}; i++)); do
    (( 10#${a[i]:-0} > 10#${b[i]:-0} )) && return 0
    (( 10#${a[i]:-0} < 10#${b[i]:-0} )) && return 1
  done
  return 1
}

get_current_bios_version() {
  dmidecode -t bios 2>/dev/null \
    | grep "Version:" \
    | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' \
    | head -1
}

# Get HP's 4-char platform hex ID from DMI.
# Commercial HP systems store it in product_sku (e.g. "96J89AV" -> first 4 hex chars elsewhere,
# or directly in board product). Falls back to chassis-asset-tag if needed.
get_hp_platform_id() {
  # HP's platform (system board) ID is the DMI board name, e.g. 8B5F. The
  # product SKU (A19SVUC#ABA) is not it.
  tr -d '[:space:]' < /sys/class/dmi/id/board_name 2>/dev/null | tr '[:lower:]' '[:upper:]'
}

# Download HP's imagepal reference catalog for this platform and extract BIOS info.
# Outputs "VERSION SP_URL" on success, empty string on failure.
fetch_hp_bios_catalog() {
  local platform_id="$1"
  local work_dir="$2"
  local xml="${work_dir}/bios.xml"

  curl -sf --max-time 30 -L -A Mozilla/5.0 \
    "${HP_FTP_BASE}/pcbios/${platform_id}/${platform_id}.xml" -o "$xml" 2>/dev/null || return 0

  # Newest release: "VERSION BIN_URL SHA256"
  local rel ver bin sha
  rel=$(grep -oE '<Rel [^>]*>' "$xml" | sed 's/^<Rel Ver="//' | sort -V | tail -1) || return 0
  ver=${rel%%\"*}
  bin=$(grep -oE 'Bin="[^"]+"' <<< "$rel" | cut -d'"' -f2) || return 0
  sha=$(grep -oE 'Sha256="[0-9a-fA-F]{64}"' <<< "$rel" | cut -d'"' -f2) || return 0
  echo "${ver} ${HP_FTP_BASE}/pcbios/${platform_id}/${bin} ${sha,,}"
}

stage_bios_update() {
  local bin_url="$1"
  local work_dir="$2"
  local want_sha="$3"
  local bin_file="${work_dir}/firmware.bin"

  info "BIOS: Downloading $(basename "$bin_url")..."
  if ! curl -sfL --max-time 300 -A Mozilla/5.0 "$bin_url" -o "$bin_file"; then
    warn "BIOS: Download failed (URL: $bin_url)"
    return 1
  fi

  if ! echo "${want_sha}  ${bin_file}" | sha256sum -c --status; then
    warn "BIOS: SHA256 mismatch — not staging"
    return 1
  fi

  info "BIOS: Staging firmware to ${HP_DEVFW_PATH}/firmware.bin..."
  if ! mkdir -p "$HP_DEVFW_PATH" || ! cp "$bin_file" "${HP_DEVFW_PATH}/firmware.bin"; then
    warn "BIOS: Cannot write to ${HP_DEVFW_PATH} (ESP not mounted or full?)"
    return 1
  fi

  BIOS_UPDATE_STAGED=true
  STATS[bios_staged]=1
  info "BIOS: Update staged. To install it, reboot with --interactive while at the laptop — HP setup opens by itself"
  return 0
}

check_port_conflicts() {
  info "Checking for crash-looping services caused by port conflicts..."

  local failed_units unit restarts port_line last_err
  failed_units=$(systemctl list-units --type=service --state=running,failed --no-legend --plain 2>/dev/null | awk '{print $1}')

  local flagged=0
  while IFS= read -r unit; do
    [[ -z "$unit" ]] && continue
    restarts=$(systemctl show "$unit" -p NRestarts --value 2>/dev/null)
    if [[ "$restarts" =~ ^[0-9]+$ ]] && (( restarts >= 5 )); then
      port_line=$(journalctl -u "$unit" -n 50 --no-pager 2>/dev/null | grep -i "address already in use" | tail -1)

      # v4.2.17: tail the last actual error line so a flagged unit comes with
      # a concrete pointer instead of requiring a manual journalctl dig every
      # time. Prefer the last err-priority line; fall back to the last log
      # line if nothing was logged at err level.
      last_err=$(journalctl -u "$unit" -n 50 --no-pager -p err 2>/dev/null | tail -1)
      [[ -z "$last_err" ]] && last_err=$(journalctl -u "$unit" -n 5 --no-pager 2>/dev/null | tail -1)

      if [[ -n "$port_line" ]]; then
        warn "Port conflict detected: $unit has restarted $restarts times - $port_line"
        STATS[port_conflicts]=$(( ${STATS[port_conflicts]:-0} + 1 ))
        flagged=1
      elif (( restarts >= 15 )); then
        warn "Service $unit has restarted $restarts times with no port conflict message - investigate manually"
        [[ -n "$last_err" ]] && warn "  last log line: $last_err"
        STATS[port_conflicts]=$(( ${STATS[port_conflicts]:-0} + 1 ))
        flagged=1
      fi
    fi
  done <<< "$failed_units"

  if (( flagged == 0 )); then
    debug "No crash-looping services detected"
  else
    warn "Port/crash-loop check flagged $flagged service(s) - check for duplicate system+user level units (see elitebook-exec incident 2026-07-08)"
  fi
}

#######################################
# PYTHON / PIP COMPATIBILITY CHECK
#######################################
# A system Python version bump can silently break --user-installed pip
# packages with compiled C extensions (pydantic-core, cachetools, etc.) that
# were built against the old CPython ABI. This surfaced on 2026-09-15: a
# Python 3.14 bump broke pydantic/pydantic-core for elitebook-exec and
# llm-memory, and a separate cachetools/py-key-value-aio[memory] gap
# crash-looped letta-mcp-http. Neither was caught until the services were
# already down. This tries importing each known service's modules under the
# current python3 and flags anything that fails before it becomes a
# crash loop.
check_pydantic_compat() {
  info "Checking Python/pip compatibility for pip-dependent services..."

  local current_py
  current_py=$(python3 --version 2>&1)
  debug "PYCHECK: Running python3: $current_py"

  # Service name -> space-separated list of its compiled-extension imports.
  local -A PY_SERVICE_MODULES=(
    [elitebook-exec.service]="pydantic pydantic_core"
    [llm-memory.service]="pydantic pydantic_core"
    [letta-mcp-http.service]="cachetools"
  )

  local flagged=0
  local svc modules mod
  for svc in "${!PY_SERVICE_MODULES[@]}"; do
    if ! systemctl list-unit-files "$svc" 2>/dev/null | grep -q "$svc"; then
      debug "PYCHECK: $svc not installed on this host — skipping"
      continue
    fi

    # Test imports as the unit's configured User= (these services run as a
    # normal user with --user-installed packages under ~/.local, which root's
    # python3 cannot see). Skip, rather than false-alarm, if we can't become
    # that user non-interactively.
    local svc_user py_cmd=(python3)
    svc_user=$(systemctl show -p User --value "$svc" 2>/dev/null)
    [[ -z "$svc_user" ]] && svc_user="root"
    if [[ "$svc_user" != "$(id -un)" ]]; then
      if sudo -n -u "$svc_user" true >/dev/null 2>&1; then
        py_cmd=(sudo -n -u "$svc_user" -H python3)
      else
        debug "PYCHECK: cannot assume user '$svc_user' for $svc — skipping"
        continue
      fi
    fi
    debug "PYCHECK: $svc imports tested as user '$svc_user'"

    modules="${PY_SERVICE_MODULES[$svc]}"
    for mod in $modules; do
      if ! "${py_cmd[@]}" -c "import ${mod}" >/dev/null 2>&1; then
        warn "PYCHECK: $svc depends on '$mod', which fails to import for user '$svc_user' under $current_py — will crash-loop on next start/restart"
        STATS[pydantic_issues]=$(( STATS[pydantic_issues] + 1 ))
        flagged=1
      fi
    done
  done

  if (( flagged == 0 )); then
    debug "PYCHECK: All checked pip modules import cleanly under $current_py"
  else
    warn "PYCHECK: reinstall the affected package(s) with 'pip install --user --force-reinstall --no-cache-dir <pkg>', or pin the system Python version, then restart the affected service(s)."
  fi
}

# -----------------------------------------------------------------------------
# Plasma / SonicDE version-skew guard [v4.2.20]
# SonicDE ships its own Plasma base (sonic-workspace, 6.7.x) and its own
# libPlasma. The Arch/CachyOS repos track upstream Plasma, so a full upgrade
# can pull in upstream plasma-group packages newer than that base. Their
# applets link a libPlasma soname Sonic does not provide, fail to load, and
# show up as "Unknown" entries in the system tray.
#   check_plasma_sonic_skew() - pre-upgrade: hold back plasma-group updates
#                               that are ahead of the Sonic base
#   check_plasma_applets()    - post-upgrade: ldd every Plasma plugin
#   check_plasma_pins()       - warn about IgnorePkg pins Sonic has outgrown
# -----------------------------------------------------------------------------

# Prints the Plasma "major.minor" SonicDE is built on (e.g. 6.7), or nothing
# if sonic-workspace is not installed.
get_sonic_plasma_base() {
  local v
  v=$(pacman -Q sonic-workspace 2>/dev/null | awk '{print $2}') || true
  [[ -n "$v" ]] || return 0
  v="${v#*:}"   # strip epoch
  v="${v%-*}"   # strip pkgrel
  local -a p
  IFS=. read -ra p <<< "$v"
  if [[ -n "${p[0]:-}" && -n "${p[1]:-}" ]]; then
    echo "${p[0]}.${p[1]}"
  fi
  return 0
}

# plasma_ahead <pkg version> <base major.minor>
# True when the version has the same major as the base but a higher minor.
plasma_ahead() {
  local ver="${1#*:}" base="$2"
  ver="${ver%-*}"
  local -a v b
  IFS=. read -ra v <<< "$ver"
  IFS=. read -ra b <<< "$base"
  local vmaj="${v[0]:-0}" vmin="${v[1]:-0}" bmaj="${b[0]:-0}" bmin="${b[1]:-0}"
  vmaj="${vmaj%%[!0-9]*}"; vmin="${vmin%%[!0-9]*}"
  bmaj="${bmaj%%[!0-9]*}"; bmin="${bmin%%[!0-9]*}"
  (( 10#${vmaj:-0} == 10#${bmaj:-0} && 10#${vmin:-0} > 10#${bmin:-0} ))
}

load_plasma_group() {
  PLASMA_GROUP=()
  local _g _pkg
  while read -r _g _pkg; do
    if [[ -n "$_pkg" ]]; then
      PLASMA_GROUP["$_pkg"]=1
    fi
  done < <(pacman -Sg plasma 2>/dev/null)
  return 0
}

check_plasma_sonic_skew() {
  local base
  base=$(get_sonic_plasma_base)
  if [[ -z "$base" ]]; then
    debug "PLASMA: sonic-workspace not installed — skipping Plasma skew guard"
    return 0
  fi

  load_plasma_group
  if (( ${#PLASMA_GROUP[@]} == 0 )); then
    debug "PLASMA: 'plasma' group not found in sync databases — skipping skew guard"
    return 0
  fi

  local out
  out=$(timeout 60 pacman -Qu 2>/dev/null) || true

  local -a held=() held_desc=()
  local name oldv arrow newv rest
  while read -r name oldv arrow newv rest; do
    [[ "$arrow" == "->" ]] || continue
    [[ "$rest" == *"[ignored]"* ]] && continue
    [[ -n "${PLASMA_GROUP[$name]:-}" ]] || continue
    plasma_ahead "$newv" "$base" || continue
    held+=("$name")
    held_desc+=("$name ${oldv#*:} -> ${newv#*:}")
  done <<< "$out"

  if (( ${#held[@]} == 0 )); then
    debug "PLASMA: no pending Plasma updates ahead of the SonicDE base ($base)"
    return 0
  fi

  if $ALLOW_PLASMA_SKEW; then
    warn "PLASMA: ${#held[@]} pending Plasma package(s) are ahead of the SonicDE base ($base) but --allow-plasma-skew is set — NOT holding back: ${held[*]}"
    return 0
  fi

  warn "PLASMA: holding back ${#held[@]} Plasma package(s) newer than the SonicDE base ($base):"
  local d
  for d in "${held_desc[@]}"; do
    warn "PLASMA:   $d"
  done
  warn "PLASMA: Sonic ships its own libPlasma for $base; newer upstream applets fail to load and show as 'Unknown' in the tray. Use --allow-plasma-skew to override."

  local p q dup
  for p in "${held[@]}"; do
    dup=false
    for q in "${IGNORE_PKGS[@]:-}"; do
      if [[ "$q" == "$p" ]]; then dup=true; fi
    done
    if ! $dup; then IGNORE_PKGS+=("$p"); fi
  done

  STATS[plasma_held]=$(( STATS[plasma_held] + ${#held[@]} ))
  STATS[updates_repo]=$(( STATS[updates_repo] - ${#held[@]} ))
  if (( STATS[updates_repo] < 0 )); then STATS[updates_repo]=0; fi
  return 0
}

# Post-upgrade, read-only: a Plasma plugin whose libraries don't resolve will
# not load, and the tray shows it as "Unknown".
check_plasma_applets() {
  local plugin_root="/usr/lib/qt6/plugins/plasma"
  if [[ ! -d "$plugin_root" ]] || ! command -v ldd >/dev/null 2>&1; then
    debug "PLASMA: no Plasma plugin dir or no ldd — skipping applet check"
    return 0
  fi

  info "Checking Plasma plugins for unresolved libraries..."
  local f missing owner total=0 broken=0
  local -A bad_owners=()
  while IFS= read -r -d '' f; do
    total=$((total + 1))
    missing=$(ldd "$f" 2>/dev/null | awk '/not found/ {print $1}' | sort -u | tr '\n' ' ') || true
    [[ -n "${missing// /}" ]] || continue
    owner=$(pacman -Qqo "$f" 2>/dev/null) || owner="unowned"
    warn "PLASMA: $(basename "$f") [$owner] cannot resolve: ${missing% }"
    broken=$((broken + 1))
    bad_owners["$owner"]=1
  done < <(find "$plugin_root" -type f -name '*.so' -print0 2>/dev/null)

  STATS[plasma_broken]=$broken
  if (( broken == 0 )); then
    debug "PLASMA: all $total Plasma plugins resolve their libraries"
    return 0
  fi

  local base
  base=$(get_sonic_plasma_base)
  warn "PLASMA: $broken broken Plasma plugin(s) from: ${!bad_owners[*]} — they will show as 'Unknown' in the tray."
  warn "PLASMA: Fix: downgrade the package(s) to the ${base:-SonicDE-matching} build (check /var/cache/pacman/pkg), add them to IgnorePkg, then: systemctl --user restart plasma-plasmashell"
  return 0
}

# Warn-only: never edits /etc/pacman.conf.
check_plasma_pins() {
  local base
  base=$(get_sonic_plasma_base)
  [[ -n "$base" ]] || return 0

  local pins
  pins=$(pacman-conf IgnorePkg 2>/dev/null) || return 0
  [[ -n "$pins" ]] || return 0

  load_plasma_group
  local pin repo_ver
  local -a stale=()
  for pin in $pins; do
    [[ -n "${PLASMA_GROUP[$pin]:-}" ]] || continue
    repo_ver=$(pacman -Si "$pin" 2>/dev/null | awk '/^Version/ {print $3; exit}') || true
    [[ -n "$repo_ver" ]] || continue
    if ! plasma_ahead "$repo_ver" "$base"; then
      stale+=("$pin")
      warn "PLASMA: IgnorePkg pin '$pin' looks stale — repo version $repo_ver is no longer ahead of the SonicDE base ($base)"
    fi
  done

  if (( ${#stale[@]} > 0 )); then
    warn "PLASMA: remove from IgnorePkg in /etc/pacman.conf: ${stale[*]}"
  else
    debug "PLASMA: Plasma IgnorePkg pins are still needed (repo is ahead of Sonic $base)"
  fi
  return 0
}

check_btrfs_health() {
  info "Checking Btrfs metadata usage and subvolume health..."

  # One call in raw bytes so the unallocated-space math is exact integer
  # arithmetic instead of parsing GiB/TiB strings.
  local usage_out meta_line meta_pct unalloc_bytes unalloc_gib meta_high=false
  usage_out=$(sudo btrfs filesystem usage -b / 2>/dev/null) || true
  meta_line=$(echo "$usage_out" | grep -E "^Metadata," || true)
  if [[ -z "$meta_line" ]]; then
    debug "Could not read Btrfs metadata usage; skipping"
    return 0
  fi

  # Extract percentage like "91.80%" from "Metadata,DUP: Size:26843545600, Used:24641536000 (91.80%)"
  meta_pct=$(echo "$meta_line" | grep -oP '\(\K[0-9.]+(?=%\))' || true)

  # "Device unallocated:   709683630080" -> bytes (third whitespace-separated field)
  unalloc_bytes=$(echo "$usage_out" | awk '/Device unallocated:/ {print $3; exit}' || true)

  if [[ -n "$meta_pct" ]]; then
    debug "Btrfs metadata usage: ${meta_pct}% of allocated metadata chunks"
    if (( $(echo "$meta_pct > $BTRFS_META_NOTE_PCT" | bc -l 2>/dev/null || echo 0) )); then
      meta_high=true
    fi
  fi

  # Metadata fullness is measured against chunks that are already allocated,
  # and Btrfs just allocates another one when it needs it. What actually ends
  # in a surprise ENOSPC is running out of UNALLOCATED space, so warn on that;
  # a high percentage with room to grow only earns an INFO line.
  if [[ "$unalloc_bytes" =~ ^[0-9]+$ ]]; then
    unalloc_gib=$(( unalloc_bytes / 1073741824 ))
    debug "Btrfs unallocated space: ${unalloc_gib} GiB (warn below ${BTRFS_UNALLOC_WARN_GIB} GiB)"
    if (( unalloc_gib < BTRFS_UNALLOC_WARN_GIB )); then
      warn "Btrfs unallocated space is low: ${unalloc_gib} GiB (metadata ${meta_pct:-unknown}% full) -- new chunks can't be allocated much longer; free space or prune snapshots, then consider a balance"
    elif $meta_high; then
      info "Btrfs metadata is ${meta_pct}% of its allocated chunks, but ${unalloc_gib} GiB is unallocated so it can grow -- no balance needed"
    fi
  elif $meta_high; then
    # Unallocated space unreadable: fall back to the old percentage-only warning
    warn "Btrfs metadata usage is high: ${meta_pct}% (unallocated space unreadable) -- consider a balance pass or check for orphaned subvolumes"
  fi

  # Flag anything that looks like a manual rollback/backup tree left behind.
  # Known-good subvolumes (@, @home, @root, @srv, @cache, @tmp, @log, @snapshots
  # and their nested children) are NOT matched by this pattern.
  local orphans
  orphans=$(sudo btrfs subvolume list / 2>/dev/null \
    | awk '{print $NF}' \
    | grep -E '^@.*(_old|_pre_rollback|_rollback|_backup|_failed)' \
    | grep -vE '/' \
    | sort -u) || true

  if [[ -n "$orphans" ]]; then
    local orphan_count
    orphan_count=$(echo "$orphans" | wc -l)
    warn "Found ${orphan_count} orphaned-looking Btrfs subvolume root(s) outside normal naming:"
    while IFS= read -r o; do
      warn "  -> $o"
    done <<< "$orphans"
    warn "Not auto-deleted -- review manually: sudo btrfs subvolume list / | grep '<name>'"
    warn "If confirmed unneeded, delete nested children bottom-up before the parent."
  else
    debug "No orphaned rollback/backup subvolume trees detected"
  fi
}

check_bios_update() {
  if $SKIP_BIOS_CHECK; then
    debug "BIOS: Check skipped (--skip-bios-check)"
    return
  fi

  # dmidecode and fwupdmgr both require root; skip entirely in dry-run
  if $DRY_RUN; then
    info "[DRY RUN] Would check for HP BIOS updates (requires root, skipped)"
    return
  fi

  if ! command -v dmidecode >/dev/null 2>&1; then
    debug "BIOS: dmidecode not found, skipping check"
    return
  fi

  info "Checking for HP BIOS updates..."

  local current_ver
  current_ver=$(get_current_bios_version)
  if [[ -z "$current_ver" ]]; then
    warn "BIOS: Cannot determine current version — skipping"
    return
  fi
  info "BIOS: Current version: ${current_ver}"

  # --- Pass 1: try fwupd / LVFS ---
  if command -v fwupdmgr >/dev/null 2>&1; then
    local fwupd_ver
    fwupd_ver=$(timeout 30 fwupdmgr get-updates 2>/dev/null \
      | grep -A 10 "System Firmware" \
      | grep "Available version:" \
      | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' \
      | head -1)

    if [[ -n "$fwupd_ver" ]]; then
      info "BIOS: fwupd reports update available: ${current_ver} → ${fwupd_ver}"
      if ! $DRY_RUN; then
        if fwupdmgr update --no-reboot-check 2>/dev/null; then
          BIOS_UPDATE_STAGED=true
          STATS[bios_staged]=1
          info "BIOS: fwupd staged update. Reboot required."
        else
          warn "BIOS: fwupd update staging failed — trying HP FTP fallback"
        fi
      else
        info "[DRY RUN] Would apply BIOS update via fwupd (${current_ver} → ${fwupd_ver})"
      fi
      $BIOS_UPDATE_STAGED && return
    else
      debug "BIOS: No update on LVFS, trying HP FTP catalog"
    fi
  fi

  # --- Pass 2: HP FTP imagepal catalog ---
  local platform_id
  platform_id=$(get_hp_platform_id)
  if [[ -z "$platform_id" || ${#platform_id} -ne 4 ]]; then
    info "BIOS: Could not detect HP platform ID (got '${platform_id}') — skipping FTP check"
    info "BIOS: Check manually: https://support.hp.com/us-en/drivers/hp-elitebook-645-14-inch-g10-notebook-pc/2101880055"
    return
  fi
  debug "BIOS: Platform ID: ${platform_id}"

  local work_dir
  work_dir=$(mktemp -d /var/tmp/hp-bios-XXXXXX)
  # shellcheck disable=SC2064
  trap "rm -rf '${work_dir}'" RETURN

  local catalog_info
  catalog_info=$(fetch_hp_bios_catalog "$platform_id" "$work_dir")

  if [[ -z "$catalog_info" ]]; then
    info "BIOS: HP catalog unavailable for platform ${platform_id}"
    info "BIOS: Check manually: https://support.hp.com/us-en/drivers/hp-elitebook-645-14-inch-g10-notebook-pc/2101880055"
    return
  fi

  local latest_ver bin_url bin_sha
  latest_ver=$(echo "$catalog_info" | awk '{print $1}')
  bin_url=$(echo "$catalog_info" | awk '{print $2}')
  bin_sha=$(echo "$catalog_info" | awk '{print $3}')

  info "BIOS: Latest available: ${latest_ver}"

  if ! version_gt "$latest_ver" "$current_ver"; then
    info "BIOS: Already up to date (${current_ver})"
    return
  fi

  info "BIOS: Update available: ${current_ver} → ${latest_ver}"

  if $DRY_RUN; then
    info "[DRY RUN] Would download and stage BIOS update from ${bin_url}"
    return
  fi

  stage_bios_update "$bin_url" "$work_dir" "$bin_sha" \
    || warn "BIOS: Staging failed — update manually from HP support site"
}

#######################################
# BROKEN SHARED LIBRARY SCAN
#######################################
scan_broken_links() {
  if $SKIP_BROKEN_LINKS; then
    info "Broken library scan skipped (--skip-broken-links)"
    return
  fi

  # In non-interactive / cron mode skip the prompt entirely and just run the scan.
  # In interactive mode, ask with a 10-second timeout; no answer = skip.
  local do_scan=true
  if $INTERACTIVE; then
    local answer=""
    echo "" >&2
    # Print prompt directly to /dev/tty so it always appears even when stderr is redirected
    printf '%s' "$(date '+%F %T') [INFO] Run broken shared library scan? [Y/n] (auto-skip in 10s): " >/dev/tty
    if read -r -t 10 answer </dev/tty 2>/dev/null; then
      # Got input — treat empty or Y/y as yes, anything else as no
      if [[ -n "$answer" && ! "$answer" =~ ^[Yy]$ ]]; then
        do_scan=false
      fi
    else
      # Timeout — print a newline so the next log line isn't on the same line
      printf '\n' >/dev/tty
      info "No response in 10 seconds — skipping broken library scan"
      do_scan=false
    fi
  fi

  if ! $do_scan; then
    return
  fi

  info "Scanning for broken shared library links..."

  if ! command -v ldconfig >/dev/null 2>&1; then
    warn "ldconfig not found; cannot scan for broken libraries"
    return
  fi

  local broken_count=0

  # Build the ldconfig cache fresh, then check every installed binary/library
  # for unresolvable soname dependencies.
  local tmpout
  tmpout=$(mktemp /var/tmp/broken-libs-XXXXXX)
  # shellcheck disable=SC2064
  trap "rm -f '${tmpout}'" RETURN

  if $DRY_RUN; then
    info "[DRY RUN] Would run: ldconfig + check all ELF binaries for missing sonames"
    return
  fi

  # Refresh ldconfig cache first so we don't get false positives from a stale cache.
  # Must run as root; fall back to unprivileged if sudo unavailable (e.g. in hooks).
  sudo ldconfig 2>/dev/null || ldconfig 2>/dev/null || true

  # Known false positives: cross-name symlinks whose soname doesn't appear in the
  # ldconfig cache by the aliased name but resolve correctly at runtime via /usr/lib.
  local -a SENTRY_IGNORE=(
    "libvapoursynth-script.so.0"  # symlink -> libvsscript.so; resolves fine via /usr/lib
  )

  # Directories with large non-ELF file counts, excluded from the file(1) scan
  # itself (before the ELF filter runs) so we don't waste time running `file`
  # on tens of thousands of assets that will never be ELF binaries.
  local -a SCAN_EXCLUDE_PATHS=(
    "/usr/share/kicad/"   # footprints/symbols/3dmodels — text/step files, never ELF
  )

  # Path prefixes to skip entirely — ELFs in these directories use internal pseudo-DLLs
  # or non-standard linking that ldd cannot resolve but which work fine at runtime.
  #
  # /usr/lib/systemd/ note: private plugin libs (e.g. libsystemd-core.so ->
  # libsystemd-shared.so) sit right next to their dependencies but outside ld.so's
  # default search path; they resolve via $ORIGIN-relative loading at runtime.
  local -a SENTRY_IGNORE_PATHS=(
    "/usr/lib/wine/"        # Wine x86_64-unix .so files reference ntdll.so/win32u.so internally
    "/usr/lib/syslinux/"    # COM32 modules use syslinux's own object loader, not ld.so
    "/usr/lib/systemd/"     # private plugin libs resolve via $ORIGIN, not ld.so's search path
    "/opt/zen-browser-bin/" # Gecko bundled libs resolve via xul.so's internal relative loading
    "/usr/lib/floorp/"      # same Gecko internal-loading pattern as zen-browser-bin above
  )

  # ldd-based scan: iterate over all ELF files owned by pacman packages
  while IFS= read -r elf; do
    # Skip ELFs under ignored path prefixes (e.g. Wine pseudo-DLLs)
    local path_ignored=false
    for ignore_path in "${SENTRY_IGNORE_PATHS[@]}"; do
      [[ "$elf" == "$ignore_path"* ]] && path_ignored=true && break
    done
    $path_ignored && continue

    local ldd_out
    ldd_out=$(ldd "$elf" 2>/dev/null) || continue
    if echo "$ldd_out" | grep -q "not found"; then
      local missing
      missing=$(echo "$ldd_out" | awk '/not found/{print $1}' | sort -u | tr '\n' ' ')
      # Filter out known-ignored sonames
      local filtered_missing=""
      for soname in $missing; do
        local ignored=false
        for ignore_pat in "${SENTRY_IGNORE[@]}"; do
          [[ "$soname" == "$ignore_pat" ]] && ignored=true && break
        done
        $ignored || filtered_missing+="$soname "
      done
      [[ -z "${filtered_missing// }" ]] && continue
      printf '%s: %s\n' "$elf" "$filtered_missing" >> "$tmpout"
      (( broken_count++ )) || true
    fi
  done < <(pacman -Ql 2>/dev/null \
    | awk '{print $2}' \
    | sort -u \
    | grep -vE "^($(IFS='|'; echo "${SCAN_EXCLUDE_PATHS[*]}"))" \
    | xargs -d'\n' file -L 2>/dev/null \
    | awk -F': ' '/ELF.*dynamically linked/{print $1}')

  if [[ $broken_count -eq 0 ]]; then
    info "No broken shared library links found"
  else
    warn "Found $broken_count ELF file(s) with missing shared libraries:"
    while IFS= read -r line; do
      warn "  $line"
    done < "$tmpout"
    warn "Run 'fix_broken_libs.py' or reinstall the affected packages to resolve."
    local _ec=$(( STATS[error_count] + broken_count ))
    STATS[error_count]=$_ec
  fi
}

#######################################
# ROLLING RUN LOG
#######################################
# Appends a one-line summary record to a persistent TSV log after every run.
# Columns (tab-separated):
#   timestamp  mode  kernel  repo_updates  aur_updates  pkgs_removed  errors  bios_staged  log_path
ROLLING_LOG_FILE="/var/log/archos-cleanup/run-history.log"

write_rolling_log() {
  local mode="live"
  $DRY_RUN && mode="dry-run"

  local kernel_ver ts record target
  kernel_ver=$(uname -r)
  ts=$(date '+%F %T')

  record=$(printf '%s\t%s\t%s\t%d\t%d\t%d\t%d\t%d\t%s' \
    "$ts" "$mode" "$kernel_ver" \
    "${STATS[repo_applied]}" "${STATS[updates_aur]}" \
    "${STATS[packages_removed]}" "${STATS[error_count]}" \
    "${STATS[bios_staged]}" "${AUTO_LOG_FILE:-n/a}")

  # Dry-runs can't write to /var/log (no root); use user log dir instead
  if $DRY_RUN; then
    target="${HOME}/.local/log/cachyos-maintenance/run-history.log"
  else
    target="$ROLLING_LOG_FILE"
  fi

  # Ensure log directory exists (may be absent on first live run or after log rotation)
  mkdir -p "$(dirname "$target")" || { warn "Could not create rolling log dir: $(dirname "$target")"; return; }

  # Write TSV header if the file is new/empty
  if [[ ! -s "$target" ]]; then
    printf '%s\n' "# timestamp\tmode\tkernel\trepo_updates\taur_updates\tpkgs_removed\terrors\tbios_staged\tlog_path" >> "$target" \
      || warn "Could not write rolling log header: $target"
  fi

  if printf '%s\n' "$record" >> "$target"; then
    info "Rolling log updated: $target"
  else
    warn "Could not write to rolling log: $target"
  fi
}


#######################################
# MAIN
#######################################
main() {
  parse_args "$@"

  # v4.3.0: boot-time mode used by archos-restore-containers.service
  if $RESTORE_CONTAINERS; then
    if $DRY_RUN; then
      AUTO_LOG_FILE=""
    else
      [[ $EUID -eq 0 ]] || { echo "Must be run as root"; exit 1; }
      mkdir -p "$AUTO_LOG_DIR"
      AUTO_LOG_FILE="${AUTO_LOG_DIR}/$(date '+%F_%H-%M-%S')_restore.log"
    fi
    info "Starting $SCRIPT_NAME v$SCRIPT_VERSION (--restore-containers)"
    restore_containers_after_boot
    return
  fi

  # Auto-log: dry-run goes to ~/.local/log to avoid requiring root
  local _run_type="live"
  local _log_dir="$AUTO_LOG_DIR"
  if $DRY_RUN; then
    _run_type="dry-run"
    _log_dir="${HOME}/.local/log/cachyos-maintenance"
  fi
  mkdir -p "$_log_dir"
  AUTO_LOG_FILE="${_log_dir}/$(date '+%F_%H-%M-%S')_${_run_type}.log"
  touch "$AUTO_LOG_FILE" || { echo "Cannot write auto-log: $AUTO_LOG_FILE"; exit 1; }

  # Initialize optional extra log file if specified
  if [[ -n "$LOG_FILE" ]]; then
    mkdir -p "$(dirname "$LOG_FILE")"
    touch "$LOG_FILE" || { echo "Cannot write to log file: $LOG_FILE"; exit 1; }
    info "Also logging to: $LOG_FILE"
  fi

  check_root

  info "Starting $SCRIPT_NAME v$SCRIPT_VERSION"
  info "Auto-log: $AUTO_LOG_FILE"
  $DRY_RUN    && warn "DRY RUN MODE — No changes will be made"
  $INTERACTIVE && info "Interactive mode enabled"
  # v4.3.1: --interactive installs/enables the post-boot restore unit up front (idempotent), so it is
  # in place before any reboot is offered, not only inside shutdown_for_reboot().
  if $INTERACTIVE; then
    ensure_restore_unit || warn "Could not install the post-boot restore unit - a reboot from this run will be refused until it can be"
  fi
  $ENABLE_BACKUPS || warn "Backups disabled"
  debug "Log level: $LOG_LEVEL"

  STATS[packages_before]=$(pacman -Q | wc -l | tr -d '[:space:]')
  debug "Current package count: ${STATS[packages_before]}"

  # Each step is guarded with || so a non-fatal failure in one step
  # (e.g. a pacman transaction error) can't silently abort every step
  # after it under `set -e`. See error() history note above -- this is
  # the same class of bug, just at the main() call-site level.
  update_system           || { STATS[error_count]=$((STATS[error_count] + 1)); warn "update_system step failed - continuing with remaining checks"; }
  check_plasma_applets    || { STATS[error_count]=$((STATS[error_count] + 1)); warn "check_plasma_applets step failed - continuing"; }
  check_plasma_pins       || { STATS[error_count]=$((STATS[error_count] + 1)); warn "check_plasma_pins step failed - continuing"; }
  check_pydantic_compat   || { STATS[error_count]=$((STATS[error_count] + 1)); warn "check_pydantic_compat step failed - continuing"; }
  check_bios_update       || { STATS[error_count]=$((STATS[error_count] + 1)); warn "check_bios_update step failed - continuing"; }
  check_alexa_media_patch || { STATS[error_count]=$((STATS[error_count] + 1)); warn "check_alexa_media_patch step failed - continuing"; }
  check_port_conflicts    || { STATS[error_count]=$((STATS[error_count] + 1)); warn "check_port_conflicts step failed - continuing"; }
  check_btrfs_health      || { STATS[error_count]=$((STATS[error_count] + 1)); warn "check_btrfs_health step failed - continuing"; }
  check_pacnew            || { STATS[error_count]=$((STATS[error_count] + 1)); warn "check_pacnew step failed - continuing"; }
  clean_cache             || { STATS[error_count]=$((STATS[error_count] + 1)); warn "clean_cache step failed - continuing"; }
  remove_orphans          || { STATS[error_count]=$((STATS[error_count] + 1)); warn "remove_orphans step failed - continuing"; }
  clean_logs              || { STATS[error_count]=$((STATS[error_count] + 1)); warn "clean_logs step failed - continuing"; }
  clean_user_cache        || { STATS[error_count]=$((STATS[error_count] + 1)); warn "clean_user_cache step failed - continuing"; }
  scan_broken_links       || { STATS[error_count]=$((STATS[error_count] + 1)); warn "scan_broken_links step failed - continuing"; }

  STATS[packages_after]=$(pacman -Q | wc -l | tr -d '[:space:]')
  STATS[packages_removed]=$((STATS[packages_before] - STATS[packages_after]))

  info "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  info "Summary:"
  if (( STATS[repo_applied] < STATS[updates_repo] )); then
    info "  Repo updates applied:   ${STATS[repo_applied]} / ${STATS[updates_repo]} available (see warnings above)"
  else
    info "  Repo updates applied:   ${STATS[repo_applied]}"
  fi
  info "  AUR updates applied:    ${STATS[updates_aur]}"
  info "  BIOS update staged:     ${STATS[bios_staged]}"
  info "  Coral DKMS rebuilt:     ${STATS[dkms_rebuilt]}"
  info "  Alexa patch reapplied:  ${STATS[alexa_patch_reapplied]}"
  info "  Python/pip compat issues: ${STATS[pydantic_issues]}"
  info "  Plasma pkgs held back:  ${STATS[plasma_held]}"
  info "  Plasma plugins broken:  ${STATS[plasma_broken]}"
  info "  Unmerged .pacnew files: ${STATS[pacnew_files]}"
  info "  Packages removed:       ${STATS[packages_removed]}"
  info "  Errors encountered:     ${STATS[error_count]}"
  info "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  info "Cleanup complete"
  info "Full log saved to: $AUTO_LOG_FILE"

  write_rolling_log

  # Reboot check always runs; prompt only in interactive mode
  handle_reboot
}

main "$@"
