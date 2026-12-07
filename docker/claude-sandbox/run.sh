#!/usr/bin/env bash
# Run Claude Code in a sandboxed container with full internet
# but filesystem-jailed to the current working directory.
#
# Auto-detects Docker or Apptainer (for HPC/RHEL servers).
#
# Usage:
#   ./run.sh                    # interactive, auto-named <launchdir>-<pid>, Remote Control on
#   ./run.sh govspend           # interactive, named "govspend", Remote Control on
#   ./run.sh -p "collect news"  # non-interactive task, NO Remote Control seat

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
IMAGE_NAME="claude-sandbox"

# gmail-dl MCP server lives OUTSIDE any single project tree (me/personal/gmail-mcp),
# so a session launched from elsewhere (e.g. Valborg's cron, cwd=household/) doesn't
# get it via the cwd auto-mount and its user-scope registration dangles. Bind it into
# EVERY sandbox at its real path so the registration resolves regardless of launch dir.
# Guarded by existence so it's a no-op where the dir isn't present (e.g. the laptop).
# NOTE: this mounts a raw read-only Gmail token (token.json) into every sandbox
# session — a deliberate breadth choice, not an opt-in gate.
GMAIL_MCP_DIR=/projects/ec113/henrik/personal/me/personal/gmail-mcp

# --- Detect container runtime ---
if command -v docker &>/dev/null; then
    RUNTIME=docker
elif command -v apptainer &>/dev/null; then
    RUNTIME=apptainer
elif command -v singularity &>/dev/null; then
    RUNTIME=singularity
else
    echo "Error: No container runtime found (need docker, apptainer, or singularity)" >&2
    exit 1
fi

# --- Claude args ---
CLAUDE_ARGS=(--dangerously-skip-permissions)

# --- Arguments ---------------------------------------------------------------
# BREAKING CHANGE 2026-08-12: a bare positional used to be the print-mode TASK; it is
# now the session NAME, and the task moved behind -p. Rationale: naming a session is the
# common interactive case (concurrent sandboxes are otherwise indistinguishable to
# ListAgents/SendMessage), while print mode is a handful of cron lines. Every known
# caller — Valborg's five cron jobs and the template in household/brain-up.sh — was
# migrated in the same commit. As a backstop against an unmigrated caller silently
# opening an interactive session named "act as Valborg and run daily-job.md", a
# positional containing whitespace is a hard error rather than a name.
CS_TASK=""
while [ $# -gt 0 ]; do
    case "$1" in
        -p|--print)
            [ $# -ge 2 ] || { echo "run.sh: -p needs a task string" >&2; exit 2; }
            CS_TASK="$2"; shift 2 ;;
        -n|--name)
            [ $# -ge 2 ] || { echo "run.sh: -n needs a name" >&2; exit 2; }
            CS_NAME="$2"; shift 2 ;;
        -h|--help)
            sed -n '2,10p' "$0"; exit 0 ;;
        -*)
            echo "run.sh: unknown option '$1' (interactive: run.sh [name]; task: run.sh -p \"…\")" >&2
            exit 2 ;;
        *[[:space:]]*)
            echo "run.sh: '$1' looks like a task, not a session name." >&2
            echo "        Print mode now needs -p:  run.sh -p \"$1\"" >&2
            exit 2 ;;
        *)
            CS_NAME="$1"; shift ;;
    esac
done

# Interactive iff no task was given. Print mode must never hold a Remote Control seat,
# so this single flag gates every RC decision below.
INTERACTIVE=true
[ -n "$CS_TASK" ] && INTERACTIVE=false

# Resolved once at the bottom: display name, and the RC connection name (empty = no RC).
SESSION_NAME=""
RC_NAME=""

