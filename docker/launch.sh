#!/usr/bin/env bash
#
# Start the container. Beside the host directories for /work and /results, this
# script mounts a perf binary of the host into the container when the host has
# one that is allowed to count events, so that profile.sh can use it; otherwise
# the container profiles with BOLT's instrumentation. See docker/README.md.
#
# Run with --help for the options.

set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
IMAGE=${IMAGE:-bolt-prefetch:dev}
WORK=${WORK:-$ROOT/tmp/cwork}
RESULTS=${RESULTS:-$ROOT/results}
PERF_HOST=${PERF:-}
# uid:gid the container runs as. Running as the invoking user keeps the files
# that the scripts write into /work and /results owned by that user instead of
# root. It also means that CAP_PERFMON, if it is added below, does not apply
# (docker grants the added capabilities to uid 0 only), so perf mode is not
# available; --root restores the previous behaviour.
RUN_USER=$(id -u):$(id -g)
NAME=
SCRIPTS_DIR=
MOUNT_PERF=1
ALLOW_CAP_ADD=1
DRY_RUN=0
CMD=()
HAVE_TTY=0
[ -t 0 ] && [ -t 1 ] && HAVE_TTY=1

usage() {
  cat <<'EOF'
usage: docker/launch.sh [options] [--] [command...]

Runs IMAGE with the host directories mounted and, when usable, the perf binary
of the host, then executes COMMAND inside the container (default: bash).

  --image TAG      image to run             (default: bolt-prefetch:dev)
  --work DIR       host directory for /work (default: ./tmp/cwork)
  --results DIR    host directory for /results (default: ./results)
  --name NAME      name of the container
  --scripts DIR    mount DIR over /opt/scripts instead of using the scripts
                   of the image (default: the image)
  --perf PATH      host perf binary to mount (default: autodetect)
  --no-perf        never mount a perf binary
  --no-cap-add     never add CAP_PERFMON
  --user UID:GID   user to run as inside the container (default: $(id -u):$(id -g))
  --root           run as root inside the container
  --dry-run        print the docker command instead of running it
  -h, --help       show this help

Environment: IMAGE, WORK, RESULTS, PERF (host perf binary).

Examples:
  docker/launch.sh                          interactive shell
  docker/launch.sh run_all.sh --reps 5      run all experiments
  docker/launch.sh --no-perf check.sh lbm   instrumented profile only
EOF
  exit "${1:-0}"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --image)      shift; IMAGE=${1:?--image needs a value} ;;
    --image=*)    IMAGE=${1#--image=} ;;
    --work)       shift; WORK=${1:?--work needs a value} ;;
    --work=*)     WORK=${1#--work=} ;;
    --results)    shift; RESULTS=${1:?--results needs a value} ;;
    --results=*)  RESULTS=${1#--results=} ;;
    --name)       shift; NAME=${1:?--name needs a value} ;;
    --name=*)     NAME=${1#--name=} ;;
    --scripts)    shift; SCRIPTS_DIR=${1:?--scripts needs a value} ;;
    --scripts=*)  SCRIPTS_DIR=${1#--scripts=} ;;
    --perf)       shift; PERF_HOST=${1:?--perf needs a value} ;;
    --perf=*)     PERF_HOST=${1#--perf=} ;;
    --no-perf)    MOUNT_PERF=0 ;;
    --no-cap-add) ALLOW_CAP_ADD=0 ;;
    --user)       shift; RUN_USER=${1:?--user needs a value} ;;
    --user=*)     RUN_USER=${1#--user=} ;;
    --root)       RUN_USER=0:0 ;;
    --dry-run)    DRY_RUN=1 ;;
    -h|--help)    usage 0 ;;
    --)           shift; CMD=("$@"); break ;;
    -*)           echo "launch.sh: unknown option '$1'" >&2; usage 1 ;;
    *)            CMD=("$@"); break ;;
  esac
  shift
done

