#!/usr/bin/env bash
# Disk-pressure GC for local Docker, filesystem caches and merged worktrees.

gc_human() {
  local kb=${1:-0}
  if (( kb >= 1048576 )); then printf '%d.%dG' $((kb/1048576)) $((kb%1048576*10/1048576))
  else printf '%dM' $((kb/1024)); fi
}

gc_size_kb() {
  local out
  out=$(command timeout --kill-after=1 120 du -sxk -- "$1" 2>/dev/null) || true
  out=${out%%[[:space:]]*}
  printf '%s' "${out:-0}"
}

gc_builds_idle() {
  local target=$1 pattern=$2 builds line status
  if builds=$(external pgrep -a -u "$EUID" -f -- "$pattern"); then
    while IFS= read -r line; do
      [[ -z $line ]] || report_item "$target-builds" "skip $target: build running" "${line:0:120}"
    done <<<"$builds"
    return 1
  else
    status=$?
    [[ $status == 1 ]] && return 0
    report_item "$target-procs" "skip $target: build scan failed" "pgrep exited $status"
    return 1
  fi
}

gc_idle() {
  local recent
  recent=$(command timeout --kill-after=1 120 find -P "$1" -xdev -newermt "@$GC_CUTOFF" -print -quit 2>/dev/null) || return 1
  [[ -z $recent ]]
}

gc_remove_dir() {
  local path=$1
  gc_cache_dir "$path" && gc_idle "$path" && gc_builds_idle 'build caches' "$GC_HOST_BUILDS" || return 1
  command rm -rf --one-file-system -- "$path"
}

gc_cache_dir() {
  local path=$1 status=0
  [[ -d $path && ! -L $path && $path == "$GC_CACHE/"* && ! -L $GC_CACHE ]] || return 1
  if [[ $path == "$GC_CACHE/tmp/"* && -L $GC_CACHE/tmp ]]; then return 1; fi
  external mountpoint -q -- "$path" || status=$?
  [[ $status == 32 ]]  # util-linux returns 32 for a path that is not a mount point.
}

gc_dir() {
  local summary=$1 path=$2 kb
  kb=$(gc_size_kb "$path")
  GC_PLANNED_KB=$((GC_PLANNED_KB+kb))
  janitor_action "$summary $path ($(gc_human "$kb"))" gc_remove_dir "$path" || true
}

# Go refreshes an entry's mtime when a build uses it, so age is "unused for".
gc_go_old() {
  command timeout --kill-after=1 120 find -P "$1" -xdev -mindepth 2 -maxdepth 2 -type f \
    -mmin "+$((${HQ_GC_GO_AGE_H:-24}*60))" "${@:2}"
}

gc_go_trim() {
  gc_cache_dir "$1" && gc_builds_idle 'build caches' "$GC_HOST_BUILDS" || return 1
  gc_go_old "$1" -delete
}

# Only inspect the default location. Go manages other GOCACHE paths itself.
gc_go_cache() {
  local dir=$GC_CACHE/go-build old
  gc_cache_dir "$dir" || return 0
  if ! old=$(gc_go_old "$dir" -printf '%k\n' | external awk '{s+=$1} END{print s+0}'); then
    report_item go-scan 'skip Go build cache: age scan failed' "$dir"
    return 0
  fi
  GC_PLANNED_KB=$((GC_PLANNED_KB+old))
  janitor_action "trim go build cache $dir ($(gc_human "$old"))" gc_go_trim "$dir" || true
}

# Report only: long-running orphans (PPID 1) burning CPU, e.g. stray TUIs.
gc_orphans() {
  local pid ppid secs cpu cmd
  while read -r pid ppid secs cpu cmd; do
    [[ $ppid == 1 && $secs =~ ^[0-9]+$ ]] || continue
    (( secs >= ${HQ_GC_ORPHAN_HOURS:-6}*3600 )) || continue
    (( ${cpu%.*} >= ${HQ_GC_ORPHAN_CPU:-80} )) || continue
    printf 'orphan (report only, not killed): pid %s cpu %s%% up %sh: %s\n' "$pid" "$cpu" $((secs/3600)) "${cmd:0:100}"
  done < <(external ps -u "$(id -u)" -o pid=,ppid=,etimes=,pcpu=,args= 2>/dev/null)
}

