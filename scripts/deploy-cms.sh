#!/usr/bin/env bash
# Deploys the CloudIA CMS service of a site with the version rule of the built-in updater
# (docs/UPDATER.md section 5): start the higher of the git baseline and the version the updater
# installed last, never a lower one. With the host helper that is
# /var/lib/cloudia-updater/<instance>/version; with the cms-updater sidecar (a project that has
# that service) it is the sidecar's mirror in cloudia-updater-host/, which only the sidecar
# mounts. The CMS-writable cloudia-updater/ directory is never read. Copy this file into the site
# repository and adjust the settings below.
#
# skzic: the CloudIA CMS 2.x template (/opt/cloudia-updater/deploy-cms.sh), with this site's
# settings: host helper instance skzic, docker-compose.prod.yml, backups outside /var/www/html.
#
#   ./scripts/deploy-cms.sh             # wait for a running update, pull and start the cms service
#   ./scripts/deploy-cms.sh version     # print the version to start, for other compose commands:
#   export CLOUDIA_CMS_VERSION=$(./scripts/deploy-cms.sh version)
#
# Or source it from an existing deploy script and call cms_effective_version and cms_deploy.
# cms_deploy waits for a running update (the updater's lock), exports CLOUDIA_CMS_VERSION, checks
# that the directories the containers write belong to the right user, then pulls and starts the
# service, and the sidecar when the project has one.

# --- Settings (environment variables override them; paths are relative to CMS_COMPOSE_DIR)
CMS_INSTANCE=${CMS_INSTANCE:-skzic}                 # the --instance given to install.sh
# The repository root, so the script works from any directory.
CMS_COMPOSE_DIR=${CMS_COMPOSE_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)} # where docker compose runs
CMS_BASELINE_FILE=${CMS_BASELINE_FILE:-cloudia/cms-version} # tracked git baseline
# Must match the cms volume in docker-compose.prod.yml (${CMS_BACKUP_DIR:-...}).
CMS_BACKUPS_DIR=${CMS_BACKUPS_DIR:-${CMS_BACKUP_DIR:-/home/jamie/cms-backups/skzic}} # mounted at /app/backups
CMS_UPDATER_DIR=${CMS_UPDATER_DIR:-cloudia-updater}         # mounted at /app/updater
CMS_MIRROR_DIR=${CMS_MIRROR_DIR:-cloudia-updater-host}      # the sidecar's /mirror
CMS_SERVICE=${CMS_SERVICE:-cms}
CMS_SIDECAR_SERVICE=${CMS_SIDECAR_SERVICE:-cms-updater} # its presence selects sidecar mode
CMS_STATE_DIR=${CMS_STATE_DIR:-/var/lib/cloudia-updater/$CMS_INSTANCE}
CMS_LOCK_WAIT=${CMS_LOCK_WAIT:-600} # seconds to wait for a running update
CMS_UID=${CMS_UID:-1000}            # the container user (node)
CMS_MIRROR_UID=${CMS_MIRROR_UID:-0} # the sidecar's user (root)
# The compose command; set the array before sourcing to add --env-file, -f or -p.
if ! declare -p CMS_COMPOSE >/dev/null 2>&1; then CMS_COMPOSE=(docker compose -f docker-compose.prod.yml); fi

SEMVER_RE='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'