[ ${#CMD[@]} -eq 0 ] && CMD=(bash)

docker image inspect "$IMAGE" > /dev/null 2>&1 ||
  { echo "launch.sh: image '$IMAGE' does not exist, run 'bash docker/build.sh' first" >&2
    exit 1; }

# Find a perf binary on the host: the one that matches the running kernel
# first, then whatever is in PATH, then the newest linux-tools installation.
find_perf() {
  if [ -n "$PERF_HOST" ]; then
    readlink -f "$PERF_HOST" 2>/dev/null
    return
  fi
  local cand
  for cand in "/usr/lib/linux-tools/$(uname -r)/perf" \
              "$(command -v perf || true)"; do
    if [ -n "$cand" ] && [ -x "$cand" ]; then
      readlink -f "$cand"
      return
    fi
  done
  local newest
  newest=$(ls -d /usr/lib/linux-tools/*/perf 2>/dev/null | sort -V | tail -1)
  [ -n "$newest" ] && readlink -f "$newest"
  return 0
}

# True when perf may count events of its own children. The container inherits
# the restriction of the host, so a working host perf is a necessary (but not a
# sufficient) condition: see the probe below.
perf_usable() {
  "$1" record -q -o /dev/null -e cycles:u -- true > /dev/null 2>&1
}

DOCKER_ARGS=(--rm -i --user "$RUN_USER")
[ "$HAVE_TTY" = 1 ] && DOCKER_ARGS+=(-t)
[ -n "$NAME" ] && DOCKER_ARGS+=(--name "$NAME")
mkdir -p "$WORK" "$RESULTS"
DOCKER_ARGS+=(-v "$WORK:/work" -v "$RESULTS:/results")
if [ -n "$SCRIPTS_DIR" ]; then
  SCRIPTS_DIR=$(cd "$SCRIPTS_DIR" && pwd)
  DOCKER_ARGS+=(-v "$SCRIPTS_DIR:/opt/scripts:ro")
fi

PERF_NOTE="perf: not mounted"
if [ "$MOUNT_PERF" = 1 ]; then
  HOST_PERF=$(find_perf || true)
  if [ -z "${HOST_PERF:-}" ] || [ ! -x "$HOST_PERF" ]; then
    PERF_NOTE="perf: no perf binary on the host, the container profiles with -instrument"
  elif ! "$HOST_PERF" --version > /dev/null 2>&1; then
    PERF_NOTE="perf: $HOST_PERF does not run on this host, profiling with -instrument"
  elif ! perf_usable "$HOST_PERF"; then
    PERF_NOTE="perf: $HOST_PERF cannot count events on this host (perf_event_paranoid=$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null || echo '?')), profiling with -instrument"
  else
    # The binary goes to /usr/local/bin so that `perf` resolves inside the
    # container without any environment variable. linux-tools installs a
    # wrapper script (/usr/bin/perf) that dispatches on `uname -r` to
    # /usr/lib/linux-tools/<release>/perf; that directory is mounted as well.
    MOUNTS=()
    PERF_IN_CONTAINER=/usr/local/bin/perf
    MOUNTS+=(-v "$HOST_PERF:$PERF_IN_CONTAINER:ro")
    if ! head -c 4 "$HOST_PERF" 2>/dev/null | grep -q ELF; then
      # /usr/lib/linux-tools/<release>/perf is a symlink into
      # /usr/lib/linux-tools-<release>/, so both trees are needed.
      for dir in /usr/lib/linux-tools /usr/lib/linux-tools-*; do
        [ -d "$dir" ] && MOUNTS+=(-v "$dir:$dir:ro")
      done
    fi
    MOUNTS+=(-e PERF="$PERF_IN_CONTAINER")
    # Mount the shared libraries that the image does not have (the image is
    # Ubuntu 24.04 like the host, so the versions match the perf binary). A
    # wrapper script is resolved to the binary it dispatches to first.
    LIB_SOURCE=$HOST_PERF
    if ! head -c 4 "$HOST_PERF" 2>/dev/null | grep -q ELF; then
      target=$(readlink -f "/usr/lib/linux-tools/$(uname -r)/perf" 2>/dev/null || true)
      [ -n "$target" ] && [ -x "$target" ] && LIB_SOURCE=$target
    fi
    MISSING=$(ldd "$LIB_SOURCE" 2>/dev/null | awk '/=> \//{print $3}' |
              sort -u | tr '\n' ' ') || MISSING=
    if [ -n "$MISSING" ]; then
      LIB_CHECK="for f in $MISSING; do [ -e \"\$f\" ] || echo \$f; done"
      ABSENT=$(docker run --rm --user "$RUN_USER" --entrypoint sh "$IMAGE" \
                 -c "$LIB_CHECK" 2>/dev/null || true)
      for lib in $ABSENT; do
        MOUNTS+=(-v "$lib:$lib:ro")
      done
    fi
    # perf_event_open is also restricted by the seccomp profile of docker: it
    # is only allowed when the container holds CAP_PERFMON (or CAP_SYS_ADMIN).
    # Probe the container before choosing the final arguments.
    PROBE='perf record -q -o /dev/null -e cycles:u -- true'
    CAP_ARGS=()
    if docker run --rm --user "$RUN_USER" "${MOUNTS[@]}" --entrypoint sh \
         "$IMAGE" -c "$PROBE" > /dev/null 2>&1; then
      PERF_NOTE="perf: $HOST_PERF mounted at $PERF_IN_CONTAINER"
    elif [ "$ALLOW_CAP_ADD" = 1 ] &&
         docker run --rm --user "$RUN_USER" "${MOUNTS[@]}" \
           --cap-add=CAP_PERFMON --entrypoint sh "$IMAGE" -c "$PROBE" \
           > /dev/null 2>&1; then
      CAP_ARGS=(--cap-add=CAP_PERFMON)
      PERF_NOTE="perf: $HOST_PERF mounted at $PERF_IN_CONTAINER, with CAP_PERFMON"
    else
      PERF_NOTE="perf: $HOST_PERF cannot count events in the container, profiling with -instrument"
      MOUNTS=()
    fi
    DOCKER_ARGS+=("${MOUNTS[@]}" "${CAP_ARGS[@]}")
  fi
fi

echo "[launch.sh] $PERF_NOTE"
echo "[launch.sh] work: $WORK -> /work, results: $RESULTS -> /results"
echo "[launch.sh] user: $RUN_USER"
if [ "$DRY_RUN" = 1 ]; then
  printf 'docker run'
  printf ' %q' "${DOCKER_ARGS[@]}"
  printf ' %q' "$IMAGE" "${CMD[@]}"
  echo
  exit 0
fi

exec docker run "${DOCKER_ARGS[@]}" "$IMAGE" "${CMD[@]}"