gc_caches() {
  local path
  gc_builds_idle 'build caches' "$GC_HOST_BUILDS" || return 0
  gc_go_cache
  for path in "$GC_CACHE"/*-target "$GC_CACHE"/tmp/go-build*; do
    [[ ${path##*/} != cargo-target ]] && gc_cache_dir "$path" || continue
    if ! gc_idle "$path"; then
      report_item recent "keep build dirs used <${HQ_GC_IDLE_MINUTES:-60}m" "$path"
    elif [[ $path == "$GC_CACHE"/tmp/* ]]; then gc_dir 'remove stale go temp' "$path"
    else gc_dir 'remove stale build target' "$path"; fi
  done
}

gc_docker_request() {
  local seconds=$1 endpoint=$2
  shift 2
  command curl --disable --silent --show-error --fail --noproxy '*' --unix-socket "$GC_DOCKER_SOCKET" \
    --max-time "$seconds" "http://localhost$endpoint" "$@"
}

gc_docker() {
  local version minor budget_arg image_age=${HQ_GC_DOCKER_IMAGE_AGE_H:-168}
  local build_age=${HQ_GC_DOCKER_BUILD_AGE_H:-168} build_gb=${HQ_GC_DOCKER_BUILD_GB:-20}
  [[ -S $GC_DOCKER_SOCKET ]] && type -P curl >/dev/null || return 0
  gc_builds_idle Docker "$GC_DOCKER_BUILDS" || return 0
  # Use the engine socket directly so neither Docker contexts nor Buildx builders can redirect GC.
  version=$(gc_docker_request 10 /version 2>/dev/null | jq -er '.ApiVersion') || return 0
  [[ $version =~ ^1\.([1-9][0-9]{1,2})$ ]] || return 0
  minor=${BASH_REMATCH[1]}
  if (( minor >= 49 )); then budget_arg=max-used-space; else budget_arg=keep-storage; fi
  janitor_action "prune Docker dangling images older than ${image_age}h" \
    gc_docker_request 120 "/v$version/images/prune" --request POST --get \
    --data-urlencode "filters={\"dangling\":[\"true\"],\"until\":[\"${image_age}h\"]}" || true
  janitor_action "prune Docker BuildKit cache unused for ${build_age}h above ${build_gb} GiB" \
    gc_docker_request 120 "/v$version/build/prune" --request POST --get \
    --data-urlencode "filters={\"until\":[\"${build_age}h\"]}" \
    --data-urlencode "$budget_arg=$((build_gb*1073741824))" || true
}

gc_worktrees() {
  local status
  # Same checks as the janitor (clean, merged, unlocked, idle, no live cwd),
  # including process cwds of non-Claude agents. Skipped while janitor runs.
  HQ_ACTION=janitor
  if ! janitor_state; then report_item janitor 'skip worktrees: janitor running' 'next timer run covers them'; return 0; fi
  janitor_load worktrees || {
    status=$?
    report_item metadata 'skip worktrees: metadata unavailable' "metadata exited $status" '' true
    if $JANITOR_APPLY; then janitor_log failed "worktree metadata (exit $status); cleanup skipped"; fi
    return "$status"
  }
  janitor_worktrees
}

gc() {
  local apply=false verbose=false force=false used_before state_dir go_kb=-1 reason key status=0
  local -a args=(gc)
  while (( $# )); do
    case $1 in
      --apply) apply=true ;; -v|--verbose) verbose=true ;; --force) force=true ;;
      *) die 'usage: hq gc [--apply] [--force] [-v]' ;;
    esac
    shift
  done
  if [[ ${HQ_JANITOR_CONTEXT:-0} != 1 ]]; then
    if $apply; then args+=(--apply); fi
    if $verbose; then args+=(-v); fi
    if $force; then args+=(--force); fi
    # Leave the caller's cwd so a session-end hook never pins its own worktree.
    cd /
    exec timeout --kill-after=10 "${HQ_GC_TIMEOUT:-900}" nice -n 19 ionice -c3 \
      env HQ_JANITOR_CONTEXT=1 "$HQ_DIR/bin/hq" "${args[@]}"
  fi
  for key in HQ_GC_DISK_PCT HQ_GC_GO_GB HQ_GC_GO_AGE_H HQ_GC_IDLE_MINUTES HQ_GC_ORPHAN_HOURS HQ_GC_ORPHAN_CPU; do
    [[ ${!key:-0} =~ ^[0-9]+$ ]] || die "$key must be a nonnegative integer"
  done
  for key in HQ_GC_DOCKER_IMAGE_AGE_H HQ_GC_DOCKER_BUILD_AGE_H HQ_GC_DOCKER_BUILD_GB; do
    [[ ${!key:-1} =~ ^[1-9][0-9]{0,5}$ ]] || die "$key must be a positive integer up to 999999"
  done
  GC_DOCKER_SOCKET=${HQ_GC_DOCKER_SOCKET:-/var/run/docker.sock}
  [[ $GC_DOCKER_SOCKET == /* ]] || die 'HQ_GC_DOCKER_SOCKET must be an absolute socket path'
  GC_DOCKER_BUILDS='^([^ ]*/)?(docker( compose| buildx)?|docker-compose|docker-buildx) (build|bake)( |$)'
  GC_HOST_BUILDS='^([^ ]*/)?((cargo|rustc)( |$)|go (build|test|run|install|vet|generate)( |$))'"|$GC_DOCKER_BUILDS"
  GC_CACHE=${XDG_CACHE_HOME:-$HOME/.cache}
  while [[ $GC_CACHE == */ && $GC_CACHE != / ]]; do GC_CACHE=${GC_CACHE%/}; done
  [[ $GC_CACHE == /* && $GC_CACHE != / ]] || die 'cache directory must be a non-root absolute path'
  [[ ! -L $GC_CACHE ]] || die 'refusing symlinked cache directory'
  GC_CUTOFF=$((NOW-${HQ_GC_IDLE_MINUTES:-60}*60))
  GC_PLANNED_KB=0
  disk_sample /
  if $force; then reason=forced
  elif (( DISK_USE >= ${HQ_GC_DISK_PCT:-70} )); then reason="disk ${DISK_USE}% >= ${HQ_GC_DISK_PCT:-70}%"
  else
    if gc_cache_dir "$GC_CACHE/go-build"; then go_kb=$(gc_size_kb "$GC_CACHE/go-build"); fi
    if (( go_kb > ${HQ_GC_GO_GB:-10}*1048576 )); then reason="go-build $(gc_human "$go_kb") > ${HQ_GC_GO_GB:-10}G"
    else
      printf 'GC skipped: disk %s%% < %s%%; go-build %s <= %sG\n' "$DISK_USE" "${HQ_GC_DISK_PCT:-70}" \
        "$(if (( go_kb >= 0 )); then gc_human "$go_kb"; else printf none; fi)" "${HQ_GC_GO_GB:-10}"
      gc_orphans
      return 0
    fi
  fi
  JANITOR_APPLY=$apply
  # Consumed by the shared report renderer.
  # shellcheck disable=SC2034
  REPORT_VERBOSE=$verbose
  report_init
  state_dir=${XDG_STATE_HOME:-$HOME/.local/state}/claude-hq
  [[ ! -L $state_dir && ! -L $state_dir/gc.lock ]] || die 'refusing symlinked gc state'
  external mkdir -p -- "$state_dir"
  JANITOR_LOG=$state_dir/janitor.log
  exec 8>"$state_dir/gc.lock"
  if ! external flock -n 8; then printf 'gc: another run holds the lock\n'; return 0; fi
  used_before=$DISK_USED_KB
  printf 'GC %s · %s' "$(if $apply; then printf apply; else printf dry-run; fi)" "$reason"
  if ! $verbose; then printf ' · up to 3 samples/rule; -v for all'; fi
  printf '\n'
  if $apply; then janitor_log gc "start: $reason"; fi
  gc_docker
  gc_caches
  gc_worktrees || status=$?
  report_render
  gc_orphans
  if $apply; then
    disk_sample /
    reason="freed $(gc_human $((used_before > DISK_USED_KB ? used_before-DISK_USED_KB : 0))) (disk now ${DISK_USE}%)"
    janitor_log gc "$reason"
    printf 'GC %s\n' "$reason"
  else
    printf 'GC would free about %s from listed cache directories\n' "$(gc_human "$GC_PLANNED_KB")"
  fi
  return "$status"
}
