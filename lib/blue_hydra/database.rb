require 'etc'
require 'fileutils'
require 'json'
require 'open3'
require 'securerandom'
require 'time'
require 'sequel'
require 'sqlite3'

# Dates are stored in UTC, with no offset in the text.
Sequel.default_timezone = :utc

module BlueHydra
  # Opens the SQLite database, creating it, or converting one written by
  # DataMapper, first. The version is SQLite's user_version, in the file header.
  module Database
    VERSION = 2

    DEVICES       = :blue_hydra_devices
    SYNC_VERSIONS = :blue_hydra_sync_versions

    # Version => the step that brings the one before it up to it. A step runs in
    # one transaction with its version number.
    UPGRADES = {
      # Both are looked up on every update of a device.
      2 => lambda { |db|
        db.add_index(DEVICES, :address, name: :blue_hydra_devices_address)
        db.add_index(DEVICES, :uap_lap, name: :blue_hydra_devices_uap_lap)
      }
    }.freeze

    # Column => type, in order. device.rb says what the less obvious ones hold.
    DEVICE_COLUMNS = {
      uuid: :text, name: :text, status: :text, address: :text, uap_lap: :text,
      vendor: :text, appearance: :text, company: :text, company_type: :text,
      lmp_version: :text, manufacturer: :text, firmware: :text,
      classic_mode: :mode, classic_service_uuids: :text, classic_channels: :text,
      classic_major_class: :text, classic_minor_class: :text, classic_class: :text,
      classic_rssi: :text, classic_tx_power: :text, classic_features: :text,
      classic_features_bitmap: :text,
      le_mode: :mode, le_service_uuids: :text, le_address_type: :text,
      le_random_address_type: :text, le_company_data: :text, le_company_uuid: :text,
      le_proximity_uuid: :text, le_major_num: :text, le_minor_num: :text, le_flags: :text,
      le_rssi: :text, le_tx_power: :text, le_features: :text, le_features_bitmap: :text,
      le_connectable: :boolean, ibeacon_range: :text, le_ibeacon_measured_power: :text,
      gatt_service_uuids: :text, gatt_characteristics: :text, gatt_database_hash: :text,
      gatt_device_name: :text, gatt_appearance: :text, gatt_manufacturer_name: :text,
      gatt_model_number: :text, gatt_serial_number: :text, gatt_firmware_revision: :text,
      gatt_hardware_revision: :text, gatt_software_revision: :text, gatt_system_id: :text,
      gatt_pnp_id: :text,
      created_at: :time, updated_at: :time, last_seen: :integer
    }.freeze

    BOOLEAN_COLUMNS = DEVICE_COLUMNS.select { |_, type| %i[mode boolean].include?(type) }.keys.freeze
    TIME_COLUMNS    = DEVICE_COLUMNS.select { |_, type| type == :time }.keys.freeze

    # YYYY-MM-DD HH:MM:SS.ffffff, as Sequel writes it. Dates are compared as
    # text, so one in another format would sort wrongly.
    DATE_GLOB  = ["[0-9]" * 4, "[0-9]" * 2, "[0-9]" * 2].join("-").freeze
    CLOCK_GLOB = (["[0-9]" * 2] * 3).join(":").freeze
    TIME_GLOB  = "#{DATE_GLOB} #{CLOCK_GLOB}.#{'[0-9]' * 6}".freeze

    # Per connection. An in-memory journal and no fsync are much faster, and
    # leave a file a power cut can corrupt, which open checks for.
    CONNECT_SQLS = ["PRAGMA synchronous = OFF", "PRAGMA journal_mode = MEMORY"].freeze

    # A database that cannot be used, for a reason the operator can fix.
    class Error < StandardError
      attr_reader :key, :title

      def initialize(key, message, title: "Blue Hydra Cannot Use Its Database")
        super(message)
        @key   = key
        @title = title
      end
    end

    class Corrupt < StandardError; end

    # SQLite stops reading a statement at a NUL, and a remote device can put one
    # in a name, so text is stored and looked up as far as its first NUL.
    module CutAtNul
      private

      def literal_string_append(sql, text)
        super(sql, text.include?("\0") ? text[0, text.index("\0")] : text)
      end
    end

    module_function

    # Open +file+, or a database in memory for nil. An unusable database is
    # reported and ends the process.
    def open(file)
      prepare(file) if file
      db = connect(file)
      file ? upgrade(db) : create(db)
      db
    rescue Error => e
      give_up(e)
    rescue Corrupt
      move_aside(file)
    end

    # One connection for all threads: a second one to an in-memory database
    # would be another, empty, database.
    def connect(file)
      db = Sequel.connect(adapter: :sqlite, database: file || ":memory:", max_connections: 1, connect_sqls: CONNECT_SQLS)
      db.extend_datasets(CutAtNul)
      db
    end

    # Create or convert +file+ if it needs it. Afterwards it has a version, and
    # nothing here has looked at its rows if it had one before.
    def prepare(file)
      path = File.exist?(file) ? File.realpath(file) : file
      raw  = nil
      explain(path) do
        check_access(path)
        raw = SQLite3::Database.new(path)
        raw.busy_timeout = 5000
        raise Corrupt unless raw.execute("PRAGMA integrity_check") == [["ok"]]
        version = raw.get_first_value("PRAGMA user_version")
        if version > VERSION
          raise Error.new("blue_hydra_db_version",
                          "#{path} is a version #{version} database and this blue_hydra only knows versions up to " \
                          "#{VERSION}. It has not been changed. Upgrade blue_hydra, or move the file away to start a new one.")
        end
        return if version.positive?
        tables = raw.execute("SELECT name FROM sqlite_master WHERE type = 'table'").flatten
        if (tables & [DEVICES.to_s, SYNC_VERSIONS.to_s]).empty?
          raw.close
          db = connect(path)
          create(db)
          db.disconnect
          return
        end
      end
      raw.close
      raw = nil
      DatabaseConverter.new(path).run
    ensure
      raw.close if raw && !raw.closed?
    end

    def create(db)
      db.transaction do
        create_devices(db, DEVICES)
        create_sync_versions(db, SYNC_VERSIONS)
        db[SYNC_VERSIONS].insert(version: SecureRandom.uuid)
        db.run("PRAGMA user_version = 1")
      end
      upgrade(db)
    end

    # The tables of a database in memory again, which are gone with the
    # connection that made them.
    def recreate(db, sync_version)
      create(db)
      db[SYNC_VERSIONS].update(version: sync_version)
    end

    def upgrade(db)
      version = db.fetch("PRAGMA user_version").first[:user_version]
      UPGRADES.each do |to, step|
        next unless to > version
        db.transaction do
          step.call(db)
          db.run("PRAGMA user_version = #{to}")
        end
      end
    end

    # The tables of version 1; later changes to them are UPGRADES. The checks
    # are what lets a version number stand for the format of every row: SQLite
    # refuses any other, which DataMapper would write.
    def create_devices(db, name)
      db.create_table(name) do
        primary_key :id
        DEVICE_COLUMNS.each do |column, type|
          case type
          when :text    then String column, text: true
          when :mode    then TrueClass column, default: false
          when :boolean then TrueClass column
          when :time    then DateTime column
          when :integer then Integer column
          end
        end
        BOOLEAN_COLUMNS.each { |column| check(column => [0, 1]) }
        TIME_COLUMNS.each { |column| check(Sequel.lit("? GLOB ?", column, TIME_GLOB)) }
        index :uuid, unique: true, name: :"unique_#{name}_uuid"
      end
    end

    def create_sync_versions(db, name)
      db.create_table(name) do
        primary_key :id
        String :version, text: true
      end
    end

    # Before anything is opened, since SQLite falls back to read-only.
    def check_access(path)
      dir = File.dirname(File.expand_path(path))
      if File.exist?(path)
        cannot_open(path, "#{path} is not readable") unless File.readable?(path)
        cannot_open(path, "#{path} is not writable") unless File.writable?(path)
      end
      # Only creating or converting makes a file beside it.
      return if File.writable?(dir) && File.executable?(dir) || version_in_header(path)&.positive?
      cannot_open(path, "no permission to create files in #{dir}")
    end

    def cannot_open(path, reason)
      doing, key = purpose(path, "permission")
      raise Error.new(key, "Cannot #{doing}: #{reason}. The database has not been changed. Make #{path} and " \
                           "#{File.dirname(File.expand_path(path))} readable and writable for the user running " \
                           "blue_hydra (#{user}), then start it again.")
    end

    # What opening +path+ was for, and the key of its failure.
    def purpose(path, problem)
      if version_in_header(path) == 0
        ["convert #{path} to the new database format", "blue_hydra_db_convert_#{problem}"]
      else
        ["open the database #{path}", "blue_hydra_db_#{problem}"]
      end
    end

    # For when SQLite cannot open the file. nil if there is none to read.
    def version_in_header(path)
      File.binread(path, 4, 60)&.unpack1("N")
    rescue SystemCallError
      nil
    end

    def user
      Etc.getpwuid(Process.euid)&.name || "uid #{Process.euid}"
    end

    # Turn the errors of opening +path+ into ones that say what to do.
    def explain(path)
      yield
    rescue SQLite3::Exception, Sequel::DatabaseError, SystemCallError => e
      cause = e.is_a?(Sequel::DatabaseError) && e.wrapped_exception || e
      case cause
      when SQLite3::CorruptException, SQLite3::NotADatabaseException
        raise Corrupt, cause.message
      when SQLite3::BusyException, SQLite3::LockedException
        doing, key = purpose(path, "locked")
        raise Error.new(key, "Cannot #{doing}: another program is using it (#{cause.message}). The database has not " \
                             "been changed. Stop the other blue_hydra or program, then start blue_hydra again.")
      when SQLite3::ReadOnlyException, SQLite3::CantOpenException, SQLite3::PermissionException, SystemCallError
        cannot_open(path, cause.message)
      else raise
      end
    end

    def give_up(error)
      report(error.key, error.title, error.message)
      exit 1
    end

    # The process has to be started again, since the next start creates the new
    # database.
    def move_aside(file)
      message = "#{file} is not valid. Backing up to #{file}.corrupt and recreating..."
      BlueHydra.logger.error(message)
      BlueHydra.send_event("blue_hydra", {
        key:      'blue_hydra_db_corrupt',
        title:    'Blue Hydra DB Corrupt',
        message:  message,
        severity: 'ERROR'
      })
      File.rename(file, "#{file}.corrupt")
      BlueHydra.logger.fatal("Blue_Hydra needs to be restarted for this to take effect.")
      puts("Blue_Hydra needs to be restarted for this to take effect.") unless BlueHydra.daemon_mode
      exit 1
    end

    def report(key, title, message)
      BlueHydra.logger.fatal(message)
      puts(message) unless BlueHydra.daemon_mode
      BlueHydra.send_event("blue_hydra", { key: key, title: title, message: message, severity: 'FATAL' })
    end
  end
end

require 'blue_hydra/database_converter'