# --- Optional: Claude Code channels (e.g. the Telegram household bot) ---
# CS_CHANNELS=telegram cs   →  launch with the Telegram plugin channel so a
# bot session (Valborg) runs prompt-free inside the sandbox. Run it from the
# household repo (~/me/household) so /workspace jails her to the household brain
# and nothing else. Accepts the convenience alias `telegram`
# or a full channel spec. The token (~/.claude/channels/telegram/.env) and
# plugin cache live on the mounted, real ~/.claude, so they persist across runs.
if [ -n "${CS_CHANNELS:-}" ]; then
    case "$CS_CHANNELS" in
        telegram) CHANNELS_SPEC="plugin:telegram@claude-plugins-official"
                  # This is the household bot (Valborg). Name the session "Valborg" (in the
                  # prompt box / /resume picker / terminal title) and name its Remote Control
                  # connection the same, so it can be driven/watched from the Claude app.
                  # The RC half is dropped automatically in print mode by the resolver below.
                  SESSION_NAME=Valborg; RC_NAME=Valborg
                  # Bound over /workspace/.claude/settings.local.json below — the only place the
                  # Telegram plugin is enabled. See the CS_TELEGRAM_ENABLE_SRC block.
                  CS_TELEGRAM_ENABLE_SRC="${CS_TELEGRAM_ENABLE_SRC:-$HOME/.claude/channels/telegram/enable-plugin.json}" ;;
        *)        CHANNELS_SPEC="$CS_CHANNELS" ;;
    esac
    CLAUDE_ARGS+=(--channels "$CHANNELS_SPEC")
    # The plugin's MCP server is a bun process, and claude spawns it as a NON-login
    # subprocess — so the host ~/.bun/bin that .bashrc puts on PATH never reaches it
    # inside the container (verified on educloud: it can't find bun and the bot goes
    # silent). Inject bun onto the container PATH for every process. (Apptainer path
    # only; the Docker image bakes bun in and ignores these.)
    if [ -d "$HOME/.bun/bin" ]; then
        export APPTAINERENV_PREPEND_PATH="$HOME/.bun/bin${APPTAINERENV_PREPEND_PATH:+:$APPTAINERENV_PREPEND_PATH}"
        export SINGULARITYENV_PREPEND_PATH="$APPTAINERENV_PREPEND_PATH"
    fi
fi

# --- Optional: pin the Remote Control / display name (e.g. Saga, the work brain) ---
# CS_REMOTE_CONTROL=Saga  →  force both names to "Saga" (no plugin channel — Saga has no
# Telegram poller; she's reached only via Remote Control). Since RC is now the default for
# every interactive session, this env var no longer *enables* anything; it only pins the
# name, and is kept because work/brain-up.sh sets it. No-op when unset.
if [ -n "${CS_REMOTE_CONTROL:-}" ]; then
    SESSION_NAME="$CS_REMOTE_CONTROL"; RC_NAME="$CS_REMOTE_CONTROL"
fi

# --- Optional: extra read-write bind mounts (space-separated host:container specs) ---
# CS_BIND="/host/a:/workspace/a /host/b:/workspace/b" → appended as --bind (apptainer) / -v (docker).
# Used by the `saga` launcher to bind the sibling research/ + teach/ workbenches (and the Saga⇄Valborg
# mailbox) INTO a work-rooted jail, so the raw-data lake and personal/ stay out by absence. No-op when
# unset, so `cs` and the Valborg launcher are unaffected.
EXTRA_BIND_APPT=()
EXTRA_BIND_DOCK=()
if [ -n "${CS_BIND:-}" ]; then
    for spec in $CS_BIND; do
        EXTRA_BIND_APPT+=(--bind "$spec")
        EXTRA_BIND_DOCK+=(-v "$spec")
    done
fi

# --- Telegram plugin: enable it HERE and nowhere else ---
# The plugin's MCP server starts long-polling getUpdates the moment it loads, and it SIGTERMs
# whoever holds ~/.claude/channels/telegram/bot.pid — Telegram allows exactly one consumer per
# token. So any OTHER Claude session that merely *loads* the plugin steals the bot from Valborg,
# and if that session wasn't started with --channels it swallows the messages silently (they
# arrive as notifications a non-channel CLI ignores). Enablement is therefore OFF at user scope
# and OFF in the household repo's own .claude/settings.local.json; this bind overlays that file
# with an enabling copy that exists only inside the container, so the ONLY way to load the plugin
# is through this launcher. ($HOME is the real host home in here — apptainer auto-mounts it — so
# there is no user-scope file the container has and the host doesn't.)
if [ -n "${CS_TELEGRAM_ENABLE_SRC:-}" ] && [ -f "$CS_TELEGRAM_ENABLE_SRC" ] \
   && [ -f "$(pwd)/.claude/settings.local.json" ]; then
    EXTRA_BIND_APPT+=(--bind "$CS_TELEGRAM_ENABLE_SRC":/workspace/.claude/settings.local.json)
    EXTRA_BIND_DOCK+=(-v "$CS_TELEGRAM_ENABLE_SRC":/workspace/.claude/settings.local.json)
