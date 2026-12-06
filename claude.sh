#!/usr/bin/env bash
# claude — run Claude Code inside an ephemeral, rootless podman container.
# Install: keep this next to its Dockerfile (e.g. ~/projects/claude-isolated) and
#          symlink it as ~/.local/bin/claude. Claude's config, credentials and
#          git identity live in ./claude-config (gitignored) -- never in ~/.claude.
#
# Extra flags (consumed here, not passed to Claude):
#   --isolated-rebuild      refresh Claude Code in the image (fast; cached OS layers)
#   --isolated-rebuild-all  rebuild everything from scratch, re-pulling Debian
#   --isolated-shell        bash in the same sandbox instead of Claude (debugging)
#   --isolated-clean-cache  delete THIS project's package-cache volume, then start
#   --isolated-clean-all-caches  delete every project's cache volume and exit
# Everything else is passed straight through, e.g. `claude --resume`.
set -euo pipefail

IMAGE=claude-isolated
SELF_DIR=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
DOCKERFILE="$SELF_DIR/Dockerfile"
PROJECTS_ROOT="$HOME/projects"
CONFIG_HOST="$SELF_DIR/claude-config"   # host side of the config mount
CONFIG_CTR="$HOME/.claude"              # where it appears inside the container

die() { printf 'claude (isolated): %s\n' "$*" >&2; exit 1; }

command -v podman >/dev/null || die "podman not found"

build() {
  [[ -f $DOCKERFILE ]] || die "Dockerfile not found at $DOCKERFILE"
  # Empty build context, so claude-config (credentials) is never sent to the builder.
  local ctx rc=0; ctx=$(mktemp -d)
  podman build "$@" -t "$IMAGE" -f "$DOCKERFILE" "$ctx" || rc=$?
  rmdir "$ctx"; return "$rc"
}

case "${1:-}" in
  --isolated-rebuild)     build --build-arg "CACHEBUST=$(date +%s)"; exit ;;
  --isolated-rebuild-all) build --pull=newer --no-cache; exit ;;
  --isolated-clean-all-caches)
    mapfile -t vols < <(podman volume ls -q --filter name='^claude-cache-')
    ((${#vols[@]})) && podman volume rm "${vols[@]}"
    exit 0 ;;
esac

# --- Boundary check: only $HOME/projects/<name>[/...] is allowed -------------
[[ -d $PROJECTS_ROOT ]] || die "$PROJECTS_ROOT does not exist"
root=$(realpath -e "$PROJECTS_ROOT")
cwd=$(pwd -P)                                   # resolves symlinks

if [[ $cwd != "$root"/?* ]]; then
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
if [[ $project == "$(realpath -e "$SELF_DIR")" && -z ${CLAUDE_ISOLATED_ALLOW_SELF:-} ]]; then
  die "refusing to run in the claude-isolated project itself (it contains this script and your credentials). Set CLAUDE_ISOLATED_ALLOW_SELF=1 to override."
fi

# --- Per-project cache volume (name = sanitized project name + path hash) ------
cache_vol="claude-cache-$(basename "$project" | tr -c 'A-Za-z0-9_.-' '_')-$(printf %s "$project" | sha1sum | cut -c1-8)"

if [[ ${1:-} == --isolated-clean-cache ]]; then
  shift
  if podman volume exists "$cache_vol"; then
    podman volume rm "$cache_vol" >/dev/null || die "could not remove $cache_vol (is Claude running for this project?)"
    echo "claude (isolated): cleared cache for $(basename "$project")" >&2
  fi
fi

# --- Image -------------------------------------------------------------------
podman image exists "$IMAGE" || { echo "claude (isolated): building image (first run)..." >&2; build; }

mkdir -p "$CONFIG_HOST"

# --- Assemble the run command --------------------------------------------------
entry=()
if [[ ${1:-} == --isolated-shell ]]; then shift; entry=(--entrypoint bash); fi

tty=(-i); [[ -t 0 && -t 1 ]] && tty+=(-t)

mounts=(-v "$project:$project" -v "$CONFIG_HOST:$CONFIG_CTR" -v "$cache_vol:/cache" -v /etc/localtime:/etc/localtime:ro)

envs=(-e "HOME=$HOME" -e "CLAUDE_CONFIG_DIR=$CONFIG_CTR" -e "GIT_CONFIG_GLOBAL=$CONFIG_CTR/gitconfig" -e TERM -e COLORTERM -e TZ
      -e XDG_CACHE_HOME=/cache/xdg -e CARGO_HOME=/cache/cargo -e GOPATH=/cache/go
      -e npm_config_cache=/cache/npm)   # pip and go-build follow XDG_CACHE_HOME
while IFS= read -r name; do envs+=(-e "$name"); done \
  < <(compgen -e | grep -E '^(ANTHROPIC_|CLAUDE_CODE_)' || true)

exec podman run --rm "${tty[@]}" "${entry[@]}" \
  --detach-keys= \
  --hostname claude-isolated \
  --userns=keep-id \
  --cap-drop=all \
  --security-opt=no-new-privileges \
  --read-only \
  --tmpfs "/tmp:rw,exec,nosuid,nodev,mode=1777,size=2g" \
  --tmpfs "$HOME:rw,exec,nosuid,nodev,mode=1777,size=2g" \
  "${mounts[@]}" \
  "${envs[@]}" \
  -w "$cwd" \
  "$IMAGE" "$@"
