#!/bin/sh
#
# Moodle configuration script
#
set -eo pipefail

case "${DB_SSL:-}" in
    ''|require|verify-full) ;;
    *)
        echo "ERROR: DB_SSL must be require, verify-full, or empty." >&2
        exit 1
        ;;
esac

# Fail fast on invalid Redis auth configuration.
if [ -n "${REDIS_USER:-}" ] && [ -z "${REDIS_PASSWORD:-}" ]; then
    echo "ERROR: REDIS_USER requires REDIS_PASSWORD." >&2
    exit 1
fi

if [ -z "${REDIS_HOST:-}" ] && { [ -n "${REDIS_PASSWORD:-}" ] || [ -n "${REDIS_USER:-}" ]; }; then
    echo "WARNING: REDIS_PASSWORD/REDIS_USER set but REDIS_HOST is empty; Redis auth will be ignored." >&2
fi

# Path to the config.php file
config_file="/var/www/html/config.php"

# Image-resident helper CLI scripts. They live OUTSIDE /var/www/html on
# purpose: the html tree is usually a volume, and the code sync
# (010-sync-moodle-code.sh) mirrors the pristine Moodle source over it, so
# anything the image drops inside the tree would be deleted on the next sync
# (#161). Do not move these back into the Moodle tree.
alpine_moodle_cli="/usr/local/lib/alpine-moodle/cli"

# Allow MOODLE_DATABASE_TYPE to override the legacy DB_TYPE variable.
if [ -n "${MOODLE_DATABASE_TYPE:-}" ]; then
    echo "Using MOODLE_DATABASE_TYPE=${MOODLE_DATABASE_TYPE} (DB_TYPE=${DB_TYPE})."
    DB_TYPE="$MOODLE_DATABASE_TYPE"
fi

# Two ways to keep the data in a SQLite file:
#   sqlite   Moodle's own MySQL driver, on https://github.com/erseco/mysql-sqlite-bridge
#   sqlite3  the driver of the MDL-88218 patches (scripts/apply-sqlite-support.sh)
is_sqlite() {
    case "$DB_TYPE" in sqlite|sqlite3) return 0 ;; esac
    return 1
}

# Since Moodle 5.1, all web-accessible files are located inside the /public directory.
# MOODLE_PUBLIC_DIR is set to true if that directory exists, otherwise it is false (for older versions).
MOODLE_PUBLIC_DIR=false

# Set to true once nginx really routes unmatched URLs to public/r.php; only then
# may $CFG->routerconfigured be declared (see the public/ detection below).
MOODLE_ROUTER_CONFIGURED=false

# Function to update or add a configuration value
update_or_add_config_value() {
    local key="$1"  # The configuration key (e.g., $CFG->wwwroot)
    local value="$2"  # The new value for the configuration key

    if [ -z "$value" ]; then
        # If value is empty, remove the line with the key if it exists
        sed -i "/$key/d" "$config_file"
        return
    fi

    case "$value" in
        true|false|\[*)
            quote=''
            ;;
        *)
            quote="'"
            ;;
    esac

    if grep -q "$key" "$config_file"; then
        # If the key exists, replace its value
        sed -i "s|\($key\s*=\s*\)[^;]*;|\1$quote$value$quote;|g" "$config_file"

    else
        # If the key does not exist, add it before "require_once"
        sed -i "/require_once/i $key\t= $quote$value$quote;" "$config_file"

    fi
}

# Function to check the availability of a database
check_db_availability() {
    local db_host="$1"
    local db_port="$2"

    echo "Waiting for $db_host:$db_port to be ready..."
    while ! nc -w 1 "$db_host" "$db_port" > /dev/null 2>&1; do
        # Show some progress
        echo -n '.'
        sleep 1
    done
    echo -e "\n\nGreat, $db_host is ready!"
}

