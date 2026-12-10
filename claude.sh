#!/usr/bin/env bash
# claude — run Claude Code inside an ephemeral, locked-down container.
# Install: keep this next to its Dockerfile (e.g. ~/projects/claude-isolated) and
#          symlink it onto your PATH, e.g. as ~/.local/bin/claude. Claude's config,
#          credentials and git identity live in ./claude-config (gitignored) --
#          never in ~/.claude.
#
# Container runtime: podman, docker or apple/container ("container").
#   CLAUDE_ISOLATED_CONTAINER_RUNTIME=<podman|docker|container> forces one;
#   otherwise the first found of podman -> docker -> container (macOS) is used.
#   See README.md for per-runtime behaviour, CLAUDE.md for maintenance rules.
#
# Extra --isolated-* flags and environment variables: see usage() below, which is
# what `claude --help` / `claude -h` prints before Claude Code's own help.
# Everything else is passed straight through, e.g. `claude --resume`.
#
# Must stay compatible with bash 3.2 (macOS /bin/bash): no mapfile, no
# associative arrays, and empty arrays are expanded as ${a[@]+"${a[@]}"}.
set -euo pipefail

IMAGE=claude-isolated
SELF_DIR=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
DOCKERFILE="$SELF_DIR/Dockerfile"
PROJECTS_ROOT="$HOME/projects"
CONFIG_HOST="$SELF_DIR/claude-config"   # host side of the config mount
CONFIG_CTR="$HOME/.claude"              # where it appears inside the container
RUNTIMES="podman docker container"

# Top-level -h/--help: print the wrapper's usage, then carry on so Claude Code's
# own help follows. Refusals in help mode end quietly (exit 0) after a note.
HELP=; [[ ${1:-} == -h || ${1:-} == --help ]] && HELP=1
help_end() {
  echo "(Claude Code's own options are listed when this is run from inside a project"
  echo " under $PROJECTS_ROOT with a working container runtime.)"
  exit 0
}

die() {
  printf 'claude (isolated%s): %s\n' "${RT:+, $RT}" "$*" >&2
  [[ -z $HELP ]] || help_end
  exit 1
}

usage() {
  local rt
  rt=$( (select_runtime && printf %s "$RT") 2>/dev/null || echo "none found")
  cat <<EOF
claude-isolated: Claude Code in an ephemeral, locked-down container.
This is a wrapper ($(readlink -f "${BASH_SOURCE[0]}")).
Claude Code's own help follows below.

Runs only from inside $PROJECTS_ROOT/<project>. Only that project is mounted,
plus Claude's config ($CONFIG_HOST) and a per-project package cache.

Wrapper options (must be the first argument; not passed to Claude):
  --isolated-rebuild            Refresh Claude Code in the image (fast; OS layers cached)
  --isolated-rebuild-all        Rebuild the image from scratch, re-pulling Debian
  --isolated-shell              Open bash in the sandbox instead of Claude (debugging)
  --isolated-clean-cache        Delete this project's package-cache volume(s), then start
  --isolated-clean-all-caches   Delete every project's cache volumes, then exit

Environment:
  CLAUDE_ISOLATED_CONTAINER_RUNTIME=podman|docker|container
                                Force a runtime (default: first found of podman,
                                docker, container). In use now: $rt
  CLAUDE_ISOLATED_ALLOW_SELF=1  Allow running inside the claude-isolated project
  ANTHROPIC_*, CLAUDE_CODE_*    Passed through to the container

Host git user.name/user.email are passed in; no other git config or credentials.
Details: $SELF_DIR/README.md

────────────────────────────────────────────────────────────────────────────────
EOF
}

# --- Runtime selection -------------------------------------------------------
RT=
select_runtime() {
  local want=${CLAUDE_ISOLATED_CONTAINER_RUNTIME:-} r
  if [[ -n $want ]]; then
    case " $RUNTIMES " in
      *" $want "*) ;;
      *) die "CLAUDE_ISOLATED_CONTAINER_RUNTIME='$want' is not one of: $RUNTIMES" ;;
    esac
    command -v "$want" >/dev/null || die "CLAUDE_ISOLATED_CONTAINER_RUNTIME=$want, but '$want' is not installed"
    RT=$want; return
  fi
  for r in $RUNTIMES; do
    # "container" is a generic name; only trust it on macOS (apple/container).
    [[ $r == container && $(uname -s) != Darwin ]] && continue
    if command -v "$r" >/dev/null; then RT=$r; return; fi
  done
  die "no container runtime found (looked for: $RUNTIMES)"
}
[[ -z $HELP ]] || usage     # before select_runtime, so it shows even with no runtime
select_runtime

