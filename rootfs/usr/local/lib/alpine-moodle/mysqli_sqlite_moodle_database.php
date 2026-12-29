<?php
// This file is part of Moodle - http://moodle.org/
//
// Moodle is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// Moodle is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License
// along with Moodle.  If not, see <http://www.gnu.org/licenses/>.

/**
 * Moodle's MySQL driver on a SQLite file.
 *
 * Moodle and its plugins keep sending MySQL statements, exactly as to a MySQL server, and
 * https://github.com/erseco/mysql-sqlite-bridge runs them on SQLite. The startup script of
 * the image copies this file into lib/dml when DB_TYPE is sqlite.
 *
 * It is the driver of Moodle Playground
 * (patches/shared/lib/dml/mysqli_sqlite_moodle_database.php), with the settings that a
 * container needs, where several PHP processes share the file.
 *
 * @package    core_dml
 * @copyright  2026 Área de Tecnología Educativa
 * @license    http://www.gnu.org/copyleft/gpl.html GNU GPL v3 or later
 */

defined('MOODLE_INTERNAL') || die();

require_once(__DIR__ . '/mysqli_native_moodle_database.php');
require_once('/opt/mysql-sqlite-bridge/autoload.php');

/**
 * MySQL dialect on SQLite. $CFG->dbname is the path of the file.
 */
class mysqli_sqlite_moodle_database extends mysqli_native_moodle_database {

    #[\Override]
    public function driver_installed() {
        return extension_loaded('pdo_sqlite') ?: 'The pdo_sqlite PHP extension is required by the MySQL on SQLite driver.';
    }

    #[\Override]
    protected function get_dblibrary() {
        return 'sqlite';
    }

    #[\Override]
    public function get_name() {
        return 'MySQL on SQLite (mysqli/sqlite)';
    }

    #[\Override]
    public function create_database($dbhost, $dbuser, $dbpass, $dbname, ?array $dboptions = null) {
        return touch($dbname);
    }

    #[\Override]
    public function raw_connect(string $dbhost, string $dbuser, string $dbpass, string $dbname, $prefix,
            ?array $dboptions = null): bool {
        global $CFG;

        $driverstatus = $this->driver_installed();
        if ($driverstatus !== true) {
            throw new dml_exception('dbdriverproblem', $driverstatus);
        }

        // Moodle would otherwise ask the server; there is none to ask.
        $dboptions = (array) $dboptions + ['dbcollation' => 'utf8mb4_unicode_ci', 'dbengine' => 'InnoDB', 'dbtransactions' => true];
        $this->store_settings($dbhost, $dbuser, $dbpass, $dbname, $prefix, $dboptions);

        // GET_LOCK() is always granted here, and Moodle would run the same task in two crons at once.
        if (empty($CFG->lock_factory) || $CFG->lock_factory === 'auto') {
            $CFG->lock_factory = '\core\lock\file_lock_factory';
        }

        try {
            $engine = \MysqlSqliteBridge\Engine::open($dbname, [
                'database' => 'moodle',
                'mysql_version' => 80400,
                // Pages can be read while another process writes.
                'pragmas' => $dboptions['pragmas'] ?? ['journal_mode=WAL', 'synchronous=NORMAL', 'temp_store=MEMORY', 'cache_size=-8000'],
                'sql_mode' => 'STRICT_ALL_TABLES',
                'variables' => [
                    'version' => '8.4.0',
                    'default_storage_engine' => 'InnoDB',
                    'collation_database' => $dboptions['dbcollation'],
                    'character_set_database' => 'utf8mb4',
                    'innodb_file_per_table' => 'ON',
                    'innodb_large_prefix' => 'ON',
                    'max_allowed_packet' => 67108864,
                ],
            ]);
            $this->mysqli = new \MysqlSqliteBridge\Mysqli\Connection($engine, '8.4.0-sqlite');
        } catch (\Throwable $e) {
            $this->mysqli = null;
            throw new dml_connection_exception($e->getMessage());
        }

        $this->temptables = new mysqli_native_moodle_temptables($this);

        return true;
    }
}
