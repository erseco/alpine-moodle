# Alpine Moodle

[![Docker Pulls](https://img.shields.io/docker/pulls/erseco/alpine-moodle.svg)](https://hub.docker.com/r/erseco/alpine-moodle/)
![Docker Image Size](https://img.shields.io/docker/image-size/erseco/alpine-moodle)
![nginx 1.26](https://img.shields.io/badge/nginx-1.26-brightgreen.svg)
![php 8.4](https://img.shields.io/badge/php-8.4-brightgreen.svg)
[![moodle 5.3 LTS](https://img.shields.io/badge/latest-moodle_5.3_LTS-blue.svg)](#php-versions)
![moodle](https://img.shields.io/badge/moodle-configurable-yellow)
![moosh 1.27](https://img.shields.io/badge/moosh-1.27-orange)
![License MIT](https://img.shields.io/badge/license-MIT-blue.svg)
![Build Status](https://github.com/erseco/alpine-moodle/actions/workflows/build.yml/badge.svg)

A lightweight **Moodle** Docker image built on [Alpine Linux](https://alpinelinux.org/) — PHP 8.4 FPM (8.3 for legacy Moodle tags), Nginx, multi-arch, configured entirely through environment variables.

> **Since `v5.3.0`, `latest` is Moodle 5.3 LTS on PHP 8.4** (it was Moodle 5.2 on
> PHP 8.3). Moodle 4.5 LTS and 5.0–5.2 tags keep PHP 8.3; pin `v4.5.x` to stay on
> the previous LTS. See [PHP versions](#php-versions).

> 📚 **Full documentation: <https://erseco.github.io/alpine-moodle/>**

The documentation site covers quick start, `docker-compose` recipes, reverse proxy setups (Traefik, Nginx, NPM, Apache, Caddy), every supported environment variable, persistence and upgrade workflows, and a troubleshooting section built from the most frequent support questions.

## Image tags

Every Moodle release is published as `vX.Y.Z`, the main tag, and also without the `v`. On top of
that, series tags always point at the newest release of their series, so `4.5` gets every 4.5 LTS
security release without editing your compose file:

| Tag | Image | Example |
|-----|-------|---------|
| `vX.Y.Z` | that exact release | `v5.2.4` |
| `X.Y.Z` | the same image as `vX.Y.Z` | `5.2.4` |
| `X.Y` | newest release of Moodle X.Y, moves with every patch release | `4.5` |
| `X` | newest release of Moodle X, moves to new series too (5.3 → 5.4) | `5` |
| `X.Y-php84`, `X.Y.Z-php84` | opt-in PHP 8.4 line for Moodle 5.0–5.2 | `5.2-php84` |
| `latest` | newest Moodle 5.3 LTS release | |
| `main`, `beta` | Moodle development branch | |

Beta and RC releases are also published without the `v` (`5.3.0-rc2`), but never move a series tag.
In production prefer an `X.Y` tag: an `X` tag can switch to a newer Moodle series, which upgrades
the database and cannot be rolled back.

<!-- tags:start -->
The current list of series and their tags is on [Docker Hub](https://hub.docker.com/r/erseco/alpine-moodle);
all tags are on [Docker Hub](https://hub.docker.com/r/erseco/alpine-moodle/tags) and
[GHCR](https://github.com/erseco/alpine-moodle/pkgs/container/alpine-moodle).
<!-- tags:end -->

## Quick start

### Single container (SQLite — dev/demo only)

```bash
docker run -d \
  -p 80:8080 \
  -e MOODLE_DATABASE_TYPE=sqlite3 \
  -e MOODLE_PASSWORD=ChangeMe123! \
  -v moodledata:/var/www/moodledata \
  erseco/alpine-moodle
```

Open <http://localhost> and log in with `moodleuser` / `ChangeMe123!`.

### With PostgreSQL (recommended)

```yaml
services:
  postgres:
    image: postgres:alpine
    restart: unless-stopped
    environment:
      POSTGRES_PASSWORD: moodle
      POSTGRES_USER: moodle
      POSTGRES_DB: moodle
    volumes:
      - postgres:/var/lib/postgresql

  moodle:
    image: erseco/alpine-moodle
    restart: unless-stopped
    environment:
      MOODLE_USERNAME: admin
      MOODLE_PASSWORD: ChangeMe123!
    ports:
      - "80:8080"
    volumes:
      - moodledata:/var/www/moodledata
      - moodlehtml:/var/www/html
    depends_on:
      - postgres

volumes:
  postgres:
  moodledata:
  moodlehtml:
```

```bash
docker compose up -d
```

### Upgrading Moodle (important)

`AUTO_UPDATE_MOODLE` only runs the **database** upgrade (`admin/cli/upgrade.php`). The **PHP code** is handled separately:

| Setup | How code upgrades |
|-------|-------------------|
| **With `moodlehtml` volume** (example above) | **Automatic.** Default `SYNC_MOODLE_CODE=auto` compares Moodle `$version` in the volume with the image. On mismatch it rsyncs core from `/usr/src/moodle` → `/var/www/html`, keeps `config.php`, restores optional `EXTRA_PLUGIN_PATHS`, then runs `upgrade.php`. |
| **Without `moodlehtml`** | The container *is* the code — `docker compose pull && up` is enough. Reinstall plugins via `PLUGINS` / Moosh if needed. |

**Storage driver caveat.** The image uses hardlinks between `/var/www/html` and `/usr/src/moodle`. With Docker `vfs` and no volume on `/var/www/html`, in-place edits or `chmod` on core files also change the recovery copy. A sync cannot undo those changes. Use a named `moodlehtml` volume for isolation. To recover a clean source, save any container-only changes you need and recreate the container from the original image, keeping persistent volumes intact.

```bash
# 1. Change the image tag (e.g. v5.0.1 → v5.0.2) in compose
# 2. Pull and recreate
docker compose pull
docker compose up -d
docker compose logs -f moodle
# Look for: Moodle code sync: 2025041401.00 → 2025041402.00
```

Preserve custom plugins that live only on the volume:

```yaml
environment:
  SYNC_MOODLE_CODE: auto                    # default — set "never" to freeze the volume tree
  EXTRA_PLUGIN_PATHS: "mod/attendance theme/space local/mytool"
  # Or reinstall every boot (recommended when possible):
  # PLUGINS: "mod_attendance=https://…/attendance.zip"
```

Full details: [Upgrading](https://erseco.github.io/alpine-moodle/upgrading/) · [Persistence](https://erseco.github.io/alpine-moodle/persistence/) · issue [#103](https://github.com/erseco/alpine-moodle/issues/103).

For production deployments (reverse proxy, TLS, Redis, tuning), see the [documentation site](https://erseco.github.io/alpine-moodle/).

## Running Commands as Root

In certain situations, you might need to run commands as `root` within your Moodle container, for example, to install additional packages. You can do this using the `docker compose exec` command with the `--user root` option:

```bash
docker compose exec --user root moodle sh
```

Example — install an extra Alpine package for debugging:

```bash
docker compose exec --user root moodle sh -c "apk update && apk add nano curl"
```

## PDF annotation in assignments

Ghostscript (`/usr/bin/gs`) is included for Moodle's built-in **Annotate PDF**
assignment feedback plugin (`assignfeedback_editpdf`). On every start the
container sets **Path to Ghostscript** (`pathtogs`) to `/usr/bin/gs` when it is
unset or empty, so new and existing sites need no extra step; any other saved
value is kept. The image sets `$CFG->preventexecpath`, which makes the path
read-only in **Site administration → Server → System paths**, so change it from
the CLI:

```bash
docker compose exec moodle php admin/cli/cfg.php --name=pathtogs --set=/usr/bin/gs
```

No additional daemon or Poppler package is required. Enable the assignment
feedback plugin if needed, then use Moodle's built-in Ghostscript test and try
an actual PDF submission after upgrading.

## Configuration

Define the ENV variables in `docker-compose.yml`. The full reference with notes, grouping and defaults lives at <https://erseco.github.io/alpine-moodle/environment-variables/>.

| Variable Name               | Default              | Description |
|-----------------------------|----------------------|-------------|
| `LANG`                      | `en_US.UTF-8`        | System locale. |
| `LANGUAGE`                  | `en_US:en`           | System language fallback chain. |
| `SITE_URL`                  | `http://localhost`   | Public site URL. Must match what users type in the browser. |
| `REVERSEPROXY`              | `false`              | Set to `true` only if the site is intentionally served under multiple base URLs. See the [Reverse Proxy](https://erseco.github.io/alpine-moodle/reverse-proxy/) guide. |
| `SSLPROXY`                  | `false`              | Set to `true` when a reverse proxy terminates TLS. Trusts `X-Forwarded-Proto`. |
| `REDIS_HOST`                |                      | Hostname of the Redis instance (enables Redis sessions/cache). |
| `REDIS_PASSWORD`            |                      | Redis password. |
| `REDIS_USER`                |                      | Redis 6+ ACL user. Requires `REDIS_PASSWORD`. |
| `DB_TYPE`                   | `pgsql`              | `pgsql`, `mariadb`, `mysqli`, or [`sqlite` or `sqlite3`](docs/sqlite.md). |
| `MOODLE_DATABASE_TYPE`      |                      | Optional override for `DB_TYPE`. Set to `sqlite` or `sqlite3` to enable single-container dev/demo mode. |
| `DB_HOST`                   | `postgres`           | DB container name / hostname. |
| `DB_PORT`                   | `5432`               | Postgres=5432, MySQL/MariaDB=3306. |
| `DB_NAME`                   | `moodle`             | Database name. |
| `DB_USER`                   | `moodle`             | Database user. |
| `DB_PASS`                   | `moodle`             | Database password. |
| `DB_SSL`                    |                      | `require` or `verify-full` for MariaDB, MySQL and PostgreSQL. Empty or unset preserves existing TLS settings. Ignored for SQLite. |
| `DB_SQLITE_PATH`            | `/var/www/moodledata/sqlite/moodle.sqlite` | SQLite file path when using `sqlite` or `sqlite3`. |
| `DB_FETCHBUFFERSIZE`        |                      | Set to `0` with PgBouncer in *transaction* mode. |
| `DB_DBHANDLEOPTIONS`        | `false`              | Set to `true` with PgBouncer pool modes that reject `SET` options. |
| `DB_HOST_REPLICA`           |                      | Read-only replica hostname. |
| `DB_PORT_REPLICA`           |                      | Replica port (falls back to `DB_PORT`). |
| `DB_USER_REPLICA`           |                      | Replica user (falls back to `DB_USER`). |
| `DB_PASS_REPLICA`           |                      | Replica password (falls back to `DB_PASS`). |
| `DB_PREFIX`                 | `mdl_`               | DB table prefix. Do not use numeric values. |
| `MY_CERTIFICATES`           | `none`               | Base64-encoded LDAP CA bundle. |
| `MOODLE_EMAIL`              | `user@example.com`   | Admin email. |
| `MOODLE_LANGUAGE`           | `en`                 | Installer language. |
| `MOODLE_SITENAME`           | `Dockerized_Moodle`  | Full site name shown on the front page. |
| `MOODLE_USERNAME`           | `moodleuser`         | Admin username. **Override on first boot.** |
| `MOODLE_PASSWORD`           | `PLEASE_CHANGEME`    | Admin password. **Override on first boot.** |
| `SMTP_HOST`                 | `smtp.gmail.com`     | SMTP server. Mail settings are rewritten on every start; to manage them from Moodle's admin pages set `SMTP_HOST`, `MOODLE_MAIL_NOREPLY_ADDRESS` and `MOODLE_MAIL_PREFIX` to `""` (leaving them out applies the defaults). See [environment variables](https://erseco.github.io/alpine-moodle/environment-variables/). |
| `SMTP_PORT`                 | `587`                | SMTP port. |
| `SMTP_USER`                 | `your_email@gmail.com` | SMTP username. |
| `SMTP_PASSWORD`             | `your_password`      | SMTP password. |
| `SMTP_PROTOCOL`             | `tls`                | `tls`, `ssl` or empty. |
| `MOODLE_MAIL_NOREPLY_ADDRESS` | `noreply@localhost` | No-reply address. Empty keeps the value set in the admin pages. |
| `MOODLE_MAIL_PREFIX`        | `[moodle]`           | Email subject prefix. Empty keeps the value set in the admin pages. |
| `AUTO_UPDATE_MOODLE`        | `true`               | Set to `false` to skip `admin/cli/upgrade.php` on container start. |
| `SYNC_MOODLE_CODE`          | `auto`               | Refresh Moodle PHP code from the image into a persistent `moodlehtml` volume when versions differ (`auto` / `always` / `never`). See [upgrading](https://erseco.github.io/alpine-moodle/upgrading/). |
| `EXTRA_PLUGIN_PATHS`        | *(empty)*            | Space-separated relative paths under `/var/www/html` preserved across a code sync (e.g. `mod/attendance theme/space`). |
| `DEBUG`                     | `false`              | When `true`, enables Moodle `DEVELOPER` debug level. |
| `client_max_body_size`      | `50M`                | Nginx max request body size. |
| `post_max_size`             | `50M`                | PHP `post_max_size`. |
| `upload_max_filesize`       | `50M`                | PHP `upload_max_filesize`. |
| `max_input_vars`            | `5000`               | PHP `max_input_vars`. Keep high for Moodle course imports. |
| `memory_limit`              | `256M`               | PHP `memory_limit`. Increase if Moosh plugin installs run out of memory. |
| `PRE_CONFIGURE_COMMANDS`    |                      | Shell commands run before Moodle configuration. |
| `POST_CONFIGURE_COMMANDS`   |                      | Shell commands run after Moodle configuration (great for Moosh). |
| `RUN_CRON_TASKS`            | `true`               | Set to `false` to disable the internal `runit`-managed cron loop. |

## Moodle Playground Blueprints

> ⚠️ **Experimental.** `alpine-moodle` can apply [Moodle Playground](https://github.com/ateeducacion/moodle-playground)-compatible `blueprint.json` files **after Moodle has been installed or upgraded**. This is an additional declarative provisioning layer for repeatable development, QA, CI and demo scenarios — it does not replace the environment-variable configuration. Only a documented subset of steps is implemented; unsupported steps fail clearly and unsafe steps are disabled by default.

The same `blueprint.json` can describe one Moodle scenario for two complementary **sibling** runtimes:

- **[`moodle-playground`](https://github.com/ateeducacion/moodle-playground)** — the browser/WASM runtime for ephemeral QA, demos, shareable reproductions and fast validation. No server required.
- **`alpine-moodle`** — this Docker runtime for local development, CI, plugin development, integration testing, persistence and real server-side behaviour (cron, mail, database, file system).

Author a blueprint once; run it in the browser for a quick look and in Docker when you need a real, persistent Moodle.

A new startup hook (`rootfs/docker-entrypoint-init.d/03-apply-blueprint.sh`) runs after `02-configure-moodle.sh` and calls `/usr/local/bin/moodle-blueprint apply` when a blueprint variable is set.

| Variable                                  | Description                                        | Default |
| ----------------------------------------- | -------------------------------------------------- | ------- |
| `MOODLE_BLUEPRINT`                        | Path to a blueprint JSON file inside the container | empty   |
| `MOODLE_BLUEPRINT_URL`                    | Remote URL to a blueprint JSON file                | empty   |
| `MOODLE_BLUEPRINT_BUNDLE`                 | Path to a local bundle directory or ZIP            | empty   |
| `MOODLE_BLUEPRINT_FORCE`                  | Reapply even if already applied                    | `false` |
| `MOODLE_BLUEPRINT_ON_ERROR`               | `abort` or `warn`                                  | `abort` |
| `MOODLE_BLUEPRINT_ALLOW_REMOTE_RESOURCES` | Allow URL resources                                | `true`  |
| `MOODLE_BLUEPRINT_ALLOW_UNSAFE_STEPS`     | Allow unsafe steps if implemented                  | `false` |
| `MOODLE_BLUEPRINT_MAX_RESOURCE_SIZE`      | Max remote resource size                           | `50M`   |

If several sources are set, precedence is `MOODLE_BLUEPRINT_BUNDLE` > `MOODLE_BLUEPRINT` > `MOODLE_BLUEPRINT_URL`.

Compatibility matrix:

| Step                  | Status      | Notes                            |
| --------------------- | ----------- | -------------------------------- |
| `setConfig`           | supported   | Uses Moodle CLI                  |
| `setConfigs`          | supported   | Loops over `setConfig`           |
| `setAdminAccount`     | supported   | Password not logged              |
| `installMoodlePlugin` | supported   | ZIP resources, safe extraction   |
| `installTheme`        | supported   | ZIP resources                    |
| `setTheme`            | supported   | Sets Moodle theme config         |
| `createCategory`      | supported   | Idempotent                       |
| `createCourse`        | supported   | Idempotent by shortname          |
| `createUser`          | supported   | Idempotent by username           |
| `createUsers`         | supported   | Loops over `createUser`          |
| `enrolUser`           | supported   | Manual enrolment                 |
| `installMoodle`       | no-op       | Handled by container startup     |
| `login`               | no-op       | Browser-only, not applicable     |
| `restoreCourse`       | planned     | Fails clearly until implemented  |
| `runPhpCode`          | disabled    | Unsafe                           |
| `runPhpScript`        | disabled    | Unsafe                           |
| `writeFile`           | disabled    | Unsafe by default                |
| `unzip`               | disabled    | Unsafe by default                |

Minimal example:

```yaml
services:
  moodle:
    image: erseco/alpine-moodle:latest
    ports:
      - "8080:8080"
    environment:
      MOODLE_DATABASE_TYPE: sqlite3
      MOODLE_USERNAME: admin
      MOODLE_PASSWORD: ChangeMe123!
      MOODLE_EMAIL: admin@example.com
      MOODLE_SITENAME: "Blueprint Demo"
      MOODLE_BLUEPRINT: /blueprints/demo.blueprint.json
    volumes:
      - moodledata:/var/www/moodledata
      - ./demo.blueprint.json:/blueprints/demo.blueprint.json:ro

volumes:
  moodledata:
```

```json
{
  "$schema": "https://raw.githubusercontent.com/ateeducacion/moodle-playground/main/assets/blueprints/blueprint-schema.json",
  "preferredVersions": { "php": "8.3", "moodle": "5.0" },
  "landingPage": "/course/index.php",
  "steps": [
    { "step": "setConfig", "name": "debug", "value": 32767 },
    { "step": "createCategory", "name": "Blueprint demo", "idnumber": "blueprint-demo" },
    { "step": "createCourse", "fullname": "Blueprint demo course", "shortname": "BLUEPRINT101", "category": "blueprint-demo" },
    { "step": "createUser", "username": "student1", "password": "ChangeMe123!", "email": "student1@example.com", "firstname": "Student", "lastname": "One" },
    { "step": "enrolUser", "username": "student1", "course": "BLUEPRINT101", "role": "student" }
  ]
}
```

Bundles co-locate a `blueprint.json` with its resources (directory or ZIP, `blueprint.json` at the root or one directory deep, `__MACOSX` ignored):

```text
my-moodle-blueprint/
├── blueprint.json
└── plugins/
    └── mod_example.zip
```

See the full guide, resource descriptors, security model and idempotency notes in **[docs/blueprints.md](docs/blueprints.md)** (published at <https://erseco.github.io/alpine-moodle/blueprints/>). A copy-pasteable example lives in [`docs/examples/demo.blueprint.json`](docs/examples/demo.blueprint.json).

## Key features

- Compact image (~100 MB) built on [`erseco/alpine-php-webserver`](https://github.com/erseco/alpine-php-webserver)
- PHP 8.4 FPM with `ondemand` process manager; legacy Moodle tags retain PHP 8.3 (see [runtime policy](docs/php84.md))
- PostgreSQL, MariaDB/MySQL **or** SQLite (single-container dev mode)
- Optional Redis session handler
- Supports Moodle 4.x, 5.0, 5.1+ (auto-detects `/public` layout) and `main`
- Multi-arch: `amd64`, `arm64`, `arm/v7`, `arm/v6`, `386`, `ppc64le`, `s390x`
- [Moosh CLI](https://github.com/tmuras/moosh) bundled for automation
- Pre/post configuration hooks (`PRE_CONFIGURE_COMMANDS`, `POST_CONFIGURE_COMMANDS`)
- **Version-aware Moodle code sync** (`SYNC_MOODLE_CODE=auto`) so a persistent `moodlehtml` volume upgrades when you change the image tag — no more `docker volume rm` for core updates ([#103](https://github.com/erseco/alpine-moodle/issues/103))
- Runs as the non-privileged `nobody` user
- Logs to `stdout` / `stderr` — just `docker logs -f`
- Internal cron via `runit` (configurable, or run it externally)

## PHP versions

**PHP 8.4 is the default** for Moodle **5.3 LTS and newer**, `latest` and `main`.
Moodle **4.5 LTS** and unsuffixed **5.0–5.2** tags keep **PHP 8.3**:

| Image tag | PHP |
|-----------|-----|
| `latest`, `main`, `5`, `5.3`, `v5.3.x` and newer (incl. beta/RC) | 8.4 |
| `5.0`, `5.1`, `5.2`, `v5.0.x`, `v5.1.x`, `v5.2.x` | 8.3 |
| `5.0-php84`, `5.1-php84`, `5.2-php84`, `v5.0.x-php84`, `v5.1.x-php84`, `v5.2.x-php84` (opt-in) | 8.4 |
| `4`, `4.5`, `v4.5.x` | 8.3 |

For Moodle 5.0–5.2, PHP 8.4 remains available as **opt-in** tags with a `-php84` suffix:

```bash
docker pull erseco/alpine-moodle:v5.2.1-php84
docker pull ghcr.io/erseco/alpine-moodle:v5.2.1-php84
```

> **Moodle 4.x is not available on PHP 8.4.** Moodle 4.5 LTS does not support PHP 8.4, so no `-php84` images are published for the 4.x line — keep using the default PHP 8.3 tags there.

These legacy `-php84` tags are built from the [`php84` branch](https://github.com/erseco/alpine-moodle/tree/php84) and **never overwrite** `latest`, `main`, or unsuffixed version tags.

`latest` follows the newest stable **5.3 LTS** release on PHP 8.4. Beta/RC and older-series releases never move it. Pin `v4.5.x` to remain on the previous LTS.

See [the 5.3 migration plan and reproducible tests](docs/moodle-53-migration.md).
Moodle 4.5 tags remain on PHP 8.3 throughout their security-support period.

## Registries

- Docker Hub: `erseco/alpine-moodle`
- GitHub Container Registry: `ghcr.io/erseco/alpine-moodle`

## Documentation

The full, searchable documentation lives at **<https://erseco.github.io/alpine-moodle/>**:

- [Quick Start](https://erseco.github.io/alpine-moodle/quick-start/)
- [Docker Compose examples](https://erseco.github.io/alpine-moodle/docker-compose/)
- [Reverse proxy guides](https://erseco.github.io/alpine-moodle/reverse-proxy/) (Traefik, Nginx, NPM, Apache, Caddy)
- [Environment variables reference](https://erseco.github.io/alpine-moodle/environment-variables/)
- [Persistence & volumes](https://erseco.github.io/alpine-moodle/persistence/)
- [Configuration & Moosh](https://erseco.github.io/alpine-moodle/configuration/)
- [SQLite single-container mode](https://erseco.github.io/alpine-moodle/sqlite/)
- [Upgrading](https://erseco.github.io/alpine-moodle/upgrading/)
- [Troubleshooting](https://erseco.github.io/alpine-moodle/troubleshooting/)
- [FAQ](https://erseco.github.io/alpine-moodle/faq/)

## Contributing

Issues and pull requests are welcome: <https://github.com/erseco/alpine-moodle/issues>.

Documentation sources live under [`docs/`](docs/) and are built with [Zensical](https://zensical.org/) via the `docs.yml` GitHub Actions workflow.

## License

[MIT](LICENSE)