# A file made by one of the drivers is of no use to the other: the tables are there,
# but not what each driver writes about them. Fails if $1 is not for DB_TYPE.
check_sqlite_file() {
    [ -s "$1" ] || return 0
    local status=0
    php -r '
        $tables = (new PDO("sqlite:" . $argv[1]))->query("SELECT name FROM sqlite_master WHERE type = \"table\"")->fetchAll(PDO::FETCH_COLUMN);
        $type = preg_grep("/^_wp_sqlite_/", $tables) ? "sqlite" : "sqlite3";
        exit($tables && $type !== $argv[2] ? 3 : 0);
    ' "$1" "$DB_TYPE" || status=$?
    [ "$status" -ne 0 ] || return 0
    if [ "$status" -eq 3 ]; then
        echo "ERROR: $1 was made with the other SQLite driver, and there is no conversion. Its data has not been changed." >&2
        echo "       Use DB_TYPE=sqlite for sites made with sqlite, and DB_TYPE=sqlite3 for sites made with sqlite3, or another DB_SQLITE_PATH for a new site." >&2
    else
        echo "ERROR: could not read $1 as a SQLite database." >&2
    fi
    return 1
}

# The image has the driver in Moodle's lib/dml, but a volume may keep an older tree
install_sqlite_driver() {
    local dml
    for dml in /var/www/html/public/lib/dml /var/www/html/lib/dml; do
        if [ -f "$dml/mysqli_native_moodle_database.php" ]; then
            cp /usr/local/lib/alpine-moodle/mysqli_sqlite_moodle_database.php "$dml/"
            return
        fi
    done
    echo "ERROR: Moodle's MySQL driver is not in its lib/dml." >&2
    return 1
}