# Prints the version on the first line of a file, or nothing when it is missing.
cms_read_version() {
  local v=''
  [[ -f $1 ]] || return 0
  IFS= read -r v <"$1" || true
  v=${v//[[:space:]]/}
  if [[ ! $v =~ $SEMVER_RE ]]; then
    echo "deploy-cms: $1 does not hold a version like 1.4.0" >&2
    return 1
  fi
  printf '%s' "$v"
}

# True when strict semver $1 is greater than $2 (numeric per part, no sort -V).
cms_version_gt() {
  local -a a b
  local i
  IFS=. read -r -a a <<<"$1"
  IFS=. read -r -a b <<<"$2"
  for i in 0 1 2; do
    if ((10#${a[i]} > 10#${b[i]})); then return 0; fi
    if ((10#${a[i]} < 10#${b[i]})); then return 1; fi
  done
  return 1
}

# Compose commands that only read the project. The compose file requires CLOUDIA_CMS_VERSION, which
# isn't known yet here, so any value does: nothing is started with it.
cms_compose_read() { CLOUDIA_CMS_VERSION=${CLOUDIA_CMS_VERSION:-0.0.0} "${CMS_COMPOSE[@]}" "$@"; }
# True when the compose project has the cms-updater sidecar; fails the deploy when the project
# can't be read, rather than guessing the host helper's rules.
cms_has_sidecar() {
  local services
  if ! services=$(cms_compose_read config --services 2>/dev/null); then
    echo "deploy-cms: docker compose config failed in $PWD; can't tell whether the site uses the updater sidecar" >&2
    exit 1
  fi
  grep -qxF -- "$CMS_SIDECAR_SERVICE" <<<"$services"
}
# True when the sidecar's container exists (it has started at least once).
cms_sidecar_created() {
  [[ -n $(cms_compose_read ps -a -q "$CMS_SIDECAR_SERVICE" 2>/dev/null) ]]
}

# The sidecar's mirrored version: a regular file owned by the sidecar's user, never a link,
# holding a version or nothing (no install yet). A missing mirror is an error once the sidecar
# has run, since its first run writes it. Its content is never printed.
cms_read_mirror() {
  local file=$CMS_MIRROR_DIR/version owner v=''
  if [[ -L $file ]]; then
    echo "deploy-cms: $file is a symlink; refusing it" >&2
    return 1
  fi
  if [[ ! -e $file ]]; then
    if cms_sidecar_created; then
      echo "deploy-cms: $file is missing although the $CMS_SIDECAR_SERVICE service exists; see docker compose logs $CMS_SIDECAR_SERVICE" >&2
      return 1
    fi
    return 0
  fi
  if [[ ! -f $file ]]; then
    echo "deploy-cms: $file is not a regular file" >&2
    return 1
  fi
  owner=$(stat -c %u -- "$file") || return 1
  if [[ $owner != "$CMS_MIRROR_UID" ]]; then
    echo "deploy-cms: $file is owned by uid $owner, not $CMS_MIRROR_UID; refusing it" >&2
    return 1
  fi
  IFS= read -r v <"$file" || true
  v=${v//[[:space:]]/}
  if [[ -n $v && ! $v =~ $SEMVER_RE ]]; then
    echo "deploy-cms: $file does not hold a version" >&2
    return 1
  fi
  printf '%s' "$v"
}

# Prints the highest of the baseline and the updater's version file: the sidecar's mirror (and a
# host helper's file, as when moving to the sidecar) in sidecar mode, the host helper's otherwise.
# Fails when none holds a version, or when one is damaged: starting another could be a downgrade.
cms_effective_version() (
  cd "$CMS_COMPOSE_DIR" || exit 1
  base=$(cms_read_version "$CMS_BASELINE_FILE") || exit 1
  state=$(cms_read_version "$CMS_STATE_DIR/version") || exit 1
  mirror=''
  # The mirror directory exists once a sidecar has been set up (deploy-cms.sh or the sidecar makes
  # it). Without it there is no mirror to read, so a project compose can't read is taken as a
  # host-helper site, which can run `version` without the --env-file or -f its own deploy script
  # passes to compose. A project compose can read is still checked: a sidecar that has run with
  # its mirror gone (a re-clone, git clean) would otherwise start the older baseline.
  if [[ -e $CMS_MIRROR_DIR || -L $CMS_MIRROR_DIR ]]; then
    if cms_has_sidecar; then mirror=$(cms_read_mirror) || exit 1; fi
  elif (cms_has_sidecar) 2>/dev/null && cms_sidecar_created; then
    echo "deploy-cms: $CMS_MIRROR_DIR is missing although the $CMS_SIDECAR_SERVICE service exists; see docker compose logs $CMS_SIDECAR_SERVICE" >&2
    exit 1
  fi
  version=$base
  for v in "$state" "$mirror"; do
    if [[ -n $v ]] && { [[ -z $version ]] || cms_version_gt "$v" "$version"; }; then version=$v; fi
  done
  if [[ -z $version ]]; then
    echo "deploy-cms: no version: create $CMS_BASELINE_FILE (for example 1.4.0) and commit it" >&2
    exit 1
  fi
  updater=${state:-none}
  [[ -n $mirror ]] && updater="${mirror} (sidecar)"
  echo "deploy-cms: CloudIA CMS $version (baseline ${base:-none}, updater $updater)" >&2
  printf '%s\n' "$version"
)

# Makes a bind-mounted directory exist and belong to <uid>.
cms_owned_dir() {
  local dir=$1 uid=$2 owner
  [[ $dir == /* ]] || dir=$PWD/$dir
  if [[ -L $dir ]]; then
    echo "deploy-cms: $dir is a symlink; refusing it" >&2
    return 1
  fi
  if [[ ! -d $dir ]]; then
    if ((EUID == 0)); then
      mkdir -p "$dir" || return 1
    else
      echo "deploy-cms: $dir does not exist. Create it for uid $uid:" >&2
      echo "  sudo mkdir -p $(printf '%q' "$dir") && sudo chown $uid:$uid $(printf '%q' "$dir")" >&2
      return 1
    fi
  fi
  owner=$(stat -c '%u:%g' "$dir") || return 1
  [[ $owner == "$uid:$uid" ]] && return 0
  if ((EUID == 0)); then
    chown "$uid:$uid" "$dir" || return 1
    return 0
  fi
  echo "deploy-cms: $dir is owned by $owner, not uid $uid. Run:" >&2
  echo "  sudo chown $uid:$uid $(printf '%q' "$dir")" >&2
  return 1
}

# The updater's lock. Sidecar: cloudia-updater-host/lock, which the sidecar takes for every run.
# Host helper: /run/cloudia-updater/<instance>.lock, or STATE_DIR/lock where /run is not writable.
# Prints nothing when there is none yet and none can be created (no updater has run).
# $1 is the mode, host or sidecar. A 1.x deploy script that sources this file and calls it without
# one gets the mode of the compose project, or host when the project can't be read (as in 1.x).
cms_lock_file() {
  local run=/run/cloudia-updater mode=${1:-}
  if [[ -z $mode ]]; then
    mode=host
    if [[ -e $CMS_MIRROR_DIR || -L $CMS_MIRROR_DIR ]] && (cms_has_sidecar) 2>/dev/null; then mode=sidecar; fi
  fi
  if [[ $mode == sidecar ]]; then
    if [[ -e $CMS_MIRROR_DIR/lock || -w $CMS_MIRROR_DIR ]]; then printf '%s' "$CMS_MIRROR_DIR/lock"; fi
  elif ((EUID == 0)) && mkdir -p "$run" 2>/dev/null; then
    printf '%s' "$run/$CMS_INSTANCE.lock"
  elif [[ -e $run/$CMS_INSTANCE.lock ]]; then
    printf '%s' "$run/$CMS_INSTANCE.lock"
  elif [[ -e $CMS_STATE_DIR/lock ]]; then
    printf '%s' "$CMS_STATE_DIR/lock"
  elif [[ -d $run && -w $run ]]; then
    printf '%s' "$run/$CMS_INSTANCE.lock"
  fi
}

# Runs in a subshell, so the lock is released when it returns. Every step checks its own result:
# set -e does not apply when the caller writes `cms_deploy || ...`.
cms_deploy() (
  cd "$CMS_COMPOSE_DIR" || exit 1
  mode=host
  cms_has_sidecar && mode=sidecar

  owned=1
  cms_owned_dir "$CMS_BACKUPS_DIR" "$CMS_UID" || owned=0
  cms_owned_dir "$CMS_UPDATER_DIR" "$CMS_UID" || owned=0
  if [[ $mode == sidecar ]]; then cms_owned_dir "$CMS_MIRROR_DIR" "$CMS_MIRROR_UID" || owned=0; fi
  ((owned)) || exit 1

  # One update or deploy at a time: the updater holds this lock for a whole update.
  lock=$(cms_lock_file "$mode")
  if [[ $mode == sidecar && -z $lock ]] && cms_sidecar_created; then
    echo "deploy-cms: $CMS_MIRROR_DIR/lock is missing although the sidecar exists; see docker compose logs $CMS_SIDECAR_SERVICE" >&2
    exit 1
  fi
  if [[ -n $lock ]] && command -v flock >/dev/null 2>&1; then
    # flock needs only a readable descriptor, so a deploy user can wait on root's lock file.
    if [[ -w $lock || ! -e $lock ]]; then exec 9>>"$lock" || exit 1; else exec 9<"$lock" || exit 1; fi
    if ! flock -n 9; then
      echo "deploy-cms: an update is in progress; waiting up to $CMS_LOCK_WAIT s"
      flock -w "$CMS_LOCK_WAIT" 9 || {
        echo 'deploy-cms: an update is still in progress; try again later' >&2
        exit 1
      }
    fi
  elif [[ -n $lock && -d $lock.d ]]; then
    # The host helper's fallback without flock is a lock directory.
    echo "deploy-cms: an update is in progress ($lock.d exists); try again later" >&2
    exit 1
  fi

  # Read after the lock: an update that just finished may have raised the version file.
  version=$(cms_effective_version) || exit 1
  export CLOUDIA_CMS_VERSION=$version

  "${CMS_COMPOSE[@]}" pull "$CMS_SERVICE" || exit 1
  "${CMS_COMPOSE[@]}" up -d "$CMS_SERVICE" || exit 1
  # The sidecar's image is pinned in the compose file; a changed pin takes effect here.
  if [[ $mode == sidecar ]]; then "${CMS_COMPOSE[@]}" up -d "$CMS_SIDECAR_SERVICE" || exit 1; fi
)

# Run directly: deploy, or print the version. Sourced: only define the functions.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  case ${1:-deploy} in
    deploy) cms_deploy ;;
    version) cms_effective_version ;;
    *)
      echo "usage: $0 [deploy|version]" >&2
      exit 2
      ;;
  esac
fi
