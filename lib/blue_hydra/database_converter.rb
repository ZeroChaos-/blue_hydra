module BlueHydra
  # Converts a database written by DataMapper, which has no version, to version
  # 1. The work is done on a copy beside the original, which takes the
  # original's place in one rename once every row of it has been checked.
  # Whatever fails before that leaves the original untouched.
  #
  #               DataMapper                  version 1
  #   booleans    't', 'f'                    1, 0
  #   dates       2026-07-24T01:20:33-05:00   2026-07-24 06:20:33.000000 (UTC)
  #
  # A row may hold either, since a value already in the new format is kept.
  class DatabaseConverter
    COPY_SUFFIX   = ".converting".freeze
    BACKUP_SUFFIX = ".datamapper".freeze

    DEVICES       = Database::DEVICES.to_s
    SYNC_VERSIONS = Database::SYNC_VERSIONS.to_s

    OLD_TIME_GLOB = "#{Database::DATE_GLOB}T#{Database::CLOCK_GLOB}[+-][0-9][0-9]:[0-9][0-9]".freeze
    OLD_TIME      = /\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d[+-]\d\d:\d\d\z/

    # What releases before 1.9 stored with a UUID: "(UUID 0xfe9f): 0000"
    SERVICE_DATA = /\(UUID ([^)]+)\):/

    # Space for the copy, whose tables are for a while there twice.
    SPACE_FACTOR = 2.2

    def initialize(path)
      @path   = path
      @dir    = File.dirname(File.expand_path(path))
      @copy   = path + COPY_SUFFIX
      @step   = "opening it"
    end

    def run
      explain do
        original = File.stat(@path)
        check_space(original.size)
        lock(original)
        @step = "checking its values"
        check_values
        @step = "copying it to #{@copy}"
        copy(original)
        @copied = true
        convert
        @step = "checking the converted copy"
        verify
        @step = "flushing the converted copy to disk"
        File.open(@copy) { |file| file.fsync }
        @step = "keeping the original as a backup"
        backup = keep_original(original)
        @step = "putting the converted copy in place"
        File.rename(@copy, @path)
        flush_directory
        report_success(backup)
      end
    ensure
      @new&.disconnect
      [@source, @lock].compact.each(&:close)
      # Only the holder of the lock may remove it: another process may be
      # converting the same file.
      remove_copy if @locked
    end

    private

    # Hold the database against writers until the copy has replaced it.
    def lock(original)
      @lock = open_database(@path)
      # A write-ahead log would outlive the rename and be applied to the copy.
      @lock.execute("PRAGMA journal_mode = DELETE") if @lock.get_first_value("PRAGMA journal_mode") == "wal"
      @lock.execute("BEGIN IMMEDIATE")
      # SQLite has no lock on a database that is open but idle, and a process
      # that has it open would go on writing to the backup.
      user = other_user(original)
      in_use("#{user} has it open") if user
      in_use("another blue_hydra has just converted it") unless File.stat(@path).ino == original.ino
      @locked = true
      remove_copy
      @source = open_database(@path)
    end

    def open_database(path)
      SQLite3::Database.new(path).tap { |db| db.busy_timeout = 5000 }
    end

    def other_user(original)
      Dir.glob("/proc/[0-9]*/fd/*").each do |link|
        pid = link[/\d+/].to_i
        next if pid == Process.pid
        stat = File.stat(link)
        next unless stat.ino == original.ino && stat.dev == original.dev
        return "process #{pid} (#{File.read("/proc/#{pid}/comm").strip})"
      rescue SystemCallError
        next
      end
      nil
    end

    def check_space(size)
      needed = (size * SPACE_FACTOR).ceil + 1_048_576
      output, status = Open3.capture2e("df", "-Pk", @dir)
      free = output[/\s(\d+)\s+\d+%/, 1]
      return unless status.success? && free
      free = free.to_i * 1024
      return if free >= needed
      no_space("#{megabytes(needed)} MB are needed in #{@dir} and #{megabytes(free)} MB are free")
    rescue Errno::ENOENT # no df: running out is reported when it happens
      nil
    end

    def megabytes(bytes)
      (bytes / 1e6).ceil
    end

    def columns(db, table)
      db.execute("PRAGMA table_info(#{table})").map { |row| { name: row[1], type: row[2], default: row[4] } }
    end

    def table?(db, table)
      db.get_first_value("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = ?", [table]).positive?
    end

    # Refuse a value in neither format before doing any work.
    def check_values
      return unless table?(@source, DEVICES)
      present = columns(@source, DEVICES).map { |column| column[:name].to_sym }
      (Database::BOOLEAN_COLUMNS & present).each do |column|
        unknown_value(column, "#{column} NOT IN ('t', 'f', 0, 1)")
      end
      (Database::TIME_COLUMNS & present).each do |column|
        unknown_value(column, "#{column} NOT GLOB '#{Database::TIME_GLOB}' AND " \
                              "(#{column} NOT GLOB '#{OLD_TIME_GLOB}' OR #{utc(column)} IS NULL)")
      end
    end

    def unknown_value(column, condition)
      id, value = @source.get_first_row("SELECT id, #{column} FROM #{DEVICES} WHERE #{condition} LIMIT 1")
      return if id.nil?
      raise failure("value", "the device with id #{id} has #{value.inspect} in #{column}, which is not a value " \
                             "blue_hydra writes", "Correct or delete that row")
    end

    def utc(column)
      "strftime('%Y-%m-%d %H:%M:%S.000000', #{column})"
    end

    def copy(original)
      # SQLite writes into an empty file it is given, which keeps its mode.
      File.open(@copy, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
        unless [file.stat.uid, file.stat.gid] == [original.uid, original.gid]
          @step = "giving the copy the original's owner"
          file.chown(original.uid, original.gid)
        end
        file.chmod(original.mode & 0o7777)
      end
      @step = "copying it to #{@copy}"
      @source.execute("VACUUM INTO ?", [@copy])
      @new = Sequel.connect(adapter: :sqlite, database: @copy, max_connections: 1, connect_sqls: Database::CONNECT_SQLS)
      @step = "converting the copy"
    end

    def convert
      # Renaming must not look at views that name a table while it is gone.
      @new.run("PRAGMA legacy_alter_table = ON")
      @new.transaction do
        rebuild(DEVICES, :create_devices)
        rebuild(SYNC_VERSIONS, :create_sync_versions)
        fix_service_uuids
        if @new[Database::SYNC_VERSIONS].empty?
          @new[Database::SYNC_VERSIONS].insert(version: SecureRandom.uuid)
        end
        @new.run("PRAGMA user_version = 1")
      end
      @new.disconnect
      @new = nil
      compact
    end

    # Give back the space of the old tables. The copy is complete without it.
    def compact
      db = open_database(@copy)
      Database::CONNECT_SQLS.each { |sql| db.execute(sql) }
      db.execute("VACUUM")
    rescue SQLite3::FullException, SQLite3::IOException, SQLite3::CantOpenException
      nil
    ensure
      db&.close
    end

    # Replace +table+ by one made by Database's +create+, with its rows, ids,
    # any other columns and any indexes and triggers of its own.
    def rebuild(table, create)
      temporary = "#{table}_new"
      Database.public_send(create, @new, temporary.to_sym)
      if @new.table_exists?(table.to_sym)
        old   = @new.fetch("PRAGMA table_info(#{table})").all
        known = @new.fetch("PRAGMA table_info(#{temporary})").map(:name)
        old.reject { |column| known.include?(column[:name]) }.each do |column|
          default = " DEFAULT #{column[:dflt_value]}" if column[:dflt_value]
          @new.run("ALTER TABLE #{temporary} ADD COLUMN #{quote(column[:name])} #{column[:type]}#{default}")
        end
        names  = old.map { |column| column[:name] }
        values = names.map { |name| converted(table, name) }
        extras = @new.fetch("SELECT sql FROM sqlite_master WHERE tbl_name = ? AND type IN ('index', 'trigger') " \
                            "AND sql IS NOT NULL AND name <> ?", table, "unique_#{table}_uuid").map(:sql)
        last_id = @new.fetch("SELECT seq FROM sqlite_sequence WHERE name = ?", table).get(:seq)
        @new.run("INSERT INTO #{temporary} (#{names.map { |name| quote(name) }.join(', ')}) " \
                 "SELECT #{values.join(', ')} FROM #{table} ORDER BY id")
        @new.run("DROP TABLE #{table}")
      end
      @new.run("ALTER TABLE #{temporary} RENAME TO #{table}")
      if table == DEVICES
        @new.run("DROP INDEX unique_#{temporary}_uuid")
        @new.run("CREATE UNIQUE INDEX unique_#{table}_uuid ON #{table} (uuid)")
      end
      # Ids of deleted rows are not used again.
      @new[:sqlite_sequence].where(name: table).update(seq: last_id) if last_id
      extras&.each { |sql| @new.run(sql) }
    end

    def quote(name)
      "\"#{name.gsub('"', '""')}\""
    end

    def converted(table, name)
      column = quote(name)
      return column unless table == DEVICES
      if Database::BOOLEAN_COLUMNS.include?(name.to_sym)
        "CASE #{column} WHEN 't' THEN 1 WHEN 'f' THEN 0 ELSE #{column} END"
      elsif Database::TIME_COLUMNS.include?(name.to_sym)
        "CASE WHEN #{column} GLOB '#{OLD_TIME_GLOB}' THEN #{utc(column)} ELSE #{column} END"
      else
        column
      end
    end

    def fix_service_uuids
      rows = @new[Database::DEVICES].exclude(le_service_uuids: nil).select(:id, :address, :le_service_uuids).all
      rows.each do |row|
        fixed = self.class.fixed_service_uuids(row[:le_service_uuids])
        if fixed.nil?
          BlueHydra.logger.warn("#{row[:address]} has an unreadable le_service_uuids, left as it is")
        elsif fixed != row[:le_service_uuids]
          @new[Database::DEVICES].where(id: row[:id]).update(le_service_uuids: fixed)
        end
      end
    end

    # The list as Device#le_service_uuids= stores it now, nil if +text+ is not
    # a list of strings.
    def self.fixed_service_uuids(text)
      list = JSON.parse(text)
      return nil unless list.is_a?(Array) && list.all?(String)
      JSON.generate(list.map { |entry|
        uuid = entry[SERVICE_DATA, 1] || entry
        uuid.include?("(") ? uuid : "Unknown (#{uuid})"
      }.uniq)
    rescue JSON::ParserError
      nil
    end

    # Compare every value with the original's, worked out here in Ruby and not
    # by the SQL that converted them.
    def verify
      result = open_database(@copy)
      unless result.execute("PRAGMA integrity_check") == [["ok"]]
        raise failure("error", "the converted copy is damaged", "Try again, and check the disk if it happens again")
      end
      version = result.get_first_value("PRAGMA user_version")
      mismatch("its version is #{version}") unless version == 1
      @rows = verify_table(result, DEVICES) { |name, value| expected(name, value) }
      verify_table(result, SYNC_VERSIONS) { |_name, value| value }
    ensure
      result&.close
    end

    def verify_table(result, table)
      return result.get_first_value("SELECT count(*) FROM #{table}") unless table?(@source, table)
      names = columns(@source, table).map { |column| column[:name] }
      sql   = "SELECT #{names.map { |name| quote(name) }.join(', ')} FROM #{table} ORDER BY id"
      before, after = [@source, result].map { |db| db.prepare(sql) }
      rows = 0
      while (old = before.step)
        new = after.step or mismatch("rows of #{table} are missing")
        names.each_with_index do |name, i|
          wanted = yield(name, old[i])
          next if wanted == new[i] && wanted.class == new[i].class
          mismatch("#{name} of the row with id #{old[names.index('id')]} in #{table} is #{new[i].inspect}, not #{wanted.inspect}")
        end
        rows += 1
      end
      extra = after.step
      mismatch("#{table} has more rows") if extra && !(rows.zero? && table == SYNC_VERSIONS)
      rows
    ensure
      [before, after].compact.each(&:close)
    end

    def expected(name, value)
      case name.to_sym
      when *Database::BOOLEAN_COLUMNS
        { "t" => 1, "f" => 0 }.fetch(value, value)
      when *Database::TIME_COLUMNS
        value =~ OLD_TIME ? Time.iso8601(value).utc.strftime("%Y-%m-%d %H:%M:%S.000000") : value
      when :le_service_uuids
        value && self.class.fixed_service_uuids(value) || value
      else
        value
      end
    end

    def mismatch(detail)
      raise failure("error", "the converted copy does not match the original: #{detail}",
                    "Please report this as a bug, with this message")
    end

    # A hard link costs no space and leaves the original in place until the
    # rename. One left by a conversion that ended right here is used again.
    def keep_original(original)
      names  = [@path + BACKUP_SUFFIX] + (1..).lazy.map { |n| "#{@path}#{BACKUP_SUFFIX}.#{n}" }.first(999)
      backup = names.find { |name| !File.exist?(name) || File.stat(name).ino == original.ino }
      return backup if File.exist?(backup)
      begin
        File.link(@path, backup)
      rescue Errno::EPERM, Errno::ENOTSUP, Errno::EMLINK, Errno::ENOSYS # a filesystem without them
        copy_original(backup)
      end
      backup
    end

    # In a child: closing the original here would drop SQLite's lock on it.
    def copy_original(backup)
      partial = "#{backup}.partial"
      output, status = Open3.capture2e("cp", "-p", "--", @path, partial)
      unless status.success?
        FileUtils.rm_f(partial)
        raise Errno::ENOSPC, output.strip if output.include?("No space left")
        raise failure("error", "the backup #{backup} could not be written (#{output.strip})", "Correct that")
      end
      File.open(partial) { |file| file.fsync }
      File.rename(partial, backup)
    end

    def flush_directory
      File.open(@dir) { |dir| dir.fsync }
    rescue SystemCallError # the rename is done, and some filesystems refuse this
      nil
    end

    def remove_copy
      FileUtils.rm_f([@copy, "#{@copy}-journal"])
    end

    def report_success(backup)
      message = "Converted #{@path} to database version 1: #{@rows} devices. The original is #{backup} and is no " \
                "longer used, so it can be deleted."
      BlueHydra.logger.info(message)
      BlueHydra.send_event("blue_hydra", {
        key: 'blue_hydra_db_converted', title: 'Blue Hydra Database Converted', message: message, severity: 'INFO'
      })
    end

    def explain
      yield
    rescue Database::Error, Database::Corrupt
      raise
    rescue StandardError => e
      cause = e.is_a?(Sequel::DatabaseError) && e.wrapped_exception || e
      case cause
      when SQLite3::CorruptException, SQLite3::NotADatabaseException
        raise Database::Corrupt, cause.message unless @copied
        raise failure("error", "#{@step} failed (#{cause.message})", "Check the disk")
      when SQLite3::BusyException, SQLite3::LockedException then in_use(cause.message)
      when SQLite3::FullException, Errno::ENOSPC, Errno::EDQUOT then no_space("#{@step} failed (#{cause.message})")
      when SQLite3::ReadOnlyException, SQLite3::CantOpenException, SQLite3::PermissionException,
           Errno::EACCES, Errno::EPERM, Errno::EROFS
        raise failure("permission", "#{@step} failed (#{cause.message})",
                      "Make #{@path} and #{@dir} readable and writable for the user running blue_hydra " \
                      "(#{Database.user}), or run it as root or as the file's owner")
      when Errno::EBUSY, Errno::EXDEV
        raise failure("error", "#{@step} failed (#{cause.message})",
                      "If the file itself is a mount point, as in a container, mount its directory instead")
      else
        raise failure("error", "#{@step} failed (#{cause.class}: #{cause.message})", "Correct that")
      end
    end

    def in_use(reason)
      raise failure("locked", "another program is using it: #{reason}", "Stop the other blue_hydra or program")
    end

    def no_space(reason)
      raise failure("space", "not enough disk space: #{reason}", "Free some space")
    end

    def failure(kind, reason, advice)
      Database::Error.new("blue_hydra_db_convert_#{kind}",
                          "Cannot convert #{@path} to the new database format: #{reason}. The database has not been " \
                          "changed. #{advice}, then start blue_hydra again.",
                          title: "Blue Hydra Cannot Convert Its Database")
    end
  end
end
