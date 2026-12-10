# util-scripts

> Personal development environment managed with Nix and [Hjem](https://github.com/feel-co/hjem).

Nixpkgs tracks `nixos-26.11`. Restish 2.3.0, ToolHive 0.51.4 (with the
explicit-OAuth patch), and remoteit-ssh 0.3.1 use non-flake source inputs pinned
in `flake.lock`. Restish and remoteit-ssh were already at their latest upstream
release/revision when checked. The source-built VS Code CLI follows the commit
and product metadata in the separately pinned `vscode-nixpkgs` input. Its source
is fetched by immutable commit, and dependencies come from that source's
`cli/Cargo.lock` (registry checksums and pinned Git revisions). Updating with
`nix flake update` requires no manual VS Code source or Cargo hash updates.
The first evaluation may fetch source trees; no prebuilt CLI is substituted.

The SwiftBar Time Machine section queries `tmutil status` and `tmutil latestbackup`
live, without cached state or preference-file lookups. Resilio status is also
queried on every refresh without caching. Only AWS cost data retains its cache.

## Usage

### Atuin server for PostgreSQL 13

On Apple Silicon macOS, Nix cross-compiles the server to Linux ARM64 and
assembles the image locally without a Linux builder or Docker daemon. On Linux,
the image targets the builder's native architecture (ARM64 or AMD64). Docker is
needed only to load or run the image:

```bash
image=$(nix build --no-link --print-out-paths .#atuin-server-pg13-image)
docker load -i "$image"
```

The `atuin-server-pg13:4ca8b77` image builds Atuin from commit `4ca8b77` and
lowers its PostgreSQL startup check from 14 to 13. It runs as a non-root user
and listens on port 8888. Supply the database connection string via
`ATUIN_DB_URI`. PostgreSQL 13 is outside upstream support. The current image
was verified for migration and startup on CockroachDB v26.4.0.

Set `ATUIN_DISABLE_PG_MIGRATION_LOCK=true` to skip SQLx advisory locking for
PostgreSQL-protocol databases that lack `pg_advisory_lock()`. Migrations and
checksum checks still run, and locking remains enabled by default. If disabling
locking, start only one instance until migrations finish. This switch alone
does not guarantee CockroachDB compatibility. The image omits the obsolete
history-count trigger and function from migrations `20220419082412`,
`20220421073605`, and `20230515221038`. The counter table is retained until the
upstream migration that drops it. These edits change SQLx checksums: use a fresh
database, not one that already applied the original migrations.

### Hjem file activation

Build

```bash
hjem standalone build \
  --config (nix build --print-out-paths "git+file:$PWD#hjem-config")

# Alternatively, use the repository's pinned Hjem:
nix run "git+file:$PWD#hjem" -- standalone build \
  --config (nix build --print-out-paths "git+file:$PWD#hjem-config")
```

Switch

```bash
hjem standalone switch \
  --config (nix build --print-out-paths "git+file:$PWD#hjem-config")

# Alternatively, use the repository's pinned Hjem:
nix run "git+file:$PWD#hjem" -- standalone switch \
  --config (nix build --print-out-paths "git+file:$PWD#hjem-config")
```

### Backups

```sh
backup-workflow.sh --destination /path/to/backups --git "$HOME"
```

The Nix package includes the inventory Makefile; no checkout or `--repo` is
needed. Inventories are generated directly in
`<destination>/<host>/_system/backup/`, without staging or copying from the checkout.
A failed inventory run can leave partial inventory updates; Git snapshots run
only after inventory generation succeeds.

`--git` replaces `--home` and selects the Git scan root (default: `$HOME`) for
both `backup-workflow.sh` and `backup-git-wip.sh`. Repository roots must be at
most two directory levels below that root. Use `--dry-run` to preview without
writing inventories or snapshots. For Git-only backups, run `backup-git-wip.sh`
from the destination directory.

Repositories without a usable remote are backed up under
`<destination>/<host>/_local/<folder-name>/<branch>/`, outside remote-host
folders such as `github.com`. Folder and branch names are encoded for safe paths.
A sole non-origin remote is still used when available. Repositories mapping to
the same destination are rejected rather than overwriting each other.

## Testing

```bash
python3 -m unittest discover -s resilio/tests -v
python3 -m unittest discover -s backup-workflow/tests -v
```

## Post Install

### Amphetamine

Set Trigger

1. Amphetamine icon on menu bar → Preferences → Triggers
1. Add Amphetamine Helper.app

### Resilio Sync

Configure Sync

### ToolHive

Install skills

```bash
skopeo --insecure-policy copy \
  "oci:$(nix build .#committing-with-commitlint-oci --print-out-paths):committing-with-commitlint" \
  "oci:$HOME/Library/Application Support/ToolHive/skills:committing-with-commitlint"
thv-patched skill install committing-with-commitlint
```

### Copilot Atuin and Figxit compatibility

The managed Atuin configuration enables output capture (including its PTY proxy
and daemon dependencies) and agent thread capture. On macOS, Hjem sets the sync
address to `http://atuin.orb.local:8888` and disables client daemon autostart;
`brew services start atuin` manages the daemon at login. On Linux, daemon
autostart is enabled and fish discovers the published container port before
initializing Atuin. Restart the daemon and open a
new shell after activation. Past agent threads can be imported separately with
`atuin threads import`.

The Copilot Atuin hook discovers clients on PATH and in standard Homebrew/Nix
locations and selects a version matching a healthy running daemon. Set
`ATUIN_BIN` to override discovery. Failures preserve their exit status and emit
BEL on stderr; audible playback depends on the host. Run
`sh copilot/test-atuin.sh` and `bash copilot/test-policy.sh` for regression tests.

Fish initializes the externally installed Figxit app only in interactive shells
when its engine exists. Its binding installer leaves `fish_clipboard_paste`
unwrapped to avoid the Figxit 0.2.5 typing-then-paste loop without modifying the
signed app. Legacy Kiro startup initialization is removed.