fi

# --- Shared secrets: make ~/secrets/ resolve to the same path in both runtimes ---
# The resolver (diarios.secrets / proxy.py) checks `~/secrets/secrets.env` — Path.home()-relative,
# so it is CWD-independent and survives launching from a sibling workbench (`teach`) or a subdir,
# which the workspace-tree candidates do not. We just have to make `~/secrets/` reachable in each
# runtime; no $RESEARCH_SECRETS env var is needed (the resolver still honours it as an override).
# Guarded on existence → no-op on a machine without the secrets repo. See research/rules/secrets.md.
SECRETS_SRC="$HOME/secrets"
SECRETS_APPT=()
SECRETS_DOCK=()
if [ -d "$SECRETS_SRC" ]; then
    # apptainer: container $HOME == host $HOME (auto-mounted at its host path), so host ~/secrets/
    # is already reachable at ~/secrets/ inside — nothing to bind.
    SECRETS_APPT=()
    # docker: container $HOME is /home/henrik, so bind the whole dir there (read-only) to match.
    SECRETS_DOCK=(-v "$SECRETS_SRC":/home/henrik/secrets:ro)
fi

# --- Keep the in-container Claude Code current -------------------------------
# The image bakes whatever `npm install -g @anthropic-ai/claude-code`
# (lib/install-system.sh) resolved at BUILD time, and the Apptainer path below
# only rebuilds when the .sif is MISSING — so the sandbox stayed pinned to its
# build-day version (2.1.201, Jul 2026) while the host kept updating. The launch
# shell's PATH cannot help: the SIF %runscript is `exec claude "$@"`, run with
# only the image %environment and never as a login shell, so neither the host
# PATH nor ~/.bashrc reaches it. Bind the host's npm-GLOBAL install over the
# image's copy instead — modern claude ships as a self-contained native ELF
# (bin/claude.exe, no node needed), so the sandbox tracks the host's
# auto-updates with no image rebuild. We look at the install locations directly,
# NOT at `command -v claude`: ~/.bashrc may prepend a pinned project-local
# node_modules/.bin that shadows them. Read-only so a
# container-side self-update can't rewrite the host install — the host owns
# updating. CS_CLAUDE_BIN_DIR overrides; set it to "" to keep the image's copy.
#
# Two host install shapes exist and BOTH are a self-contained native ELF:
#   - npm-global package dir (educloud): <global node_modules>/@anthropic-ai/
#     claude-code, with bin/claude.exe inside -> bind the whole dir over the
#     image package.
#   - native installer (laptop): a single versioned ELF under
#     ~/.local/share/claude/versions/, reached via the stable launcher symlink
#     ~/.local/bin/claude -> bind that one file over the image's bin/claude.exe.
# Whichever candidate reports the NEWER version wins (see the version-pick note
# below). CS_CLAUDE_BIN_DIR forces the dir form, CS_CLAUDE_BIN forces a single
# ELF; set either to "" to keep the image's own copy.
#
# We bind a CACHED COPY of the chosen install, never the host install itself
# (2026-12-03). Binding it directly made every resident sandbox hold the host's
# bin/claude.exe open, and npm upgrades by renaming the old package dir aside and
# then deleting it — which on NFS cannot remove an open file (it becomes an
# undeletable .nfs* ghost), so npm's reify aborts with EBUSY and leaves the host
# install GUTTED: the real package renamed away, a .claude-code-XXXX holding the
# ghost, and every sandbox silently back on the image's build-day copy. Copying
# breaks that coupling — the cache is keyed by version and only ever added to, so
# the host's auto-update never has to unlink something a sandbox is running.
#
# The container's own auto-updater is switched OFF too (DISABLE_AUTOUPDATER=1 in
# both exec paths below). It could never succeed — the image's node_modules is a
# read-only SIF, so every attempt died with EROFS — but it retried every minute or
# two per session, and across a dozen resident sandboxes that is a steady stream of
# doomed `npm install --global` runs. The host owns updating, as the note above says.
IMAGE_CLAUDE_PKG=/usr/local/lib/node_modules/@anthropic-ai/claude-code
IMAGE_CLAUDE_EXE="$IMAGE_CLAUDE_PKG/bin/claude.exe"
CS_CLAUDE_CACHE="${CS_CLAUDE_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/claude-sandbox/versions}"
if [ -z "${CS_CLAUDE_BIN_DIR+x}" ]; then
    CS_CLAUDE_BIN_DIR=""
    # Derive npm's global node_modules without spawning npm (~300ms per launch):
    # the npm on PATH resolves to <global node_modules>/npm/bin/npm-cli.js.
    NPM_BIN="$(command -v npm 2>/dev/null || true)"
    if [ -n "$NPM_BIN" ]; then
        NPM_CLI="$(readlink -f "$NPM_BIN")"
        CS_CLAUDE_BIN_DIR="$(dirname "$(dirname "$(dirname "$NPM_CLI")")")/@anthropic-ai/claude-code"
    fi
