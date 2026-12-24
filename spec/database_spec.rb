require 'spec_helper'
require 'tmpdir'

# Opening the database: creating it, converting one DataMapper wrote, upgrades
# and everything that can be wrong with the file. Each start is a child process,
# since a database that cannot be used ends it.
describe BlueHydra::Database do
  let(:dir)    { Dir.mktmpdir }
  let(:file)   { File.join(dir, "blue_hydra.db") }
  let(:backup) { "#{file}.datamapper" }
  let(:schema) { File.read(File.join(__dir__, "fixtures", "datamapper_schema.sql")) }

  # The suite's own database is in memory, and no child uses it.
  before(:all) { SQLite3::ForkSafety.suppress_warnings! }
  after { FileUtils.rm_rf(dir) }

  Start = Struct.new(:output, :status, :events) do
    def event   = events.size == 1 ? events.first : raise("#{events.size} events: #{events}\n#{output}")
    def message = event["message"]
  end

  # Open the database in a child process, after running +patch+ in it, and as an
  # ordinary user if +ordinary+ (root can read and write anything).
  def start(patch = "", path: file, ordinary: false)
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      $stdout.reopen(writer)
      $stderr.reopen(writer)
      $stdout.sync = true
      exit!(in_child(patch, path, ordinary))
    end
    writer.close
    output = reader.read
    status = Process.wait2(pid).last
    Start.new(output, status, output.scan(/^EVENT (.*)$/).map { |(json)| JSON.parse(json) })
  ensure
    reader.close
  end

  def in_child(patch, path, ordinary)
    log = Logger.new($stdout)
    BlueHydra.define_singleton_method(:logger) { log }
    BlueHydra.define_singleton_method(:send_event) { |_key, event| puts("EVENT " + event.to_json) }
    BlueHydra.daemon_mode = false
    if ordinary && Process.uid.zero?
      Process::Sys.setgid(65534)
      Process::Sys.setuid(65534)
    end
    eval(patch)
    puts "OPENED #{described_class.open(path)[:blue_hydra_devices].count}"
    0
  rescue SystemExit => e
    e.status
  rescue Exception => e
    puts e.full_message
    99
  end

  def sqlite(path = file)
    db = SQLite3::Database.new(path)
    yield db
  ensure
    db&.close
  end

  def rows(path = file, columns = "*")
    db = SQLite3::Database.new(path, readonly: true, results_as_hash: true)
    db.execute("SELECT #{columns} FROM blue_hydra_devices ORDER BY id")
  ensure
    db&.close
  end

  def version(path = file) = sqlite(path) { |db| db.get_first_value("PRAGMA user_version") }

  def insert(db, values)
    @uuid = @uuid.to_i + 1
    values = { "uuid" => "uuid-#{@uuid}", "address" => format("02:00:00:00:00:%02X", @uuid) }.merge(values)
    db.execute("INSERT INTO blue_hydra_devices (#{values.keys.join(', ')}) VALUES (#{values.map { '?' }.join(', ')})",
               values.values)
  end

  # A database as DataMapper leaves it.
  def datamapper_database(devices = [{}, {}], path: file)
    sqlite(path) do |db|
      db.execute_batch(schema)
      db.execute("INSERT INTO blue_hydra_sync_versions (version) VALUES ('the-sync-version')")
      defaults = { "le_mode" => "t", "classic_mode" => "f", "status" => "online", "last_seen" => 1_700_000_000,
                   "created_at" => "2026-07-24T01:20:33-05:00", "updated_at" => "2026-07-24T01:20:33-05:00" }
      db.transaction { devices.each { |device| insert(db, defaults.merge(device)) } }
    end
  end

  def expect_refusal(result, key, *words)
    expect(result.status.exitstatus).to eq(1), result.output
    expect(result.event).to include("key" => key, "severity" => "FATAL")
    words.each { |word| expect(result.message).to include(word) }
    # shown and logged as well
    expect(result.output.scan(result.message).size).to be >= 2
    expect(result.output).not_to include("OPENED")
  end

  # Run the block, which must leave the database and its directory as they were.
  def expect_untouched
    before = File.binread(file)
    names  = Dir.children(dir).sort
    result = yield
    expect(File.binread(file)).to eq(before)
    expect(Dir.children(dir).sort).to eq(names), result.output
    result
  end

  describe "a new database" do
    it "has the current version, a sync version and defaults in the new format" do
      expect(start.output).to include("OPENED 0")
      expect(version).to eq(described_class::VERSION)
      sqlite do |db|
        expect(db.get_first_value("SELECT count(*) FROM blue_hydra_sync_versions")).to eq(1)
        insert(db, {})
      end
      expect(rows.first).to include("le_mode" => 0, "classic_mode" => 0, "le_connectable" => nil)
      expect(Dir.children(dir)).to eq(["blue_hydra.db"])
    end

    it "is made in an empty file too" do
      File.write(file, "")
      expect(start.output).to include("OPENED 0")
      expect(version).to eq(described_class::VERSION)
    end

    it "keeps its rows and its sync version at the next start, which reads none of them" do
      start
      sqlite { |db| insert(db, "le_mode" => 1) }
      before = File.binread(file)
      result = start('BlueHydra::DatabaseConverter.define_method(:run) { raise "converted again" }')
      expect(result.output).to include("OPENED 1")
      expect(result.events).to eq([])
      expect(File.binread(file)).to eq(before)
    end

    it "refuses the values DataMapper would write" do
      start
      sqlite do |db|
        expect { insert(db, "le_mode" => "t") }.to raise_error(SQLite3::ConstraintException)
        expect { insert(db, "updated_at" => "2026-07-24T01:20:33-05:00") }.to raise_error(SQLite3::ConstraintException)
      end
    end

    it "accepts what the model writes" do
      device = BlueHydra::Device.new(address: "02:DB:00:00:00:02", le_mode: true, le_connectable: false)
      expect(device.save).to be(true)
      row = BlueHydra::DB.fetch("SELECT typeof(le_mode) AS mode, updated_at || '' AS time FROM blue_hydra_devices " \
                                "WHERE id = ?", device.id).first
      expect(row[:mode]).to eq("integer")
      expect(row[:time]).to match(/\A\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{6}\z/)
    end
  end

  describe "converting a DataMapper database" do
    it "converts booleans, dates and service UUIDs, and keeps everything else" do
      datamapper_database([
        { "name" => "caf\u00e9 'n' \"q\"", "le_connectable" => "f", "le_rssi" => '[{"t":1,"rssi":"-5 dBm"}]' },
        { "le_mode" => "f", "classic_mode" => "t", "created_at" => nil, "updated_at" => "2026-03-08T03:00:00+14:00" },
        { "le_service_uuids" => '["(UUID 0xfe9f): 0000000000","1234","Named (0x1111)","0xfe9f"]' },
        { "le_service_uuids" => "not json" }
      ])
      File.chmod(0o640, file)
      before = File.binread(file)
      old    = rows
      result = start

      expect(result.output).to include("OPENED 4")
      expect(result.event).to include("key" => "blue_hydra_db_converted", "severity" => "INFO")
      expect(result.message).to include("4 devices", backup)
      expect(result.output).to include("02:00:00:00:00:04 has an unreadable le_service_uuids")
      expect(rows.map { |row| row.values_at("le_mode", "classic_mode", "le_connectable") })
        .to eq([[1, 0, 0], [0, 1, nil], [1, 0, nil], [1, 0, nil]])
      expect(rows.first["created_at"]).to eq("2026-07-24 06:20:33.000000")
      expect(rows[1].values_at("created_at", "updated_at")).to eq([nil, "2026-03-07 13:00:00.000000"])
      expect(rows.map { |row| row["le_service_uuids"] })
        .to eq([nil, nil, '["Unknown (0xfe9f)","Unknown (1234)","Named (0x1111)"]', "not json"])
      changed = %w[le_mode classic_mode le_connectable created_at updated_at le_service_uuids]
      expect(rows.map { |row| row.except(*changed) }).to eq(old.map { |row| row.except(*changed) })
      sqlite do |db|
        expect(db.execute("SELECT version FROM blue_hydra_sync_versions")).to eq([["the-sync-version"]])
        insert(db, {})
      end
      expect(rows.last).to include("le_mode" => 0, "id" => 5)
      expect(File.binread(backup)).to eq(before)
      expect(File.stat(file).mode & 0o777).to eq(0o640)
      expect(Dir.children(dir)).to contain_exactly("blue_hydra.db", "blue_hydra.db.datamapper")
    end

    # Property 1: whatever mixture of old and new values a database holds, in
    # whichever rows, converting it gives the new form of each value.
    it "Property 1: converts any mixture of old and new rows" do
      gen = property_of do
        Array.new(range(1, 12)) do
          [choose(["t", 1], ["f", 0], [1, 1], [0, 0], [nil, nil]),
           choose(["2026-07-24T01:20:33-05:00", "2026-07-24 06:20:33.000000"],
                  ["2026-01-01T00:30:00+05:30", "2025-12-31 19:00:00.000000"],
                  ["2026-07-24 06:20:33.123456", "2026-07-24 06:20:33.123456"], [nil, nil])]
        end
      end
      gen.check(100) do |values|
        path = File.join(dir, "#{rand(1 << 60)}.db")
        datamapper_database(values.map { |mode, time| { "le_mode" => mode[0], "updated_at" => time[0] } }, path: path)
        BlueHydra::DatabaseConverter.new(path).run
        expect(rows(path, "le_mode, updated_at").map(&:values))
          .to eq(values.map { |mode, time| [mode[1], time[1]] }), values.inspect
      end
    end

    it "converts one old row at the end of a large table of new ones" do
      new = { "le_mode" => 1, "classic_mode" => 0, "created_at" => nil, "updated_at" => "2026-07-24 06:20:33.000000" }
      datamapper_database([new] * 200 + [{}])
      start
      expect(rows.last).to include("le_mode" => 1, "updated_at" => "2026-07-24 06:20:33.000000")
      expect(rows.size).to eq(201)
    end

    it "rebuilds tables whose rows are all new, since their defaults are not" do
      datamapper_database([{ "le_mode" => 1, "classic_mode" => 0, "created_at" => nil, "updated_at" => nil }])
      start
      sqlite { |db| insert(db, {}) }
      expect(rows.last["le_mode"]).to eq(0)
    end

    it "adds the columns, index and sync version an older release did not have" do
      sqlite do |db|
        db.execute_batch(<<~SQL)
          CREATE TABLE blue_hydra_devices (id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, uuid VARCHAR(50),
            address VARCHAR(50), le_mode BOOLEAN DEFAULT 'f', updated_at TIMESTAMP);
          INSERT INTO blue_hydra_devices (uuid, address, le_mode) VALUES ('u', '02:00:00:00:00:01', 't');
        SQL
      end
      expect(start.output).to include("OPENED 1")
      expect(rows.first).to include("uuid" => "u", "le_mode" => 1, "classic_mode" => 0, "gatt_pnp_id" => nil)
      sqlite do |db|
        expect(db.get_first_value("SELECT count(*) FROM blue_hydra_sync_versions")).to eq(1)
        expect { insert(db, "uuid" => "u") }.to raise_error(SQLite3::ConstraintException)
      end
    end

    it "keeps columns, indexes, tables and ids that are not blue_hydra's" do
      datamapper_database([{}, {}, {}])
      sqlite do |db|
        db.execute_batch(<<~SQL)
          ALTER TABLE blue_hydra_devices ADD COLUMN "my note" TEXT DEFAULT 'none';
          UPDATE blue_hydra_devices SET "my note" = 'mine' WHERE id = 1;
          CREATE INDEX my_index ON blue_hydra_devices (name);
          CREATE TABLE mine (x); INSERT INTO mine VALUES (7);
          CREATE VIEW my_view AS SELECT address FROM blue_hydra_devices;
          DELETE FROM blue_hydra_devices WHERE id = 3;
        SQL
      end
      expect(start.output).to include("OPENED 2")
      expect(rows.map { |row| row["my note"] }).to eq(%w[mine none])
      sqlite do |db|
        expect(db.execute("SELECT x FROM mine")).to eq([[7]])
        expect(db.get_first_value("SELECT count(*) FROM my_view")).to eq(2)
        expect(db.get_first_value("SELECT count(*) FROM sqlite_master WHERE name = 'my_index'")).to eq(1)
        insert(db, {})
        expect(db.last_insert_row_id).to eq(4)
      end
    end

    it "converts the file a symlink points to and leaves the link" do
      real = File.join(dir, "real")
      Dir.mkdir(real)
      datamapper_database(path: File.join(real, "devices.db"))
      File.symlink("real/devices.db", file)
      expect(start.output).to include("OPENED 2")
      expect(File.symlink?(file)).to be(true)
      expect(Dir.children(real)).to contain_exactly("devices.db", "devices.db.datamapper")
    end

    it "does not overwrite an earlier backup" do
      datamapper_database
      File.write(backup, "an earlier one")
      before = File.binread(file)
      expect(start.message).to include("#{backup}.1")
      expect(File.read(backup)).to eq("an earlier one")
      expect(File.binread("#{backup}.1")).to eq(before)
    end

    it "copies the original where there are no hard links" do
      datamapper_database
      before = File.binread(file)
      expect(start("File.define_singleton_method(:link) { |*| raise Errno::EPERM }").output).to include("OPENED 2")
      expect(File.binread(backup)).to eq(before)
      expect(Dir.children(dir).size).to eq(2)
    end

    # A kill leaves the original or the finished database, never anything
    # between, and the next start completes the work.
    %w[check_space lock check_values copy convert compact verify keep_original flush_directory report_success].each do |step|
      %w[before after].each do |moment|
        it "survives being killed #{moment} #{step}" do
          datamapper_database
          before = File.binread(file)
          kill   = "Process.kill(:KILL, Process.pid); sleep"
          body   = moment == "before" ? kill : "super(*args); #{kill}"
          result = start("BlueHydra::DatabaseConverter.prepend(Module.new { define_method(:#{step}) { |*args| #{body} } })")
          expect(result.status.termsig).to eq(9), result.output
          replaced = %w[flush_directory report_success].include?(step)
          replaced ? expect(version).to(eq(1)) : expect(File.binread(file)).to(eq(before))

          expect(start.output).to include("OPENED 2")
          expect(rows.map { |row| row["le_mode"] }).to eq([1, 1])
          expect(File.binread(backup)).to eq(before)
          expect(Dir.children(dir)).to contain_exactly("blue_hydra.db", "blue_hydra.db.datamapper")
        end
      end
    end
  end

  describe "a conversion that cannot be done" do
    before { datamapper_database }

    # Raise +error+ in place of the converter's +step+.
    def failing(step, error)
      "BlueHydra::DatabaseConverter.prepend(Module.new { define_method(:#{step}) { |*| raise #{error} } })"
    end

    it "names the row, column and value it does not know" do
      sqlite { |db| db.execute("UPDATE blue_hydra_devices SET le_mode = 'maybe' WHERE id = 2") }
      expect_refusal(expect_untouched { start }, "blue_hydra_db_convert_value", "id 2", '"maybe"', "le_mode")
    end

    ["yesterday", "2026-13-45T01:20:33-05:00", "2026-07-24 06:20:33", ""].each do |time|
      it "refuses the date #{time.inspect}" do
        sqlite { |db| db.execute("UPDATE blue_hydra_devices SET updated_at = ? WHERE id = 1", [time]) }
        expect_refusal(expect_untouched { start }, "blue_hydra_db_convert_value", "id 1", time.inspect, "updated_at")
      end
    end

    it "says who has the database open" do
      sqlite do |db|
        db.execute("SELECT 1 FROM blue_hydra_devices")
        expect_refusal(expect_untouched { start }, "blue_hydra_db_convert_locked", "process #{Process.pid}", "Stop")
      end
    end

    # The lock is held by another child: this process's own would be inherited.
    it "does not wait for a writer for ever" do
      reader, writer = IO.pipe
      locker = fork do
        db = SQLite3::Database.new(file)
        db.execute("BEGIN EXCLUSIVE")
        writer.puts "locked"
        sleep
      end
      reader.gets
      expect_refusal(expect_untouched { start("SQLite3::Database.prepend(Module.new { def busy_timeout=(_); super(50); end })") },
                     "blue_hydra_db_convert_locked", "another program is using it")
    ensure
      Process.kill(:KILL, locker)
      Process.wait(locker)
    end

    it "says how much space is needed and free" do
      patch = 'Open3.define_singleton_method(:capture2e) { |*| ["F B U A C M\n/dev/x 100 90 10 90% /\n", ' \
              'Struct.new(:success?).new(true)] }'
      expect_refusal(expect_untouched { start(patch) }, "blue_hydra_db_convert_space", "2 MB are needed", "1 MB are free")
    end

    {
      "copy"            => ["SQLite3::FullException, 'database or disk is full'", "space", "disk is full"],
      "convert"         => ["Errno::ENOSPC", "space", "No space left"],
      "keep_original"   => ["Errno::EACCES", "permission", "Permission denied"],
      "check_space"     => ["Errno::EROFS", "permission", "Read-only file system"],
      "verify"          => ["ArgumentError, 'surprise'", "error", "surprise"],
      "flush_directory" => nil
    }.compact.each do |step, (error, kind, words)|
      it "leaves the original alone when #{step} fails with #{error[/[\w:]+/]}" do
        expect_refusal(expect_untouched { start(failing(step, error)) }, "blue_hydra_db_convert_#{kind}", words, file)
      end
    end

    it "leaves the original alone when the copy cannot take its place" do
      patch = 'File.define_singleton_method(:rename) { |*| raise Errno::EACCES }'
      before = File.binread(file)
      expect_refusal(start(patch), "blue_hydra_db_convert_permission", "putting the converted copy in place")
      expect(File.binread(file)).to eq(before)
      expect(start.output).to include("OPENED 2")
      expect(Dir.children(dir)).to contain_exactly("blue_hydra.db", "blue_hydra.db.datamapper")
    end

    # Each damages the copy where the conversion would have gone wrong.
    ["UPDATE blue_hydra_devices SET le_mode = 0 WHERE id = 2",
     "UPDATE blue_hydra_devices SET name = 'other' WHERE id = 1",
     "UPDATE blue_hydra_devices SET updated_at = '2026-07-24 05:20:33.000000' WHERE id = 1",
     "UPDATE blue_hydra_sync_versions SET version = 'other'",
     "DELETE FROM blue_hydra_devices WHERE id = 2",
     "INSERT INTO blue_hydra_devices (uuid) VALUES ('extra')",
     "PRAGMA user_version = 0"].each do |sql|
      it "notices a wrong copy: #{sql}" do
        patch = "BlueHydra::DatabaseConverter.prepend(Module.new { def verify; db = SQLite3::Database.new(@copy); " \
                "db.execute(#{sql.inspect}); db.close; super; end })"
        expect_refusal(expect_untouched { start(patch) }, "blue_hydra_db_convert_error", "does not match the original")
      end
    end

    describe "for want of permission" do
      before do
        File.chmod(0o755, dir)
        File.chmod(0o644, file)
        File.chown(65534, 65534, dir, file) if Process.uid.zero?
      end

      after { File.chmod(0o755, dir) }

      it "works for the file's owner" do
        expect(start(ordinary: true).output).to include("OPENED 2")
      end

      { "an unreadable file" => [0o200, 0o755, "is not readable"],
        "a read-only file"   => [0o444, 0o755, "is not writable"],
        "a read-only directory" => [0o644, 0o555, "no permission to create files"] }.each do |what, (mode, dir_mode, words)|
        it "explains #{what}" do
          File.chmod(mode, file)
          File.chmod(dir_mode, dir)
          result = start(ordinary: true)
          key = mode == 0o200 ? "blue_hydra_db_permission" : "blue_hydra_db_convert_permission"
          expect_refusal(result, key, words, file, "running blue_hydra (")
          File.chmod(0o755, dir)
          File.chmod(0o644, file)
          expect(Dir.children(dir)).to eq(["blue_hydra.db"])
          expect(rows.first["le_mode"]).to eq("t")
        end
      end

      it "explains a file whose owner the copy cannot be given" do
        skip "needs root to make a file of another user" unless Process.uid.zero?
        File.chown(0, 65534, file)
        File.chmod(0o664, file)
        expect_refusal(expect_untouched { start(ordinary: true) }, "blue_hydra_db_convert_permission",
                       "giving the copy the original's owner", "the file's owner")
      end

      it "keeps the owner when root converts it" do
        skip "needs root" unless Process.uid.zero?
        start
        expect([File.stat(file).uid, File.stat(file).gid]).to eq([65534, 65534])
      end
    end
  end

  describe "versions" do
    def plan(where) = sqlite { |db| db.execute("EXPLAIN QUERY PLAN SELECT * FROM blue_hydra_devices WHERE #{where}").flatten.join(" ") }

    it "2 indexes address and uap_lap, in new, converted and version 1 databases" do
      start
      expect(plan("address = 'x' ORDER BY id")).to include("blue_hydra_devices_address")
      expect(plan("uap_lap = 'x' ORDER BY id")).to include("blue_hydra_devices_uap_lap")

      FileUtils.rm(file)
      datamapper_database
      start("BlueHydra::Database.singleton_class.prepend(Module.new { def upgrade(_); Process.kill(:KILL, Process.pid); sleep; end })")
      expect(version).to eq(1)
      expect(start.output).to include("OPENED 2")
      expect(version).to eq(2)
      expect(plan("address = 'x' ORDER BY id")).to include("blue_hydra_devices_address")
    end

    it "refuses a newer database and does not change it" do
      start
      sqlite { |db| db.execute("PRAGMA user_version = 99") }
      expect_refusal(expect_untouched { start }, "blue_hydra_db_version", "version 99", "Upgrade blue_hydra")
    end

    it "runs only the upgrades it needs, each once and all or nothing" do
      start
      sqlite { |db| db.execute("PRAGMA user_version = 101") }
      steps = "BlueHydra::Database.send(:remove_const, :VERSION); BlueHydra::Database::VERSION = 103; " \
              "BlueHydra::Database.send(:remove_const, :UPGRADES); BlueHydra::Database::UPGRADES = {" \
              "101 => ->(_) { raise 'ran again' }, " \
              "102 => ->(db) { db.run('CREATE TABLE two (x)') }, " \
              "103 => ->(db) { db.run('CREATE TABLE three (x)'); %s }}"
      expect(start(format(steps, "Process.kill(:KILL, Process.pid); sleep")).status.termsig).to eq(9)
      expect(version).to eq(102)
      expect(start(format(steps, "")).output).to include("OPENED 0")
      expect(version).to eq(103)
      expect(start(format(steps, "raise 'ran again'")).output).to include("OPENED 0")
    end
  end

  describe "a file that is not a database" do
    it "is moved aside, and the next start makes a new one" do
      File.write(file, "not a database " * 500)
      result = start
      expect(result.status.exitstatus).to eq(1)
      expect(result.event).to include("key" => "blue_hydra_db_corrupt")
      expect(File.read("#{file}.corrupt")).to start_with("not a database")
      expect(start.output).to include("OPENED 0")
    end

    it "is moved aside when only a later page is damaged" do
      datamapper_database(Array.new(300) { { "name" => "n" * 40 } })
      File.open(file, "r+b") { |io| io.seek(4096 * 20); io.write("\xff".b * 4096 * 3) }
      expect(start.event).to include("key" => "blue_hydra_db_corrupt")
    end

    it "opens a converted database in a directory it cannot write to" do
      start
      File.chown(65534, 65534, dir, file) if Process.uid.zero?
      File.chmod(0o555, dir)
      expect(start(ordinary: true).output).to include("OPENED 0")
    ensure
      File.chmod(0o755, dir)
    end

    it "is never what a converted database without permission is taken for" do
      start
      File.chown(65534, 65534, dir, file) if Process.uid.zero?
      File.chmod(0o400, file)
      expect_refusal(expect_untouched { start(ordinary: true) }, "blue_hydra_db_permission", "is not writable")
    end
  end
end