configure_database_mode() {
    case "$DB_TYPE" in
        mysqli|mariadb|pgsql)
            ;;
        sqlite|sqlite3)
            echo "WARNING: SQLite mode is for development/demo/testing only and is not supported for production use."

            DB_SQLITE_PATH="${DB_SQLITE_PATH:-/var/www/moodledata/sqlite/moodle.sqlite}"

            case "$DB_SQLITE_PATH" in
                /var/www/moodledata/*)
                    ;;
                *)
                    echo "ERROR: DB_SQLITE_PATH must stay inside /var/www/moodledata for safety." >&2
                    exit 1
                    ;;
            esac

            sqlite_dir="$(dirname "$DB_SQLITE_PATH")"
            mkdir -p "$sqlite_dir" || {
                echo "ERROR: Unable to create SQLite directory '$sqlite_dir'." >&2
                exit 1
            }
            sqlite_dir="$(readlink -f "$sqlite_dir")"
            case "$sqlite_dir" in
                /var/www/moodledata|/var/www/moodledata/*)
                    ;;
                *)
                    echo "ERROR: DB_SQLITE_PATH must resolve inside /var/www/moodledata." >&2
                    exit 1
                    ;;
            esac

            # Moodle's CLI/config stores the SQLite file path in the dbname setting.
            DB_SQLITE_PATH="$sqlite_dir/$(basename "$DB_SQLITE_PATH")"
            DB_NAME="$DB_SQLITE_PATH"
            DB_HOST=''
            DB_PORT=''
            DB_USER=''
            DB_PASS=''
            DB_HOST_REPLICA=''
            DB_PORT_REPLICA=''
            DB_USER_REPLICA=''
            DB_PASS_REPLICA=''
            DB_FETCHBUFFERSIZE=''
            DB_DBHANDLEOPTIONS=false

            chmod 700 "$sqlite_dir"
            if [ ! -e "$DB_NAME" ]; then
                touch "$DB_NAME"
            fi
            chmod 600 "$DB_NAME"

            check_sqlite_file "$DB_NAME" || exit 1
            [ "$DB_TYPE" = sqlite3 ] || install_sqlite_driver || exit 1

            echo "Using SQLite database file at $DB_NAME"
            ;;
        *)
            echo "ERROR: Unsupported database type '$DB_TYPE'. Supported values: mysqli, mariadb, pgsql, sqlite, sqlite3." >&2
            exit 1
            ;;
    esac
}

# Function to generate config.php file
generate_config_file() {
    echo "Generating config.php file..."

    # Moodle's install.php does not recognise SQLite as a valid --dbtype,
    # so we write config.php by hand when using SQLite and then let
    # install_database.php create the schema afterwards.
    if is_sqlite; then
        cat > "$config_file" <<CFGEOF
<?php  // Moodle configuration file

unset(\$CFG);
global \$CFG;
\$CFG = new stdClass();

\$CFG->dbtype    = '$([ "$DB_TYPE" = sqlite ] && echo mysqli || echo sqlite3)';
\$CFG->dblibrary = '$([ "$DB_TYPE" = sqlite ] && echo sqlite || echo pdo)';
\$CFG->dbhost    = '';
\$CFG->dbname    = '$DB_NAME';
\$CFG->dbuser    = '';
\$CFG->dbpass    = '';
\$CFG->prefix    = '$DB_PREFIX';
\$CFG->dboptions = array (
  'dbpersist' => 0,
  'dbport' => '',
  'dbsocket' => '',
  'file' => '$DB_NAME',
);

\$CFG->wwwroot   = '$SITE_URL';
\$CFG->dataroot  = '/var/www/moodledata/';
\$CFG->admin     = 'admin';

\$CFG->directorypermissions = 02777;

require_once(__DIR__ . '/lib/setup.php');

// There is no php closing tag in this file,
// it is intentional because it prevents trailing whitespace problems!
CFGEOF
        echo "config.php generated for SQLite."
        return
    fi

    # install.php --skip-database still connects without TLS options.
    if [ -n "${DB_SSL:-}" ]; then
        DB_TYPE="$DB_TYPE" php "$alpine_moodle_cli/configure_db_tls.php" generate "$config_file"
        return
    fi

    set -- \
        --lang=$MOODLE_LANGUAGE \
        --wwwroot=$SITE_URL \
        --dataroot=/var/www/moodledata/ \
        --dbtype=$DB_TYPE \
        --dbname=$DB_NAME \
        --prefix=$DB_PREFIX \
        --dbhost=$DB_HOST \
        --dbuser=$DB_USER \
        --dbpass=$DB_PASS \
        --dbport=$DB_PORT \
        --fullname=$MOODLE_SITENAME \
        --shortname=moodle \
        --adminuser=$MOODLE_USERNAME \
        --adminpass=$MOODLE_PASSWORD \
        --adminemail=$MOODLE_EMAIL \
        --non-interactive \
        --agree-license \
        --skip-database \
        --allow-unstable

    ENV_VAR='var' php -d max_input_vars=10000 /var/www/html/admin/cli/install.php "$@"
}

# Function to install the database
install_database() {
    echo "Installing database..."
    php -d max_input_vars=10000 /var/www/html/admin/cli/install_database.php \
        --lang=$MOODLE_LANGUAGE \
        --adminuser=$MOODLE_USERNAME \
        --adminpass=$MOODLE_PASSWORD \
        --adminemail=$MOODLE_EMAIL \
        --fullname=$MOODLE_SITENAME \
        --shortname=moodle \
        --agree-license
}

# Function to set extra database settings
set_extra_db_settings() {
    if [ -n "$DB_FETCHBUFFERSIZE" ]; then
        update_or_add_config_value "\$CFG->dboptions['fetchbuffersize']" "$DB_FETCHBUFFERSIZE"
    fi
    if [ "$DB_DBHANDLEOPTIONS" = 'true' ]; then
        update_or_add_config_value "\$CFG->dboptions['dbhandlesoptions']" 'true'
    fi
    if [ -n "$DB_HOST_REPLICA" ]; then
        if [ -n "$DB_USER_REPLICA" ] && [ -n "$DB_PASS_REPLICA" ] && [ -n "$DB_PORT_REPLICA" ]; then
            update_or_add_config_value "\$CFG->dboptions['readonly']" "[ 'instance' => [ 'dbhost' => '$DB_HOST_REPLICA', 'dbport' => '$DB_PORT_REPLICA', 'dbuser' => '$DB_USER_REPLICA', 'dbpass' => '$DB_PASS_REPLICA' ] ]"
        else
            update_or_add_config_value "\$CFG->dboptions['readonly']" "[ 'instance' => [ '$DB_HOST_REPLICA' ] ]"
        fi
    fi
}

set_tls_settings() {
    if ! is_sqlite && [ -n "${DB_SSL:-}" ]; then
        php "$alpine_moodle_cli/configure_db_tls.php" apply "$config_file" "$DB_SSL"
    fi
}

# Function to upgrade config.php
upgrade_config_file() {
    echo "Upgrading config.php..."
    update_or_add_config_value "\$CFG->wwwroot" "$SITE_URL"
    case "$DB_TYPE" in
        sqlite)
            update_or_add_config_value "\$CFG->dbtype" "mysqli"
            update_or_add_config_value "\$CFG->dblibrary" "sqlite"
            ;;
        sqlite3)
            update_or_add_config_value "\$CFG->dbtype" "sqlite3"
            update_or_add_config_value "\$CFG->dblibrary" "pdo"
            ;;
        *)
            update_or_add_config_value "\$CFG->dbtype" "$DB_TYPE"
            update_or_add_config_value "\$CFG->dblibrary" "native"
            ;;
    esac
    # For SQLite the host/user/pass/port are empty and must stay as empty
    # strings in config.php.  update_or_add_config_value removes lines
    # whose value is empty, so we skip them for SQLite to keep the
    # entries written during initial config.php generation.
    if ! is_sqlite; then
        update_or_add_config_value "\$CFG->dbhost" "$DB_HOST"
        update_or_add_config_value "\$CFG->dbuser" "$DB_USER"
        update_or_add_config_value "\$CFG->dbpass" "$DB_PASS"
        update_or_add_config_value "\$CFG->dbport" "$DB_PORT"
    fi
    update_or_add_config_value "\$CFG->dbname" "$DB_NAME"
    # The sqlite3 driver takes the path from here, and dbname only when it is missing.
    if is_sqlite; then
        sed -i "s|'file' *=> *'[^']*'|'file' => '$DB_NAME'|" "$config_file"
    fi
    update_or_add_config_value "\$CFG->prefix" "$DB_PREFIX"
    update_or_add_config_value "\$CFG->reverseproxy" "$REVERSEPROXY"
    update_or_add_config_value "\$CFG->sslproxy" "$SSLPROXY"
    update_or_add_config_value "\$CFG->preventexecpath" "true"

    # Only claim the router is configured when nginx actually forwards unmatched
    # URLs to r.php, otherwise the check would be silenced without being fixed.
    if [ "$MOODLE_ROUTER_CONFIGURED" = "true" ]; then
        update_or_add_config_value "\$CFG->routerconfigured" "true"
    fi

    # TODO: WIP for moodle 5.1dev
    update_or_add_config_value "\$CFG->enableanalytics" "false"

    # Check if REDIS_HOST is set and not empty
    if [ -n "$REDIS_HOST" ]; then
        update_or_add_config_value "\$CFG->session_handler_class" '\\core\\session\\redis'
        update_or_add_config_value "\$CFG->session_redis_host" "$REDIS_HOST"
        update_or_add_config_value "\$CFG->session_redis_serializer_use_igbinary" "true"

        if [ -n "${REDIS_PASSWORD:-}" ]; then
            if [ -n "${REDIS_USER:-}" ]; then
                update_or_add_config_value "\$CFG->session_redis_auth" "['$REDIS_USER', '$REDIS_PASSWORD']"
            else
                update_or_add_config_value "\$CFG->session_redis_auth" "$REDIS_PASSWORD"
            fi
        else
            update_or_add_config_value "\$CFG->session_redis_auth" ""
        fi
    else
        # If REDIS_HOST is not set, remove the configuration lines
        update_or_add_config_value "\$CFG->session_handler_class" ""
        update_or_add_config_value "\$CFG->session_redis_host" ""
        update_or_add_config_value "\$CFG->session_redis_serializer_use_igbinary" ""
        update_or_add_config_value "\$CFG->session_redis_auth" ""
    fi

}

# Function to configure Moodle settings via CLI
configure_moodle_settings() {
    echo "Configuring settings..."
    php -d max_input_vars=10000 /var/www/html/admin/cli/cfg.php --name=pathtophp --set=/usr/bin/php
    php -d max_input_vars=10000 /var/www/html/admin/cli/cfg.php --name=pathtodu --set=/usr/bin/du
    # Ghostscript for the Annotate PDF feedback plugin. preventexecpath locks
    # the path in the admin pages, so fill it in when it is unset or empty
    # (cfg.php exits 3 for unset) and keep any other value.
    if [ -z "$(php /var/www/html/admin/cli/cfg.php --name=pathtogs 2>/dev/null)" ]; then
        php -d max_input_vars=10000 /var/www/html/admin/cli/cfg.php --name=pathtogs --set=/usr/bin/gs
    fi
    php -d max_input_vars=10000 /var/www/html/admin/cli/cfg.php --name=enableblogs --set=0
    # Empty mail variables leave the values saved in the admin pages alone
    # (#194). With SMTP_HOST set, empty user/password/protocol are valid
    # (no auth, no TLS) and are written as given.
    if [ -n "${SMTP_HOST:-}" ]; then
        php -d max_input_vars=10000 /var/www/html/admin/cli/cfg.php --name=smtphosts --set="$SMTP_HOST${SMTP_PORT:+:$SMTP_PORT}"
        php -d max_input_vars=10000 /var/www/html/admin/cli/cfg.php --name=smtpuser --set="${SMTP_USER:-}"
        php -d max_input_vars=10000 /var/www/html/admin/cli/cfg.php --name=smtppass --set="${SMTP_PASSWORD:-}"
        php -d max_input_vars=10000 /var/www/html/admin/cli/cfg.php --name=smtpsecure --set="${SMTP_PROTOCOL:-}"
    elif [ -n "${SMTP_USER:-}${SMTP_PASSWORD:-}${SMTP_PROTOCOL:-}" ]; then
        echo "WARNING: SMTP_USER/SMTP_PASSWORD/SMTP_PROTOCOL set but SMTP_HOST is empty; SMTP settings are left as saved in Moodle." >&2
    fi
    if [ -n "${MOODLE_MAIL_NOREPLY_ADDRESS:-}" ]; then
        php -d max_input_vars=10000 /var/www/html/admin/cli/cfg.php --name=noreplyaddress --set="$MOODLE_MAIL_NOREPLY_ADDRESS"
    fi
    if [ -n "${MOODLE_MAIL_PREFIX:-}" ]; then
        php -d max_input_vars=10000 /var/www/html/admin/cli/cfg.php --name=emailsubjectprefix --set="$MOODLE_MAIL_PREFIX"
    fi

    # Added the binary path, but the executable can be not installed
    # php -d max_input_vars=10000 /var/www/html/admin/cli/cfg.php --name=pathtopython --set="/usr/bin/python3"

    # Check if DEBUG is set to true
    if [ "${DEBUG:-false}" = "true" ]; then
        echo "Enabling debug mode..."
        php /var/www/html/admin/cli/cfg.php --name=debug --set=32767 # DEVELOPER
        php /var/www/html/admin/cli/cfg.php --name=debugdisplay --set=1
    else
        echo "Disabling debug mode..."
        php /var/www/html/admin/cli/cfg.php --name=debug --set=0 # NONE
        php /var/www/html/admin/cli/cfg.php --name=debugdisplay --set=0
    fi

}

# Function to perform some final configurations
final_configurations() {
    # In Moodle versions prior to 5.1, the /public directory does not exist.
    # In these versions, we patch publicpaths.php to append ":8080" to the wwwroot check
    # in order to support running behind a custom port inside the container.
    # The grep guard keeps it idempotent: this now runs on every start, and the
    # code sync restores the pristine file each time it refreshes the tree.
    if [ "$MOODLE_PUBLIC_DIR" = "false" ]; then
        publicpaths_file=/var/www/html/lib/classes/check/environment/publicpaths.php
        grep -q ':8080' "$publicpaths_file" || \
            sed -i 's/wwwroot/wwwroot\ \. \"\:8080\"/g' "$publicpaths_file"
    fi
}

# Point nginx at Moodle's front controller (public/r.php).
#
# Moodle 5.1+ ships r.php and since 5.2 the core_router check reports an error
# unless requests that do not resolve to a real file reach it (#168):
#   * unmatched URLs must fall back to /r.php instead of /index.php
#   * requests for a *non-existent* .php file (the routed-shim case, e.g.
#     /lib/exampleshimroute2.php) must reach r.php too, instead of being handed
#     to PHP-FPM, which answers "File not found". Testing $fastcgi_script_name
#     (the part before PATH_INFO) keeps /theme/image.php/<theme>/... working,
#     but try_files rewrites $uri and drops the path info, so it is stashed in
#     $path_info beforehand and passed from there.
#   * missing static files (.js, .css, .png…) must reach r.php too: the base
#     image serves them from a regex location that 404s on anything not on
#     disk, and Moodle 5.3 serves ES modules such as
#     /core/esm/<rev>/bootstrap/bootstrap.js through the router (#178).
# This mirrors the config published at https://docs.moodle.org/en/Nginx — see
# also https://docs.moodle.org/en/Configuring_the_Router
# The edits are guarded so a container restart does not apply them twice.
configure_nginx_router() {
    # 3.20 uses ?q=$uri&$args; 3.23 uses $is_args$args. Handle both bases.
    sed -i -e 's|/index\.php?q=$uri&$args;|/r.php$is_args$args;|' \
           -e 's|/index\.php$is_args$args;|/r.php$is_args$args;|' /etc/nginx/nginx.conf

    if ! grep -q 'try_files $fastcgi_script_name' /etc/nginx/nginx.conf; then
        sed -i -e '/fastcgi_split_path_info/a\            set $path_info $fastcgi_path_info;\n            try_files $fastcgi_script_name $fastcgi_script_name/ /r.php$is_args$args;' \
               -e 's|fastcgi_param PATH_INFO $fastcgi_path_info;|fastcgi_param PATH_INFO $path_info;|' \
            /etc/nginx/nginx.conf
    fi

    if ! grep -q 'try_files $uri /r.php' /etc/nginx/nginx.conf; then
        sed -i '/location ~\* \\\.(jpg|/a\            try_files $uri /r.php$is_args$args;' /etc/nginx/nginx.conf
    fi

    if grep -q 'try_files $uri $uri/ /r.php' /etc/nginx/nginx.conf &&
       grep -q 'try_files $fastcgi_script_name' /etc/nginx/nginx.conf &&
       grep -q 'try_files $uri /r.php' /etc/nginx/nginx.conf &&
       grep -q 'fastcgi_param PATH_INFO $path_info;' /etc/nginx/nginx.conf; then
        MOODLE_ROUTER_CONFIGURED=true
        echo "nginx configured to route unmatched requests to public/r.php."
    else
        echo "WARNING: could not point the nginx fallback at r.php; the Moodle router check will report an error." >&2
    fi
}

# Make config.php read-only so Moodle's core_configrw check passes (#168).
#
# Two reasons this runs on EVERY start instead of only after a fresh install:
#   * upgrade_config_file() rewrites config.php with `sed -i`, which recreates
#     the file with default permissions.
#   * Since Moodle 5.1 the check looks at BOTH "$CFG->root/config.php" (the real
#     config) and "$CFG->dirroot/config.php" (public/config.php, the loader
#     stub). The stub belongs to the Moodle source tree, so the code sync
#     (010-sync-moodle-code.sh) restores it as 0644 on every refresh.
protect_config_files() {
    chmod 444 "$config_file"
    if [ -f /var/www/html/public/config.php ]; then
        chmod 444 /var/www/html/public/config.php
    fi
}

# Function to upgrade Moodle
upgrade_moodle() {
    echo "Upgrading moodle..."
    php -d max_input_vars=10000 /var/www/html/admin/cli/maintenance.php --enable
    php -d max_input_vars=10000 /var/www/html/admin/cli/upgrade.php --non-interactive --allow-unstable
    php -d max_input_vars=10000 /var/www/html/admin/cli/maintenance.php --disable
}

# Normalise the selected database configuration before any checks/install steps.
configure_database_mode

# Check the availability of the primary database
if ! is_sqlite; then
    check_db_availability "$DB_HOST" "$DB_PORT"
fi

# Check the availability of the database replica if specified
if ! is_sqlite && [ -n "$DB_HOST_REPLICA" ]; then
    check_db_availability "$DB_HOST_REPLICA" "${DB_PORT_REPLICA:-$DB_PORT}"
fi

# Execute pre-install commands if the variable is set
if [ -n "$PRE_CONFIGURE_COMMANDS" ]; then
    echo "Executing pre-configure commands..."
    eval "$PRE_CONFIGURE_COMMANDS"
fi

# Add trusted certificates to "ldap-truststore" if specified
if [ "$MY_CERTIFICATES" != 'none' ]; then
    echo "Adding certificates to truststore..."
    echo "$MY_CERTIFICATES" | base64 -d > /etc/openldap/my-certificates/extra.pem
fi

# Generate config.php file if it doesn't exist
if [ ! -f "$config_file" ]; then
    generate_config_file
    set_extra_db_settings
fi

# Detect Moodle >=5.1 (with public/ directory) — do it here, just after config.php exists
if [ -d /var/www/html/public ]; then
    MOODLE_PUBLIC_DIR=true
    export nginx_root_directory="/var/www/html/public"

    # Only the document root; "root .*;" also matched the /50x.html block and
    # broke nginx's own error pages.
    sed -i 's|root /var/www/html;|root /var/www/html/public;|' /etc/nginx/nginx.conf

    if [ -f /var/www/html/public/r.php ]; then
        configure_nginx_router
    fi

    echo "Running composer install for Moodle 5.1+..."
    composer install --no-dev --classmap-authoritative

fi

# Upgrade config.php file
upgrade_config_file
set_tls_settings

# Check if the database is already installed.
# isinstalled.php exit codes: 0 = not installed, 2 = installed, anything else
# means the check itself failed and we must NOT guess (a missing helper used
# to be silently treated as "installed", masking a broken image/volume, #161).
set +e
php -d max_input_vars=10000 "$alpine_moodle_cli/isinstalled.php"
isinstalled_rc=$?
set -e

case "$isinstalled_rc" in
0)
    install_database
    configure_moodle_settings
    ;;
2)
    configure_moodle_settings
    echo "Upgrading admin user"
    php -d max_input_vars=10000 "$alpine_moodle_cli/update_admin_user.php" --username=$MOODLE_USERNAME --password=$MOODLE_PASSWORD --email=$MOODLE_EMAIL
    if [ -z "$AUTO_UPDATE_MOODLE" ] || [ "$AUTO_UPDATE_MOODLE" = true ]; then

        upgrade_moodle


    else
        echo "Skipped auto update of Moodle"
    fi
    ;;
*)
    echo "ERROR: could not determine whether Moodle is installed" >&2
    echo "       ($alpine_moodle_cli/isinstalled.php exited with $isinstalled_rc)." >&2
    echo "       Check the database connectivity and the messages above." >&2
    exit 1
    ;;
esac

# Check if REDIS_HOST is set and not empty
if [ -n "$REDIS_HOST" ]; then
    echo "Configuring redis cache..."
    php -d max_input_vars=10000 "$alpine_moodle_cli/configure_redis.php" "${REDIS_HOST}" "${REDIS_PASSWORD}" "${REDIS_USER}"
fi

final_configurations
protect_config_files

# Execute post-install commands if the variable is set
if [ -n "$POST_CONFIGURE_COMMANDS" ]; then
    echo "Executing post-configure commands..."
    eval "$POST_CONFIGURE_COMMANDS"
fi
