# Requires erseco/alpine-php-webserver 3.23.x or later with
# https://github.com/erseco/alpine-php-webserver/pull/89 (PHP iconv linked to
# modern GNU libiconv). That enables //TRANSLIT//IGNORE on Alpine/musl and
# replaces the previous LD_PRELOAD + gnu-libiconv 1.15-r3 workaround for
# https://github.com/erseco/alpine-moodle/issues/26.
# Release CI selects 3.25-php83 (PHP 8.3) for Moodle 4.5–5.2 and 3.25-php84
# (PHP 8.4) for 5.3 and later, both on Alpine 3.25.
ARG PHP_WEBSERVER_VERSION=3.25-php84

# MySQL SQLite Bridge, for DB_TYPE=sqlite. Each build has the latest 0.4: Docker keeps this
# stage until the list of versions of Packagist changes. It is only PHP, so it is installed
# once, on the machine that builds, for every platform.
FROM --platform=$BUILDPLATFORM composer:2 AS mysql-sqlite-bridge
WORKDIR /app
ADD https://repo.packagist.org/p2/erseco/mysql-sqlite-bridge.json /tmp/versions.json
RUN composer require --no-interaction --no-progress --ignore-platform-reqs "erseco/mysql-sqlite-bridge:^0.4"

FROM ghcr.io/erseco/alpine-php-webserver:${PHP_WEBSERVER_VERSION}

LABEL maintainer="Ernesto Serrano <info@ernesto.es>"