fi
if [ -z "${CS_CLAUDE_BIN+x}" ]; then
    CS_CLAUDE_BIN=""
    # NOT `command -v claude`: ~/.bashrc shadows it with a pinned project-local
    # node_modules/.bin. The installer's launcher symlink is stable and follows
    # to the current version ELF, so this tracks the host's auto-updates.
    if [ -x "$HOME/.local/bin/claude" ]; then
        CS_CLAUDE_BIN="$(readlink -f "$HOME/.local/bin/claude")"
    fi
fi
# Report a candidate's version WITHOUT exec'ing the 420MB ELF (~1s each): the npm
# package carries package.json, and the native installer encodes the version in the
# path under .../versions/. Both native layouts are accepted — the ELF named by its
# version (.../versions/2.1.335, what `claude install` writes today) and the older
# .../versions/<v>/claude. Empty = unknown, which sorts last.
cs_claude_version() {
    case "$1" in
        */bin/claude.exe)
            sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
                "${1%/bin/claude.exe}/package.json" 2>/dev/null | head -1 ;;
        *) printf '%s\n' "$1" | sed -n 's#.*/versions/\([^/]*\).*#\1#p' ;;
    esac
}

# Pick the NEWEST working candidate rather than a fixed preference order. The old
# code took the npm-global dir whenever it existed, so a half-installed one (see
# the ghost note above) or an older one beat a newer install elsewhere — and did it
# silently. Each candidate must have a RUNNABLE exe to qualify, which is what the
# gutted install failed.
CLAUDE_SRC=""        # host path to copy
CLAUDE_SRC_EXE=""    # the ELF inside it, for the cache key
CLAUDE_SRC_KIND=""   # dir | exe
CLAUDE_SRC_VER=""
cs_consider() {
    local kind="$1" exe="$2" ver
    [ -n "$exe" ] && [ -x "$exe" ] || return 0
    ver="$(cs_claude_version "$exe")"
    # Prefer a known version over an unknown one; otherwise newest by `sort -V`.
    if [ -n "$CLAUDE_SRC" ]; then
        [ -n "$ver" ] || return 0
        if [ -n "$CLAUDE_SRC_VER" ] \
           && [ "$(printf '%s\n%s\n' "$ver" "$CLAUDE_SRC_VER" | sort -V | tail -1)" = "$CLAUDE_SRC_VER" ]; then
            return 0
        fi
    fi
    CLAUDE_SRC_KIND="$kind"; CLAUDE_SRC_VER="$ver"; CLAUDE_SRC_EXE="$exe"
    case "$kind" in dir) CLAUDE_SRC="${exe%/bin/claude.exe}" ;; *) CLAUDE_SRC="$exe" ;; esac
}
[ -n "$CS_CLAUDE_BIN_DIR" ] && cs_consider dir "$CS_CLAUDE_BIN_DIR/bin/claude.exe"
[ -n "$CS_CLAUDE_BIN" ]     && cs_consider exe "$CS_CLAUDE_BIN"

