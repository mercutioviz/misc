# CLAUDE.md

## What this repo is

A junk drawer: miscellaneous scripts, config files, and snippets that don't
warrant their own repos. There is no build, no test suite, no package manager,
and no application to run. Items are independent of each other — assume nothing
here imports anything else here.

Expect new, unrelated items to be added often. Keeping things easy to find
matters more than keeping things DRY.

## Layout

Organize by platform, then by kind:

```
<platform>/<kind>/<item>
```

Currently:

- `linux/scripts/` — standalone executable scripts (`create_swap.sh`, `nuke_docker.sh`, `firing_range.sh`, `setup_new_host.sh`)
- `linux/functions/` — shell functions meant to be sourced from `.bashrc`/`.zshrc`, not executed (`winclip.sh`)
- `linux/tmux/` — tmux configs and session-builder scripts
- `linux/zsh/` — zsh dotfiles installed onto new hosts (`zshrc` template, `mc-aliases.zsh`)
- `linux/cloud/` — cloud provider tooling (`install_cloud_clis.sh`)

When adding something that fits an existing directory, put it there. When it
doesn't, create a new `<platform>/<kind>/` directory rather than dropping files
at the repo root. Other platform directories (e.g. `windows/`, `macos/`) are
expected over time.

## Conventions for new items

Every file should be self-documenting, since there is no central index:

- Start scripts with a shebang (`#!/usr/bin/env bash` preferred over `#!/bin/bash`)
  followed by a comment block: what it does, what it was tested on, and how to
  run it (especially if it needs `sudo`).
- Use `set -euo pipefail` in new bash scripts.
- If a script requires root, check for it up front and exit with a clear message
  rather than failing partway through.
- Put tunables (sizes, paths, hostnames) in named variables near the top of the
  file instead of inline.
- Sourced functions (`linux/functions/`) get a `usage()` heredoc and a
  `-h/--help` flag; they must not call `exit`, since that would kill the user's
  shell.

## Things to be careful about

Several scripts here are destructive or environment-altering by design —
`nuke_docker.sh` wipes all Docker state, `create_swap.sh` edits `/etc/fstab`,
and the `tmux-windows-*.sh` scripts kill and recreate named tmux sessions. When
editing these, preserve the existing guard rails (root checks, "already exists"
checks, `2>/dev/null` on kill-session). Do not run them against this machine to
test a change unless asked to.

`setup_new_host.sh` is the broadest of these: it replaces dotfiles, changes the
login shell, and adds the user to the `docker` and `wireshark` groups. It is
meant for a freshly deployed instance, not for a host you have already set up.
Test changes to it with `--dry-run`, which narrates every action and makes no
changes (the one exception being `apt-get update`).

`linux/scripts/firing_range.sh` intentionally deploys known-vulnerable web apps
for local security testing. It is a lab tool, not something broken that needs
fixing.

## Hardcoded personal values

Some files contain the user's own hostnames and infrastructure details (for
example the target list in `tmux-windows-bastion.sh`). Leave these in place;
they are the point of the script. Don't generalize them into config files or
share them outside the repo.

## Licensing

The repo is Unlicense / public domain. New files don't need license headers.
