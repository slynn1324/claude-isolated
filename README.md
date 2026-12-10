# claude-isolated

Run Claude Code inside a throwaway, well-tooled Debian 13 container. Only the
current project is visible to it, and its own config and credentials are kept
apart from your host `~/.claude`.

- `claude.sh` is the launcher. Symlink it onto your PATH under any name. Usually
  that name is `claude`, so the isolated version is the one you run.
- `Dockerfile` defines the image: Debian 13 with C/C++, Python, Go, Rust, Node
  LTS and Claude Code.
- `claude-config/` holds Claude's config, credentials and git identity. It is
  gitignored and is mounted as `~/.claude` inside the container.

## Install

```sh
git clone … ~/projects/claude-isolated      # must live under ~/projects
ln -s ~/projects/claude-isolated/claude.sh ~/.local/bin/claude
cd ~/projects/some-project && claude        # first run builds the image
```

## Container runtimes

The same launcher and Dockerfile work with **podman**, **Docker** and
**apple/container** (macOS, Apple silicon).

The launcher picks the runtime like this:

1. If `CLAUDE_ISOLATED_CONTAINER_RUNTIME` is set to `podman`, `docker` or
   `container`, it uses that runtime. An unknown or missing runtime is an error.
2. Otherwise it uses the first one it finds of podman, Docker, then `container`.
   `container` is only considered on macOS.

```sh
export CLAUDE_ISOLATED_CONTAINER_RUNTIME=docker   # e.g. in your shell profile
```

Each runtime keeps its own image and cache volumes. After switching runtimes,
the first run builds the image again.

### How the runtimes differ

All of these differences live in the **runtime adapter** block of `claude.sh`.