CLAUDE_BIN_APPT=()
CLAUDE_BIN_DOCK=()
if [ -n "$CLAUDE_SRC" ]; then
    # Materialise the chosen install under the cache, then bind THAT. The slot is
    # keyed by version when we know it and otherwise by the exe's size+mtime, so a
    # changed install always lands in a fresh slot and an unchanged one is copied
    # exactly once. The copy is atomic-by-rename, so a concurrent launch can never
    # bind a half-written ELF.
    CACHE_KEY="$CLAUDE_SRC_VER"
    [ -n "$CACHE_KEY" ] || CACHE_KEY="$(stat -c '%s-%Y' "$CLAUDE_SRC_EXE" 2>/dev/null || echo unversioned)"
    CACHE_SLOT="$CS_CLAUDE_CACHE/$CACHE_KEY-$CLAUDE_SRC_KIND"
    if [ -e "$CACHE_SLOT/.complete" ]; then
        :
    else
        echo "cs: caching Claude Code ${CLAUDE_SRC_VER:-(unversioned)} for the sandbox..." >&2
        STAGE="$CACHE_SLOT.staging.$$"
        rm -rf "$STAGE"
        mkdir -p "$(dirname "$CACHE_SLOT")" "$STAGE"
        if cp -a "$CLAUDE_SRC" "$STAGE/payload" 2>/dev/null && touch "$STAGE/.complete"; then
            rm -rf "$CACHE_SLOT"
            mv "$STAGE" "$CACHE_SLOT" 2>/dev/null || rm -rf "$STAGE"
        else
            rm -rf "$STAGE"
            echo "cs: WARNING: could not cache Claude Code; using the host install directly." >&2
            CACHE_SLOT=""
        fi
    fi
    if [ -n "$CACHE_SLOT" ] && [ -e "$CACHE_SLOT/payload" ]; then
        BIND_SRC="$CACHE_SLOT/payload"
    else
        BIND_SRC="$CLAUDE_SRC"
    fi
    case "$CLAUDE_SRC_KIND" in
        dir) CLAUDE_BIN_APPT=(--bind "$BIND_SRC":"$IMAGE_CLAUDE_PKG":ro)
             CLAUDE_BIN_DOCK=(-v "$BIND_SRC":"$IMAGE_CLAUDE_PKG":ro) ;;
        exe) CLAUDE_BIN_APPT=(--bind "$BIND_SRC":"$IMAGE_CLAUDE_EXE":ro)
             CLAUDE_BIN_DOCK=(-v "$BIND_SRC":"$IMAGE_CLAUDE_EXE":ro) ;;
    esac
    # Drop cache slots untouched for a fortnight so this doesn't grow without bound
    # (~420MB/version). Failures are ignored: a slot a running sandbox still holds
    # open simply survives to the next sweep.
    find "$CS_CLAUDE_CACHE" -mindepth 1 -maxdepth 1 -type d -atime +14 \
         -exec rm -rf {} + 2>/dev/null || true
else
    # Loud, because the silent version of this is the bug that started all of it:
    # the sandbox keeps running the image's build-day Claude and nothing says so.
    echo "cs: WARNING: no runnable host Claude Code found — the sandbox will use the" >&2
    echo "    image's build-day copy, which is likely far behind. Repair with:" >&2
    echo "      ~/.local/share/claude/versions/<any-version> install latest" >&2
    echo "    (native build; NEVER npm install -g on the NFS home: it guts itself)" >&2
fi

if [ "$INTERACTIVE" = false ]; then
    CLAUDE_ARGS+=(-p "$CS_TASK")
elif [ -n "${CS_SEED:-}" ]; then
    # Interactive initial prompt (a BARE positional, NOT -p): claude starts by processing this
    # seed and then STAYS interactive. Used by the Saga daemon to seed her always-on Remote
    # Control session. Only when no -p task is given (a task means print mode above).
    CLAUDE_ARGS+=("$CS_SEED")
fi