USER root
# Composer comes from the official image: on the 3.25-php83 base, Alpine's
# composer package depends on php85 and would repoint /usr/bin/php.
COPY --from=composer:2 /usr/bin/composer /usr/bin/composer
ARG PHP_VERSION=84
RUN case "$PHP_VERSION" in 83|84) ;; *) echo 'Unsupported PHP runtime' >&2; exit 1 ;; esac \
    && apk add --no-cache patch rsync ghostscript php${PHP_VERSION}-posix php${PHP_VERSION}-xmlwriter php${PHP_VERSION}-pecl-redis \
    php${PHP_VERSION}-ldap php${PHP_VERSION}-pecl-igbinary php${PHP_VERSION}-exif php${PHP_VERSION}-sqlite3 php${PHP_VERSION}-pdo_sqlite \
    # php83-zip provides ZipArchive, used by the Moodle blueprint runner for
    # safe bundle/plugin extraction.
    php${PHP_VERSION}-zip \
    && test "$(php -r 'echo PHP_MAJOR_VERSION, PHP_MINOR_VERSION;')" = "$PHP_VERSION" \
    # Remove alpine cache
    && rm -rf /var/cache/apk/* \
    # Immutable Moodle source tree used by 010-sync-moodle-code.sh to refresh
    # /var/www/html when a named volume holds an older release (#103).
    && mkdir -p /usr/src/moodle \
    && chown nobody:nobody /usr/src/moodle

USER nobody

# Moodle version configuration
ARG MOODLE_VERSION=main
RUN case "$MOODLE_VERSION:$PHP_VERSION" in v4.*:84) echo 'Moodle 4.x does not support PHP 8.4' >&2; exit 1 ;; esac
# Exact moodle/moodle commit for the download below. CI (build.yml) resolves
# it from MOODLE_VERSION with git ls-remote, so the download layer's cache key
# changes whenever upstream moves — without it, BuildKit reused a months-old
# cached "main" snapshot in every :main/:beta image (#161). Optional for local
# builds: when empty, the ref name is downloaded directly.
ARG MOODLE_COMMIT=

# Set default environment variables
ENV LANG=en_US.UTF-8 \
    LANGUAGE=en_US:en \
    SITE_URL=http://localhost \
    DB_TYPE=pgsql \
    MOODLE_DATABASE_TYPE= \
    DB_HOST=postgres \
    DB_PORT=5432 \
    DB_NAME=moodle \
    DB_USER=moodle \
    DB_PASS=moodle \
    DB_SSL= \
    DB_PREFIX=mdl_ \
    DB_SQLITE_PATH=/var/www/moodledata/sqlite/moodle.sqlite \
    DB_DBHANDLEOPTIONS=false \
    REDIS_HOST= \
    REDIS_PASSWORD= \
    REDIS_USER= \
    REVERSEPROXY=false \
    SSLPROXY=false \
    MY_CERTIFICATES=none \
    MOODLE_EMAIL=user@example.com \
    MOODLE_LANGUAGE=en \
    MOODLE_SITENAME=Dockerized_Moodle \
    MOODLE_USERNAME=moodleuser \
    MOODLE_PASSWORD=PLEASE_CHANGEME \
    SMTP_HOST=smtp.gmail.com \
    SMTP_PORT=587 \
    SMTP_USER=your_email@gmail.com \
    SMTP_PASSWORD=your_password \
    SMTP_PROTOCOL=tls \
    MOODLE_MAIL_NOREPLY_ADDRESS=noreply@localhost \
    MOODLE_MAIL_PREFIX=[moodle] \
    AUTO_UPDATE_MOODLE=true \
    # auto: rsync /usr/src/moodle → /var/www/html when the volume's Moodle
    # $version differs from the image (or the tree is empty). always/never
    # override. See docs/upgrading.md and #103.
    SYNC_MOODLE_CODE=auto \
    # true: the code sync keeps third-party plugins (any directory with a
    # version.php that the image tree does not ship) instead of deleting
    # them, matching Moodle's own upgrade procedure. See #161.
    SYNC_PRESERVE_PLUGINS=true \
    EXTRA_PLUGIN_PATHS= \
    DEBUG=false \
    client_max_body_size=50M \
    post_max_size=50M \
    upload_max_filesize=50M \
    max_input_vars=5000 \
    memory_limit=256M

# To use a specific Moodle version, set MOODLE_VERSION to git release tag.
# You can find the list of available tags at:
# https://api.github.com/repos/moodle/moodle/tags
#
# Example:
# MOODLE_VERSION=v4.5.3
#
# MOODLE_COMMIT (optional) pins the exact commit to download; when set it
# takes precedence over MOODLE_VERSION for the URL.
#
# Download and extract Moodle into the source tree, patch it and
# seed the runtime document root. Runtime upgrades of a persistent moodlehtml
# volume are handled by rootfs/docker-entrypoint-init.d/010-sync-moodle-code.sh.
#
# Experimental SQLite support (MDL-88218): selecting the right
# ateeducacion/moodle patch per branch (PR #1 main, #5 5.2, #2 5.1, #3 5.0,
# #4 4.5), tolerating cosmetic hunk rejects, verifying the SQLite driver is
# present, and declaring the sqlite VENDOR in the installed version's
# environment.xml block all live in scripts/apply-sqlite-support.sh (see its
# header for the full rationale). Versions without a patch keep SQLite disabled.
#
# Download, patch and seed MUST stay in this single RUN: /var/www/html is
# seeded with hardlinks (cp -al), and a layer tarball only stores the file
# data once when both names are created in the same layer. That halves the
# Moodle download (~85 MB compressed). Split across RUNs, the second layer
# would carry a full copy again. Runtime isolation depends on storage.
# Tested overlayfs and named volumes isolated writes. On vfs without an
# html volume, in-place writes also modify the source (see README).
# Runs as nobody so both trees stay nobody-owned.
COPY --chown=nobody scripts/apply-sqlite-support.sh /tmp/apply-sqlite-support.sh
# For DB_TYPE=sqlite. It is in the source tree too, or the code sync would delete it.
COPY --chown=nobody rootfs/usr/local/lib/alpine-moodle/mysqli_sqlite_moodle_database.php /tmp/
RUN if [ -n "$MOODLE_COMMIT" ]; then \
      MOODLE_URL="https://github.com/moodle/moodle/archive/${MOODLE_COMMIT}.tar.gz"; \
    elif [ "$MOODLE_VERSION" = "main" ]; then \
      MOODLE_URL="https://github.com/moodle/moodle/archive/refs/heads/main.tar.gz"; \
    else \
      MOODLE_URL="https://github.com/moodle/moodle/archive/refs/tags/${MOODLE_VERSION}.tar.gz"; \
    fi && \
    echo "Downloading Moodle ${MOODLE_VERSION}${MOODLE_COMMIT:+ (commit ${MOODLE_COMMIT})} from: $MOODLE_URL" && \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 "$MOODLE_URL" -o /tmp/moodle.tar.gz && \
    tar xzf /tmp/moodle.tar.gz --strip-components=1 -C /usr/src/moodle && \
    rm -f /tmp/moodle.tar.gz \
    && MOODLE_DIR=/usr/src/moodle sh /tmp/apply-sqlite-support.sh "$MOODLE_VERSION" \
    && rm -f /tmp/apply-sqlite-support.sh \
    && mv /tmp/mysqli_sqlite_moodle_database.php \
         "$(dirname "$(find /usr/src/moodle -path '*/lib/dml/mysqli_native_moodle_database.php')")/" \
    && cp -al /usr/src/moodle/. /var/www/html/ \
    # Release stamp used by the sync script. Moodle <5.1 keeps version.php at
    # the tree root; 5.1+ moved it under public/. Written after the hardlink
    # seed and copied (not linked): the stamp is rewritten in place at runtime.
    && VERSION_PHP=/usr/src/moodle/version.php \
    && if [ ! -f "$VERSION_PHP" ]; then VERSION_PHP=/usr/src/moodle/public/version.php; fi \
    && sed -n 's/^[[:space:]]*\$version[[:space:]]*=[[:space:]]*\([0-9][0-9.]*\).*/\1/p' \
         "$VERSION_PHP" | head -n 1 \
         > /var/www/html/.alpine-moodle-release \
    && cp /var/www/html/.alpine-moodle-release /usr/src/moodle/.alpine-moodle-release

USER root
COPY --from=mysql-sqlite-bridge /app/vendor/erseco/mysql-sqlite-bridge /opt/mysql-sqlite-bridge
COPY --chown=nobody rootfs/ /

USER nobody

ENV MOOSH_URL=https://github.com/tmuras/moosh/archive/master.tar.gz
RUN curl -L "$MOOSH_URL" | tar xz --strip-components=1 -C /opt/moosh/

RUN composer install --no-interaction --no-cache --working-dir=/opt/moosh
