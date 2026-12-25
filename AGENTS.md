# AGENTS.md

Guidance for AI coding agents working on this repository.

## Purpose

`dcache_aio.sh` sets up a dCache all-in-one test server: PostgreSQL, dCache,
firewall rules, a host certificate, WebDAV and frontend doors (https), a test
user, and optionally a fake tape backend (`--hsmbase`).

It is meant for test systems only. Never for production.

## Repository layout

- `dcache_aio.sh`: the entire setup script.
- `README.md`: user documentation.

## Target platform

- EL9 and EL10 (AlmaLinux 9.6 and 10 are tested), Debian 12 and 13, Ubuntu 24.04
  and 26.04, Linux Mint 22 and 27, and Raspberry Pi OS 64-bit based on Debian 12
  or 13. The table in `README.md`
  shows what has been tested.
- x86_64 and aarch64 (64-bit ARM). Minimum 2 CPUs and 2 GB memory.
- Don't hard-code an architecture: use `$arch` (from `uname -m`) or `$deb_arch`,
  or let the package manager choose.
- What differs per platform (package names, PostgreSQL paths and service) is
  set in one `case "$os_family"` block; steps that differ are functions like
  `install_postgresql_el` and `install_postgresql_deb`. Add new differences
  there, for both families.
- The script runs as root and changes system files (`/etc/dcache`,
  `/etc/grid-security`, PostgreSQL config, firewall, locale).

## Safety

- **Never run `dcache_aio.sh` yourself**: not on the development machine and
  not on any shared host. It installs packages and overwrites system config.
- Testing happens in a fresh, disposable VM. That is the tester's job (see
  Workflow below).

## Code style

- Bash. Keep `shellcheck` clean; if a finding must be suppressed, add a
  `# shellcheck disable=...` with a short reason.
- Quote variables.
- Use `log` for user-facing progress output.
- Define functions as `function name {`, matching the existing code.
- Keep the script a single self-contained file.
- Don't add binaries or dependencies outside the repositories of the
  distribution (and EPEL) for the script itself. For example, the download pages
  of dcache.org are read with the HTML parser of Python, in `html_links`.
  An external repository is only acceptable if it has a good reputation and there
  is no alternative, like PGDG for PostgreSQL 19 and Adoptium for Java 21 on
  Debian 12. Check its signing key (see `add_adoptium_repo`).

## Behaviour to preserve

- An existing installation (config, pools, databases, Zookeeper data, fake tape
  files) is set aside, never deleted. Use `backup_file` and `backup_databases`:
  they give all backups of one run the same suffix (`_old_<date>_<time>`).
- Before that, list everything that will be set aside and ask for confirmation.
- An existing `/etc/grid-security/hostcert.pem` and `hostkey.pem` are reused,
  except a self-signed one without a SAN from an earlier version of this script
  (`is_old_own_host_cert`). A new one is signed by a throwaway CA whose private
  key is deleted; the system trusts that CA (`make_host_cert`).
- The SSH host key of the admin interface is reused from the previous installation.
- Interactive mode: missing `--datadir` or `--passwd` are prompted for, the
  password is not echoed, and the user is asked whether they want a fake tape
  backend.
- dCacheView works both through `localhost` and through an external host name, and
  Ada works on the server itself. This depends on two WebDAV door settings that
  belong together: `webdav.loginbroker.address = localhost` (for Ada) and
  `webdav.loginbroker.tags` without `dcache-view` (so that dCacheView ignores
  that address). Don't change one without the other.
- `--hsmbase` is optional and must differ from the data directory.
- `--datadir` and `--hsmbase` must be absolute paths, and may not be system
  directories (`is_system_dir`).
  A fake tape directory with files is only set aside if it is owned by user
  `dcache`, as an earlier run leaves it.
- Missing directories: offer to create them rather than failing.

## Goal: idempotency

Running the script again on an already configured system must succeed, and
result in a clean, working installation. The previous installation is kept as a
backup. Steps that don't involve dCache data or config (packages, firewall,
locale, PostgreSQL itself) must be idempotent.

- New code must be idempotent (check before creating users, databases,
  firewall rules, config lines, etc.; see `user_exists` and `db_exists`).
- Do not make existing steps less idempotent.
- Improving idempotency of existing steps is welcome, in separate commits.

## Keep documentation in sync

When adding options or changing behaviour, update all of:

- `show_help` in the script,
- the header comment at the top of the script,
- `README.md`.

## Checks before committing

```sh
bash -n dcache_aio.sh
shellcheck dcache_aio.sh
```

GitHub Actions runs the same checks on every pull request
(`.github/workflows/checks.yml`), with a fixed ShellCheck version, also on
`.github/ci/*.sh`. If you upgrade that version, fix or suppress any new
findings in the same change.

`.github/workflows/install-test.yml` runs `dcache_aio.sh` without questions in
fresh AlmaLinux 9 and 10, Debian 12 and 13, and Ubuntu 24.04 and 26.04 VMs on the GitHub runner,
and then runs `.github/ci/test-installation.sh`. The job also fails if the integration
tests of Ada, which `dcache_aio.sh` runs itself, didn't pass. If dcache.org isn't reachable
from the runner, the job is skipped with a warning. That is the only place where
the script runs automatically; the rule above still applies to agents. Not every feature needs
a test right away: when you add one, ask the developer whether to add a test for
it to `test-installation.sh`.

## Workflow

- Agents must **never commit or push to the upstream repository**. Work only
  on a feature branch in a fork.
- Small, focused commits. Commit messages in English, imperative mood, one
  short descriptive summary line (e.g. "Offer to create DATADIR if it
  doesn't exist").
- The developer opens the pull request from the fork to upstream `main`.
- The tester tests the PR in a fresh VM before it is merged.