# --- Session name + Remote Control -------------------------------------------
# --- Shared workspace packages (diarios, llmkit: Python; lstools: R) ---
# These live in <workspace>/packages, which is under /workspace only when `cs` is launched
# at the workspace root. Bind the folder at a fixed path so every sandbox finds them, put the
# Python ones on PYTHONPATH, and keep a persistent R library (R_LIBS_USER) that holds lstools
# built against the image's R. ensure_lstools reinstalls it only when the lstools source or
# the image changes (stamp = source hash + image key), so a normal launch costs nothing.
# Projects' own fallbacks (SConstruct diarios_dir, path.py sys.path) keep working.
PKGS_SRC="$(cd "$SCRIPT_DIR/../../.." && pwd)/packages"
R_LIB_HOST="${CS_R_LIB:-${XDG_CACHE_HOME:-$HOME/.cache}/claude-sandbox/r-libs}"
mkdir -p "$R_LIB_HOST"
PKG_BIND_APPT=(--bind "$R_LIB_HOST":/opt/r-libs)
PKG_BIND_DOCK=(-v "$R_LIB_HOST":/opt/r-libs)
SANDBOX_PYTHONPATH=""
if [ -d "$PKGS_SRC" ]; then
    PKG_BIND_APPT+=(--bind "$PKGS_SRC":/opt/pkgs)
    PKG_BIND_DOCK+=(-v "$PKGS_SRC":/opt/pkgs)
    SANDBOX_PYTHONPATH="/opt/pkgs/diarios:/opt/pkgs/llmkit"
fi