| Concern | podman | Docker | apple/container |
|---|---|---|---|
| Host user mapping | `--userns=keep-id` | rootful / Docker Desktop: `--user uid:gid`. Rootless (detected via `docker info`): no flag, since container root is already your user | `--user uid:gid` |
| Privilege reduction | `--cap-drop=all --security-opt=no-new-privileges` | same | `--cap-drop ALL` (each container is its own VM, and `--security-opt` is not supported) |
| Session user (`exec`) | default, the keep-id user | same as the container: `--user uid:gid`, or none when rootless | `--user uid:gid` (the default isn't documented) |
| Detach keys (`exec`) | disabled (`--detach-keys=`) | set to `ctrl-^ ×3`. An empty value would mean the default `ctrl-p,ctrl-q`, which steals Ctrl-P | n/a |
| Hostname | `claude-isolated` | `claude-isolated` | not supported |
| List running container names | `ps --format '{{.Names}}'` | same | `list --quiet` |
| After a build | nothing | nothing | `builder stop`, unless the builder was already running before the build (the cache is kept) |
| `--isolated-rebuild-all` | `--pull=newer --no-cache` | `--pull --no-cache` | `--pull --no-cache` |
| tmpfs options | `rw,exec,nosuid,nodev,mode=1777,size=2g` | same | `mode=1777,size=2g` |

The rest is identical on all three runtimes:
- The boundary check and the self-project guard.
- The `--read-only` root filesystem, with tmpfs `/tmp` and `$HOME`.
- The mounts: the project, `claude-config` and a per-project cache volume. The
  launcher creates the cache volume explicitly if it is missing.
- One container per project, named `claude-iso-<project folder>`. Use the name
  with `ps`, `logs` and `exec`; apple/container would otherwise show only a
  UUID. See "Sessions and the container lifecycle" below.
- The image is built with your host user and group: same names, uid and gid,
  and your `$HOME`. So `id` and `ls -l` inside the container look like they do
  on the host. If Debian already uses one of your ids or names, the Debian entry
  is renamed out of the way. For example, macOS gid 20 `staff` would otherwise
  show up as Debian's `dialout`.
- Git identity: `user.name` and `user.email` only. The launcher resolves them
  on the host with `git config --get`, from the current directory, so
  `includeIf` and repo-local settings apply. It passes them in through
  `GIT_CONFIG_COUNT`/`GIT_CONFIG_KEY_n`/`GIT_CONFIG_VALUE_n`, so they take
  precedence over `claude-config/gitconfig`. Nothing else from the host git
  config is passed in: no credentials, helpers or signing keys. Pushing is meant
  to happen from the host. To add a key, add it to `GIT_HOST_KEYS` in
  `claude.sh`, and only add keys that can't carry a secret.
- The env passthrough, set per session: `ANTHROPIC_*`, `CLAUDE_CODE_*`, `TERM`,
  `COLORTERM` and `TZ`. If `TZ` is unset, it comes from the host's
  `/etc/localtime`.
- The empty build context.

### Sessions and the container lifecycle

Each project has at most one container. Every `claude`, or
`claude --isolated-shell`, runs as a **session** that is `exec`'d into it:

- **First session:** the launcher starts the container detached
  (`run -d --rm --init`). Its main process is a small keepalive script, not
  Claude. The session is then `exec`'d in, with its own working directory, its
  own env and the git identity resolved on the host for that directory.
- **More sessions:** these join the running container silently. They are
  ordinary processes side by side in one container, so Claude Code sees and
  handles several instances the same way it does on a normal machine.
- **Shutdown:** the container lives while any `claude` process runs in it.
  About 2 s after the last `claude` exits, the keepalive exits and `--rm`
  removes the container. Everything still inside goes with it: open
  `--isolated-shell` sessions, detached background processes and dev servers,
  and processes that cleared their environment. A `claude` counts from the
  moment its session starts, before Node sets the process title. Any other
  process titled `claude`, such as a `claude -p` that Claude runs itself, counts
  too.
- **Shell rule:** until a `claude` has run in the container, open
  `--isolated-shell` sessions keep it up. So a shell works on its own, for
  example to debug when Claude won't start. Once a `claude` has run, only
  `claude` processes count. A shell started in the ~2 s after the last `claude`
  exits may be ended with that container. Start it again and it gets a fresh
  container.
- **Hang-up:** if the terminal window closes, the ssh connection drops or the
  launcher is killed (SIGHUP, SIGTERM, SIGINT or SIGQUIT), the launcher ends every
  process of *that* session inside the container. Every process carries the
  session's `CLAUDE_ISOLATED_SESSION_ID`. The launcher sends SIGHUP, then
  SIGTERM, then SIGKILL. Killing only the runtime's `exec` client would not
  reliably stop them. Other sessions are untouched. `kill -9` of the launcher
  can't be caught.
- **Races:** a launcher reserves the container before it `exec`s, so a container
  that is just shutting down isn't joined. A fresh one is started instead.
  Startup also handles two launchers starting the container at the same moment.

Trade-offs of sharing one container:
- Sessions share `/tmp`, `$HOME` (2 GB tmpfs each), memory and the cache volume.
  On apple/container this means one VM and one warm cache. One session filling
  `/tmp` affects the others.
- A rebuilt image only takes effect once every session in the project has
  exited. Until then, new sessions join the container still running on the old
  image.
- The first launch makes two runtime calls (`run -d`, then `exec`), so it is a
  little slower to start. Later sessions start faster.

If a container ever gets stuck, `$RT rm -f claude-iso-<project>` clears it.

### Security notes

- **podman (rootless)** has the strongest default posture. Nothing runs as
  root on the host.
- **Docker (rootful)** talks to a root daemon. Anyone who can reach the docker
  socket is root-equivalent on the host. The container runs as your uid with
  all capabilities dropped, but the daemon is a larger trusted base than
  rootless podman. Rootless Docker avoids this.
- **apple/container** runs each container in its own lightweight VM, which is a
  strong boundary. Bind mounts go through virtiofs.

## Flags

These flags are handled by the launcher. Everything else is passed to `claude`.
`claude --help` (or `-h`) prints a summary of the wrapper first, then Claude
Code's own help. Outside a project, it prints just the wrapper summary.

| Flag | Effect |
|---|---|
| `--isolated-rebuild` | Refresh Claude Code in the image. This is fast because the OS layers are cached. |
| `--isolated-rebuild-all` | Rebuild from scratch and re-pull Debian. |
| `--isolated-shell` | Open bash in the same sandbox instead of Claude. |
| `--isolated-clean-cache` | Delete this project's package-cache volume, then start. |
| `--isolated-clean-all-caches` | Delete every `claude-cache-*` volume for the current runtime, then exit. |

These environment variables also change what the launcher does:
- `CLAUDE_ISOLATED_CONTAINER_RUNTIME` forces a runtime, as described above.
- `CLAUDE_ISOLATED_ALLOW_SELF=1` allows running inside this project.

## Verifying a runtime

Run these checks for each runtime you use, and again after any change to the
adapter block:

1. `CLAUDE_ISOLATED_CONTAINER_RUNTIME=<rt> claude --isolated-rebuild-all`
   builds the image.
2. In `~/projects/foo`, run `claude --isolated-shell`. Then check:
   - `id` shows your uid, or root under rootless Docker.
   - `touch x` works, and on the host `ls -ln x` shows the file owned by you.
   - `touch /cache/t ~/t /tmp/t` works.
   - `date` shows your local time.
3. In `claude`, Ctrl-P reaches the app. This matters for Docker's detach keys.
4. Running from `~` refuses to start. Running from this project refuses to
   start unless `CLAUDE_ISOLATED_ALLOW_SELF=1` is set.
5. `--isolated-clean-cache` and `--isolated-clean-all-caches` remove the
   volumes. Run them with no session open.
6. Sessions:
   - Start `claude`, then start a second `claude` in the same project. It
     joins without prompting. `$RT ps` shows a single `claude-iso-<project>`.
   - In that second session, `env | grep -c ANTHROPIC_` and
     `git config user.name` show the values passed from the host. On
     apple/container, this checks that `-e NAME` without a value works for
     `exec`.
   - Exit the first session. The second keeps working.
   - Exit the second. Within a few seconds the container is gone (`$RT ps -a`).
   - Close the terminal window of one session. Its `claude` disappears from
     `$RT exec claude-iso-<project> ps ax`, and the other session keeps going.
   - Start `claude --isolated-shell` while Claude runs. `ps ax` shows the
     `claude` process, so you're in the same container.

If `--user uid:gid` cannot write to the bind mounts or the cache volume, on
apple/container or under rootless Docker, the fix is to run as root in the
container. To do that, drop `RT_USER` and add `-e IS_SANDBOX=1`, so that
`--dangerously-skip-permissions` is still accepted. Make this change only in
the adapter.
