# claude-isolated — notes for agents

This project is a launcher, `claude.sh`, plus a `Dockerfile` that runs Claude
Code in a locked-down container. It supports three container runtimes: podman,
docker and apple/container (`container`). There is **one** launcher, and these
rules keep the three runtimes in sync:

1. **Runtime-specific code lives only in the adapter block.** That is the
   `case $RT in` block that sets `RT_BUILD_FRESH`, `RT_USER`, `RT_HARDEN`,
   `RT_EXTRA`, `RT_TMPFS_OPTS`, `RT_EXEC_USER`, `RT_EXEC_EXTRA`, `RT_PS_NAMES`,
   `RT_BUILDER_STATUS` and
   `RT_BUILDER_STOP`. Never write `if [[ $RT == … ]]` or a
   runtime's name anywhere else in the script.
2. **Decide every new option for all three runtimes.** When you add a
   run/build/volume option, either it works with the same spelling on all
   three, and goes in the shared code, or each adapter branch gets an explicit
   value, which may be empty. Add or update the matching row in README.md's
   "How the runtimes differ" table in the same change.
3. **Prefer the uniform verbs**, which behave the same on all three runtimes:
   `build`, `run`, `image inspect`, `volume inspect`, `volume create`,
   `volume ls -q`, `volume rm`. Avoid runtime-only conveniences such as
   `podman image exists` or `--filter`.
4. **Keep the Dockerfile runtime-neutral.** It must build unchanged with
   buildah (podman) and BuildKit (docker, apple/container), on x86_64 and
   aarch64. Keep registry references fully qualified, e.g. `docker.io/library/…`.
5. **The launcher must run under bash 3.2**, because macOS `/bin/bash` is 3.2
   and apple/container and Docker Desktop users run on macOS:
   - Don't use `mapfile`, `declare -A`, `${x,,}`, `&>>` or `realpath -e`.
   - Expand arrays that may be empty as `${a[@]+"${a[@]}"}`.
   - Don't assume GNU-only tools; for example, `sha1` falls back to `shasum`.
6. **Don't weaken the security boundaries.** These must hold on every runtime:
   - the `~/projects/<name>` boundary check
   - the self-project guard
   - the empty build context, so `claude-config/` is never sent to a builder
   - the read-only root filesystem with dropped capabilities
7. Before finishing, run `shellcheck claude.sh` and make sure it is clean. If
   you touched the adapter, tell the user which rows of the README's
   "Verifying a runtime" checklist need re-running on which runtimes. No
   runtime is available inside the sandbox.
8. **The session/keepalive protocol is shared, container-side `sh`.** The
   protocol consists of `KEEPALIVE_SH`, `RESERVE_SH`, `SESSION_SH` and
   `KILL_SESSION_SH` in `claude.sh`. They talk through files in `/tmp`: the
   pending, closing and per-session pid files. The lifetime rule is: the
   container lives while a `claude` runs. Until one has run, `--isolated-shell`
   sessions keep it up. Change them together, and re-run the
   local protocol test: run the snippets with `sh` on any Linux box, as
   described in the comments there. Every `exec` that starts a session must go
   through `SESSION_SH`, with its kind (`claude` or `shell`) and
   `CLAUDE_ISOLATED_SESSION_ID` set. The hang-up cleanup uses the ID. The launcher must stay the parent of the
   runtime client, not `exec` it, so its hang-up traps can clean up.