lstools_stamp() {
    cat "$PKGS_SRC"/lstools/DESCRIPTION "$PKGS_SRC"/lstools/NAMESPACE \
        "$PKGS_SRC"/lstools/R/*.R 2>/dev/null | sha1sum | cut -c1-12
}
# ensure_lstools <image-key> <command prefix that runs a command in the image with the binds>
ensure_lstools() {
    local key="$1"; shift
    [ -d "$PKGS_SRC/lstools" ] || return 0
    local want; want="$(lstools_stamp) $key"
    [ "$(cat "$R_LIB_HOST/.lstools-stamp" 2>/dev/null)" = "$want" ] && return 0
    echo "Installing lstools into the sandbox R library ($R_LIB_HOST)..."
    if "$@" R CMD INSTALL --no-test-load --library=/opt/r-libs /opt/pkgs/lstools \
            >"$R_LIB_HOST/.lstools-install.log" 2>&1; then
        echo "$want" >"$R_LIB_HOST/.lstools-stamp"
    else
        echo "WARNING: lstools install failed; see $R_LIB_HOST/.lstools-install.log" >&2
    fi
}

# Every launch has cwd=/workspace inside the container, so Claude would auto-derive the
# SAME display name for all of them, leaving concurrent sessions ambiguous to address via
# ListAgents/SendMessage. So always name the session: an explicit name (positional, -n, or
# CS_NAME) wins; otherwise fall back to the host launch dir + PID, unique per session.
SESSION_NAME="${SESSION_NAME:-${CS_NAME:-$(basename "$(pwd)")-$$}}"
CLAUDE_ARGS+=(--name "$SESSION_NAME")

# Remote Control on by default for INTERACTIVE sessions, so any sandbox can be driven or
# watched from the Claude app without deciding at launch. Print mode never gets a seat:
# a cron job that exits would leave a dangling connection, and headless runs are exactly
# what the Valborg/Saga comments meant by "must never hold a Remote Control seat".
# CS_NO_RC=1 opts a one-off out.
if [ "$INTERACTIVE" = true ] && [ -z "${CS_NO_RC:-}" ]; then
    CLAUDE_ARGS+=(--remote-control "${RC_NAME:-$SESSION_NAME}")
fi

# --- Docker path ---
if [ "$RUNTIME" = "docker" ]; then
    if ! docker image inspect "$IMAGE_NAME" &>/dev/null; then
        echo "Building $IMAGE_NAME Docker image..."
        docker build -t "$IMAGE_NAME" "$SCRIPT_DIR"
    fi
    ensure_lstools "$(docker image inspect -f '{{.Id}}' "$IMAGE_NAME")" \
        docker run --rm -e R_ENVIRON_USER=/dev/null "${PKG_BIND_DOCK[@]}" "$IMAGE_NAME"

    WHATSAPP_MOUNT=()
    if [ -d "$HOME/whatsapp-mcp" ]; then
        WHATSAPP_MOUNT=(-v "$HOME/whatsapp-mcp":/home/henrik/whatsapp-mcp)
    fi

    GMAIL_MOUNT=()
    if [ -e "$GMAIL_MCP_DIR" ]; then
        GMAIL_MOUNT=(-v "$GMAIL_MCP_DIR":"$GMAIL_MCP_DIR")
    fi

    # R_ENVIRON_USER/R_LIBS_USER: keep the container's R self-contained (see
    # the note above the Apptainer exec below).
    exec docker run --rm -it \
        -v "$(pwd)":/workspace \
        "${EXTRA_BIND_DOCK[@]}" \
        "${SECRETS_DOCK[@]}" \
        "${CLAUDE_BIN_DOCK[@]}" \
        -e R_ENVIRON_USER=/dev/null \
        -e LANG=C.UTF-8 -e LC_ALL=C.UTF-8 \
        -e R_LIBS_USER=/opt/r-libs \
        -e PYTHONPATH="$SANDBOX_PYTHONPATH" \
        "${PKG_BIND_DOCK[@]}" \
        -e DISABLE_AUTOUPDATER=1 \
        -v "$HOME/Dropbox":/home/henrik/Dropbox:ro \
        -v "$HOME/Dropbox/Transfer_Bocconi":/home/henrik/Dropbox/Transfer_Bocconi \
        -v "$HOME/Screenshots":/home/henrik/Screenshots:ro \
        -v "$HOME/Downloads":/home/henrik/Downloads:ro \
        -v "$HOME/.claude":/home/henrik/.claude \
        -v "$HOME/.claude.json":/home/henrik/.claude.json \
        -v "$HOME/.gitconfig":/home/henrik/.gitconfig:ro \
        -v "$HOME/.ssh":/home/henrik/.ssh:ro \
        -v "$HOME/.config/rclone-sandbox/rclone.conf":/home/henrik/.config/rclone/rclone.conf \
        "${WHATSAPP_MOUNT[@]}" \
        "${GMAIL_MOUNT[@]}" \
        -e TERM=xterm-256color \
        -e COLORTERM=truecolor \
        -e DATA_DIR=/workspace/data \
        -e UV_PROJECT_ENVIRONMENT=/home/henrik/.cache/uv-envs/whatsapp \
        -w /workspace \
        --network host \
        --memory=16g \
        --cpus=2 \
        "$IMAGE_NAME" \
        claude "${CLAUDE_ARGS[@]}"
fi

# --- Apptainer/Singularity path ---
SIF="$SCRIPT_DIR/$IMAGE_NAME.sif"

# Use project disk for build temp files (default /tmp is too small for TeX etc.)
export APPTAINER_TMPDIR="${APPTAINER_TMPDIR:-/projects/ec113/henrik/tmp}"
export SINGULARITY_TMPDIR="$APPTAINER_TMPDIR"
mkdir -p "$APPTAINER_TMPDIR"

if [ ! -f "$SIF" ]; then
    echo "Building $IMAGE_NAME.sif (this takes a while the first time)..."
    # Plain `apptainer build --fakeroot <sif> <def>` SEGFAULTS on this host:
    # EduCloud/Fox has no /etc/subuid mapping, so apptainer runs mksquashfs under
    # the libfakeroot shim, which corrupts it (SIGSEGV) even for a trivial image.
    # Workaround — build a --sandbox (fakeroot %post is fine, no mksquashfs), then
    # pack it to a SIF ourselves with a direct mksquashfs -no-xattrs (no fakeroot)
    # plus SIF assembly. The nfs4_acl/rootlesscontainers xattrs that -no-xattrs
    # drops are meaningless inside a .sif. Build from SCRIPT_DIR so the .def's
    # %files (lib/) resolve regardless of the caller's cwd. On a host that has
    # subuid set up, the plain one-line build works and this can be simplified.
    SBX="$APPTAINER_TMPDIR/$IMAGE_NAME.sbx.$$"
    SQFS="$APPTAINER_TMPDIR/$IMAGE_NAME.sqfs.$$"
    MKSQUASHFS="${MKSQUASHFS:-/usr/libexec/apptainer/bin/mksquashfs}"
    command -v "$MKSQUASHFS" >/dev/null 2>&1 || MKSQUASHFS=mksquashfs
    trap 'rm -rf "$SBX" "$SQFS" "$SIF"' EXIT
    rm -rf "$SBX" "$SQFS"
    ( cd "$SCRIPT_DIR" && "$RUNTIME" build --sandbox "$SBX" claude-sandbox.def )
    "$MKSQUASHFS" "$SBX" "$SQFS" -noappend -no-xattrs
    "$RUNTIME" sif new "$SIF"
    # datatype 4=Partition, parttype 2=PrimSys (bootable rootfs), partfs 1=Squashfs, partarch 2=amd64
    "$RUNTIME" sif add "$SIF" "$SQFS" --datatype 4 --parttype 2 --partfs 1 --partarch 2
    rm -rf "$SBX" "$SQFS"
    trap - EXIT
    echo "Built $SIF"
fi

# Locale: the host's LANG (en_US.UTF-8) is not generated in the image, so R fell back
# to plain C with seven 'Setting LC_* failed' warnings; C.UTF-8 ships in the image.
#
# Decouple the container's R from the host home R library. Apptainer auto-mounts
# $HOME, so ~/.Renviron (which pins R_LIBS_USER to ~/R_libs) and those packages
# leak in — but ~/R_libs is built against the host's R (4.6.0) while the image
# ships R 4.5.3, so arrow/ggplot2 fail with "undefined symbol R_MakeMissingBinding".
# Skip the host .Renviron (it only sets R_LIBS_USER) and point R at the persistent
# sandbox user lib (/opt/r-libs, see ensure_lstools); arrow/fixest/ggplot2 resolve from the image's system library
# (/usr/local/lib/R/site-library, populated by lib/install-r.sh). No rebuild needed.
ensure_lstools "$(stat -c %Y "$SIF")" \
    "$RUNTIME" exec --env R_ENVIRON_USER=/dev/null "${PKG_BIND_APPT[@]}" "$SIF"

GMAIL_BIND=()
if [ -e "$GMAIL_MCP_DIR" ]; then
    GMAIL_BIND=(--bind "$GMAIL_MCP_DIR":"$GMAIL_MCP_DIR")
fi

# Mirror the host's ~/Downloads into the container home (read-only). Apptainer
# auto-mounts the host $HOME at its host path, but that differs from the image's
# /home/henrik, so an explicit bind is needed (same reason as Screenshots).
# Guarded by existence — no-op where the dir isn't present.
DOWNLOADS_BIND=()
if [ -d "$HOME/Downloads" ]; then
    DOWNLOADS_BIND=(--bind "$HOME/Downloads":/home/henrik/Downloads:ro)
fi

exec "$RUNTIME" run \
    --bind "$(pwd)":/workspace \
    "${EXTRA_BIND_APPT[@]}" \
    "${SECRETS_APPT[@]}" \
    "${CLAUDE_BIN_APPT[@]}" \
    "${GMAIL_BIND[@]}" \
    --env "R_ENVIRON_USER=/dev/null" \
    --env "LANG=C.UTF-8" --env "LC_ALL=C.UTF-8" \
    --env "R_LIBS_USER=/opt/r-libs" \
    --env "PYTHONPATH=$SANDBOX_PYTHONPATH" \
    "${PKG_BIND_APPT[@]}" \
    --env "DISABLE_AUTOUPDATER=1" \
    --bind "$HOME/Screenshots":/home/henrik/Screenshots:ro \
    "${DOWNLOADS_BIND[@]}" \
    --bind "$HOME/.claude":/home/henrik/.claude \
    --bind "$HOME/.claude.json":/home/henrik/.claude.json \
    --bind "$HOME/.gitconfig":/home/henrik/.gitconfig:ro \
    --bind "$HOME/.ssh":/home/henrik/.ssh:ro \
    --bind /projects/ec113/henrik/.config/rclone-sandbox/rclone.conf:/rclone.conf \
    --env "RCLONE_CONFIG=/rclone.conf" \
    --env "TERM=xterm-256color" \
    --env "COLORTERM=truecolor" \
    --env "DATA_DIR=/workspace/data" \
    --pwd /workspace \
    "$SIF" \
    "${CLAUDE_ARGS[@]}"