# --- Runtime adapter ---------------------------------------------------------
# EVERY runtime-specific difference lives in this block. Shared code below must
# only use these variables and the uniform verbs (build, run, image inspect,
# volume inspect/create/ls -q/rm). Keep README.md's runtime table in step.
#   RT_BUILD_FRESH  build flags for --isolated-rebuild-all
#   RT_USER         how the host user is mapped into the container
#   RT_HARDEN       privilege-reduction flags
#   RT_EXTRA        anything else for `run -d` (hostname)
#   RT_TMPFS_OPTS   mount options for the /tmp and $HOME tmpfs mounts
#   RT_EXEC_USER    user flags for `exec` (sessions must run as the container user)
#   RT_EXEC_EXTRA   anything else for `exec` (detach keys)
#   RT_PS_NAMES     subcommand that prints the names of RUNNING containers, one per line
#   RT_BUILDER_STATUS / RT_BUILDER_STOP  for runtimes whose `build` leaves a
#                   builder running: a status command (prints nothing unless one
#                   is running) and a stop command. Empty = no builder to manage.
uid=$(id -u); gid=$(id -g)
case $RT in
  podman)
    RT_BUILD_FRESH=(--pull=newer --no-cache)
    RT_USER=(--userns=keep-id)
    RT_HARDEN=(--cap-drop=all --security-opt=no-new-privileges)
    RT_EXTRA=(--hostname claude-isolated)
    RT_TMPFS_OPTS="rw,exec,nosuid,nodev,mode=1777,size=2g"
    RT_EXEC_USER=()                    # exec runs as the keep-id user by default
    RT_EXEC_EXTRA=(--detach-keys=)     # empty = no detach keys
    RT_PS_NAMES=(ps --format '{{.Names}}')
    RT_BUILDER_STATUS=(); RT_BUILDER_STOP=()
    ;;
  docker)
    RT_BUILD_FRESH=(--pull --no-cache)
    if docker info --format '{{json .SecurityOptions}}' 2>/dev/null | grep -q rootless; then
      RT_USER=()            # rootless: container root already maps to the host user
    else
      RT_USER=(--user "$uid:$gid")   # rootful / Docker Desktop
    fi
    RT_HARDEN=(--cap-drop=all --security-opt=no-new-privileges)
    # Docker treats an empty value as "use the default" (ctrl-p,ctrl-q), which
    # would steal Ctrl-P from Claude; pick a sequence nobody types.
    RT_EXTRA=(--hostname claude-isolated)
    RT_TMPFS_OPTS="rw,exec,nosuid,nodev,mode=1777,size=2g"
    RT_EXEC_USER=(${RT_USER[@]+"${RT_USER[@]}"})
    RT_EXEC_EXTRA=('--detach-keys=ctrl-^,ctrl-^,ctrl-^')
    RT_PS_NAMES=(ps --format '{{.Names}}')
    RT_BUILDER_STATUS=(); RT_BUILDER_STOP=()
    ;;
  container)
    RT_BUILD_FRESH=(--pull --no-cache)
    RT_USER=(--user "$uid:$gid")
    # Each container is its own lightweight VM; --security-opt and --hostname are
    # not supported, nor are detach keys.
    RT_HARDEN=(--cap-drop ALL)
    RT_EXTRA=()
    RT_TMPFS_OPTS="mode=1777,size=2g"
    RT_EXEC_USER=(--user "$uid:$gid")  # exec's default user is not documented
    RT_EXEC_EXTRA=()
    RT_PS_NAMES=(list --quiet)   # running only; the ID is the --name we set
    # `container build` starts a BuildKit builder VM and leaves it running.
    RT_BUILDER_STATUS=(builder status --quiet); RT_BUILDER_STOP=(builder stop)
    ;;
esac

# --- Uniform runtime helpers -------------------------------------------------
image_exists()  { "$RT" image inspect "$1" >/dev/null 2>&1; }
volume_exists() { "$RT" volume inspect "$1" >/dev/null 2>&1; }
ensure_volume() { volume_exists "$1" || "$RT" volume create "$1" >/dev/null; }
list_cache_vols() { "$RT" volume ls -q | grep '^claude-cache-' || true; }

build() {
  [[ -f $DOCKERFILE ]] || die "Dockerfile not found at $DOCKERFILE"
  # Empty build context, so claude-config (credentials) is never sent to the builder.
  local ctx rc=0 builder_was_up=; ctx=$(mktemp -d)
  if ((${#RT_BUILDER_STOP[@]})) && [[ -n $("$RT" "${RT_BUILDER_STATUS[@]}" 2>/dev/null || true) ]]; then
    builder_was_up=1
  fi
  # Bake the host user's names/ids into the image (see the Dockerfile).
  "$RT" build "$@" \
    --build-arg "HOST_USER=$(id -un)" --build-arg "HOST_UID=$uid" \
    --build-arg "HOST_GROUP=$(id -gn)" --build-arg "HOST_GID=$gid" \
    --build-arg "HOST_HOME=$HOME" \
    -t "$IMAGE" -f "$DOCKERFILE" "$ctx" || rc=$?
  rmdir "$ctx"
  # Stop a builder this build started; leave one that was already running alone.
  # (stop keeps its layer cache; only `builder delete` would clear it.)
  if ((${#RT_BUILDER_STOP[@]})) && [[ -z $builder_was_up ]]; then
    "$RT" "${RT_BUILDER_STOP[@]}" >/dev/null 2>&1 || true
  fi
  return "$rc"
}

case "${1:-}" in
  --isolated-rebuild)     build --build-arg "CACHEBUST=$(date +%s)"; exit ;;
  --isolated-rebuild-all) build "${RT_BUILD_FRESH[@]}"; exit ;;
  --isolated-clean-all-caches)
    vols=()
    while IFS= read -r v; do [[ -n $v ]] && vols+=("$v"); done < <(list_cache_vols)
    if ((${#vols[@]})); then "$RT" volume rm "${vols[@]}"; fi
    exit 0 ;;
esac

# --- Boundary check: only $HOME/projects/<name>[/...] is allowed -------------
[[ -d $PROJECTS_ROOT ]] || die "$PROJECTS_ROOT does not exist"
root=$(cd "$PROJECTS_ROOT" && pwd -P)
cwd=$(pwd -P)                                   # resolves symlinks

if [[ $cwd != "$root"/?* ]]; then
  [[ -z $HELP ]] || help_end
  cat >&2 <<EOF
claude (isolated): REFUSING to start.
  Current directory: $cwd
  Claude may only be run from inside $root/<project>
  (cd into a project directory and try again)
EOF
  exit 1
fi

rel=${cwd#"$root"/}
project="$root/${rel%%/*}"                      # the project root we bind-mount
[[ $cwd =~ [:,] ]] && die "refusing: ':' and ',' are not allowed in the path"

# This project holds the launcher and the credentials; an agent here could rewrite
# the script that runs on your host. Opt in explicitly to work on it.
if [[ $project == "$(cd "$SELF_DIR" && pwd -P)" && -z ${CLAUDE_ISOLATED_ALLOW_SELF:-} ]]; then
  die "refusing to run in the claude-isolated project itself (it contains this script and your credentials). Set CLAUDE_ISOLATED_ALLOW_SELF=1 to override."
fi

# --- Per-project cache volume (name = sanitized project name + path hash) ------
sha1() { if command -v sha1sum >/dev/null; then sha1sum; else shasum -a 1; fi; }
cache_vol="claude-cache-$(basename "$project" | tr -c 'A-Za-z0-9_.-' '_')-$(printf %s "$project" | sha1 | cut -c1-8)"

if [[ ${1:-} == --isolated-clean-cache ]]; then
  shift
  cleared=
  while IFS= read -r v; do
    [[ -n $v ]] || continue
    "$RT" volume rm "$v" >/dev/null || die "could not remove $v (is a session running for this project?)"
    cleared=1
  done < <(list_cache_vols | grep -Ex "$(printf %s "$cache_vol" | sed 's/[.]/\\./g')(-[0-9]+)?" || true)
  [[ -z $cleared ]] || echo "claude (isolated): cleared cache for $(basename "$project")" >&2
fi

# --- Image and cache volume ----------------------------------------------------
image_exists "$IMAGE" || { echo "claude (isolated): building image with $RT (first run)..." >&2; build; }
ensure_volume "$cache_vol"
mkdir -p "$CONFIG_HOST"

# --- One container per project; every session is an `exec` into it ----------
# The container's main process is a keepalive, not Claude, so sessions can come
# and go independently. Lifetime rule: the container lives while any `claude`
# runs; once a claude has run and none is left, it exits (and --rm removes it),
# taking EVERYTHING inside with it: --isolated-shell sessions, detached
# background processes, anything. Until a claude has run, open --isolated-shell
# sessions keep it up (so a shell works on its own, e.g. when Claude won't start).
# Protocol, all inside the container's /tmp:
#   - each session registers its top-level pid as $SESS-<claude|shell>-<pid>
#     (exec keeps the pid); a claude counts from the moment it is exec'd, even
#     before node sets its process title. Any process titled `claude` (comm),
#     e.g. one Claude spawned itself, counts as a claude too;
#   - before exec'ing, a launcher RESERVES the container by touching
#     $PENDING-<id>, then checks that $CLOSING doesn't exist (else it backs off);
#     the session swaps its pending file for its pid file once running; pending
#     files older than a minute are ignored (a launcher that died mid-start);
#   - the keepalive, finding nothing that keeps it up, creates $CLOSING,
#     re-checks, and only then exits. One side always sees the other's flag.
ctr="claude-iso-$(printf %s "$(basename "$project")" | tr -c 'A-Za-z0-9_.-' '_')"
PENDING=/tmp/.claude-isolated-pending
SESS=/tmp/.claude-isolated-session
CLOSING=/tmp/.claude-isolated-closing
# shellcheck disable=SC2016  # these run in the container's sh, not here
{
KEEPALIVE_SH='trap "exit 0" TERM INT
touch '"$PENDING"'-"$1"
seen=
alive() {   # pid exists and is not a zombie
  st=$(sed -n "s/^State:[[:space:]]*\([A-Z]\).*/\1/p" "/proc/$1/status" 2>/dev/null)
  [ -n "$st" ] && [ "$st" != Z ]
}
kind_running() {   # any registered session of kind $1 alive? (prunes dead ones)
  r=1
  for f in '"$SESS"'-"$1"-*; do
    [ -e "$f" ] || continue
    if alive "${f##*-}"; then r=0; else rm -f "$f"; fi
  done
  return $r
}
claude_running() {
  kind_running claude && return 0
  for d in /proc/[0-9]*; do
    [ "$(cat "$d/comm" 2>/dev/null)" = claude ] && alive "${d#/proc/}" && return 0
  done
  return 1
}
busy() {
  [ -n "$(find /tmp -maxdepth 1 -name ".claude-isolated-pending-*" -mmin -1 2>/dev/null)" ] && return 0
  if claude_running; then seen=1; return 0; fi
  [ -z "$seen" ] && kind_running shell && return 0
  return 1
}
while :; do
  sleep 2
  busy && continue
  mkdir '"$CLOSING"' 2>/dev/null || continue
  if busy; then rmdir '"$CLOSING"'; continue; fi
  exit 0
done'
RESERVE_SH='touch '"$PENDING"'-"$1"
if [ -d '"$CLOSING"' ]; then rm -f '"$PENDING"'-"$1"; exit 1; fi'
SESSION_SH=': > '"$SESS"'-"$1"-$$; rm -f '"$PENDING"'-"$0"; shift; exec "$@"'
# Hang-up cleanup: end every process of one session (they all inherit its
# CLAUDE_ISOLATED_SESSION_ID). HUP first (what a terminal hang-up sends; an
# interactive bash ignores TERM), then TERM, then KILL for whatever is left.
KILL_SESSION_SH='m="CLAUDE_ISOLATED_SESSION_ID=$1"
pids() { for d in /proc/[0-9]*; do grep -qxzF "$m" "$d/environ" 2>/dev/null && echo "${d#/proc/}"; done; }
for sig in HUP TERM KILL; do
  p=$(pids); [ -n "$p" ] || exit 0
  kill -s "$sig" $p 2>/dev/null; sleep 1
done
exit 0'
}

ctr_running() { "$RT" "${RT_PS_NAMES[@]}" 2>/dev/null | grep -qxF "$ctr"; }

# Timezone: pass the host's zone name (the image has tzdata) instead of
# bind-mounting /etc/localtime, which is not portable to macOS hosts.
if [[ -z ${TZ:-} ]]; then
  tzlink=$(readlink /etc/localtime 2>/dev/null || true)
  [[ $tzlink == */zoneinfo/* ]] && TZ=${tzlink#*/zoneinfo/} && export TZ
fi

mounts=(-v "$project:$project" -v "$CONFIG_HOST:$CONFIG_CTR" -v "$cache_vol:/cache")

# Container-wide env: given to `run` and again to every `exec`.
envs=(-e "HOME=$HOME" -e "CLAUDE_CONFIG_DIR=$CONFIG_CTR" -e "GIT_CONFIG_GLOBAL=$CONFIG_CTR/gitconfig"
      -e XDG_CACHE_HOME=/cache/xdg -e CARGO_HOME=/cache/cargo -e GOPATH=/cache/go
      -e npm_config_cache=/cache/npm)   # pip and go-build follow XDG_CACHE_HOME

# Per-session env: given to `exec` only. Bare names (-e NAME) make the runtime
# copy the value from this process, keeping secrets off the host command line.
session_envs=(-e TERM -e COLORTERM -e TZ)
while IFS= read -r name; do session_envs+=(-e "$name"); done \
  < <(compgen -e | grep -E '^(ANTHROPIC_|CLAUDE_CODE_)' || true)

# Git identity: copy ONLY these keys from the host, resolved as the host sees
# them for this directory (global, includeIf and repo-local all apply). They are
# injected as command-line-scope config via GIT_CONFIG_COUNT (git >= 2.31), so
# they beat claude-config/gitconfig. Never mount ~/.gitconfig: it can hold
# credential helpers, tokens in URLs, signing keys and other host-only settings.
GIT_HOST_KEYS="user.name user.email"
git_n=0
if command -v git >/dev/null; then
  for key in $GIT_HOST_KEYS; do
    val=$(git config --get "$key" 2>/dev/null || true)
    [[ -n $val ]] || continue
    session_envs+=(-e "GIT_CONFIG_KEY_$git_n=$key" -e "GIT_CONFIG_VALUE_$git_n=$val")
    git_n=$((git_n + 1))
  done
fi
((git_n)) && session_envs+=(-e "GIT_CONFIG_COUNT=$git_n")

start_container() {
  "$RT" run -d --rm --init --name "$ctr" \
    ${RT_USER[@]+"${RT_USER[@]}"} \
    ${RT_HARDEN[@]+"${RT_HARDEN[@]}"} \
    ${RT_EXTRA[@]+"${RT_EXTRA[@]}"} \
    --read-only \
    --tmpfs "/tmp:$RT_TMPFS_OPTS" \
    --tmpfs "$HOME:$RT_TMPFS_OPTS" \
    "${mounts[@]}" \
    "${envs[@]}" \
    -w "$project" \
    --entrypoint sh \
    "$IMAGE" -c "$KEEPALIVE_SH" keepalive "$session_id" >/dev/null 2>&1
}
reserve() {
  "$RT" exec ${RT_EXEC_USER[@]+"${RT_EXEC_USER[@]}"} "$ctr" sh -c "$RESERVE_SH" reserve "$session_id" >/dev/null 2>&1
}

# Reserve a running container, or start one (the keepalive reserves it for us).
# Retries cover two launchers starting at once and a container that is closing.
session_id="$$-$RANDOM"
reserved=
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  if ctr_running; then reserve && { reserved=1; break; }
  else start_container && { reserved=1; break; }
  fi
  sleep 0.5
done
[[ -n $reserved ]] || die "could not start or join container $ctr (if it is stuck, remove it: '$RT rm -f $ctr')"

kind=claude cmd=(claude)
if [[ ${1:-} == --isolated-shell ]]; then shift; kind=shell cmd=(bash); fi

tty=(-i); [[ -t 0 && -t 1 ]] && tty+=(-t)

# Run the session as a child (not `exec`) so this script outlives the runtime
# client: if the terminal closes, the ssh session drops, or we are signalled,
# end the session's processes inside the container too. Killing the client
# alone does not reliably stop an exec'd process. A normal exit kills nothing
# here; leftovers die with the container after the last claude (see above).
# kill -9 of this script can't be caught.
# shellcheck disable=SC2317  # invoked via trap
end_session() {
  trap '' HUP INT QUIT TERM
  [[ -n ${child:-} ]] && kill "$child" 2>/dev/null
  "$RT" exec ${RT_EXEC_USER[@]+"${RT_EXEC_USER[@]}"} "$ctr" \
    sh -c "$KILL_SESSION_SH" kill-session "$session_id" </dev/null >/dev/null 2>&1
  [[ -t 0 ]] && stty sane 2>/dev/null
  exit "$1"
}
trap 'end_session 129' HUP
trap 'end_session 130' INT
trap 'end_session 131' QUIT
trap 'end_session 143' TERM

# Background + wait, so the traps fire at once; `<&0` keeps the terminal as stdin
# (a non-interactive bash would otherwise give a background job /dev/null).
"$RT" exec "${tty[@]}" \
  ${RT_EXEC_USER[@]+"${RT_EXEC_USER[@]}"} \
  ${RT_EXEC_EXTRA[@]+"${RT_EXEC_EXTRA[@]}"} \
  "${envs[@]}" \
  "${session_envs[@]}" \
  -e "CLAUDE_ISOLATED_SESSION_ID=$session_id" \
  -w "$cwd" \
  "$ctr" sh -c "$SESSION_SH" "$session_id" "$kind" "${cmd[@]}" "$@" <&0 &
child=$!
rc=0; wait "$child" || rc=$?
exit "$rc"
