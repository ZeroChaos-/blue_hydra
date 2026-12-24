# Core Libs
require 'pty'
require 'logger'
require 'json'
require 'open3'
require 'securerandom'
require 'zlib'
require 'yaml'
require 'fileutils'
require 'socket'
require 'timeout'
require 'set'
# IO#winsize / IO.console, used by CliUserInterface to size the display. A
# default gem, so it ships with ruby itself - nothing to install.
require 'io/console'

# Core Libs required by datamapper
require 'stringio'
# Gems required by datamapper
require 'bigdecimal'
# Gems
require 'dm-migrations'
require 'dm-timestamps'
require 'dm-validations'
require 'louis'

# Add to Load Path
$:.unshift(File.dirname(__FILE__))

# Required here rather than with the other blue_hydra/* files at the bottom:
# GattConfig.normalise runs inside the config-loading block below, which is
# evaluated as part of the module body, long before those requires. It is a
# pure module with no dependencies, so loading it this early is safe.
require 'blue_hydra/gatt_config'

# Helpful Errors to raise in specific cased.
class BluezNotReadyError < StandardError; end

# handed to Mgmt#on_controller_gone, and raised by every command held or sent
# afterwards, when an absent controller did not come back within
# Mgmt::CONTROLLER_RETURN_TIMEOUT. absent_seconds counts from the kernel's
# Index Removed for the controller, or, when none was seen, from the first
# command that found it absent.
#
# Not a StandardError, like SystemExit: on_controller_gone has already ended
# the process, so a best-effort `rescue => e` must not log it and carry on.
# Only the discovery thread rescues it, to end quietly.
class ControllerAbsentError < Exception
  attr_reader :absent_seconds

  def initialize(absent_seconds)
    @absent_seconds = absent_seconds
    super(format("controller absent for %.1fs", absent_seconds))
  end
end

class FailedThreadError < StandardError; end
class BtmonExitedError < StandardError; end

# raised by BlueHydra::Mgmt when the control socket keeps failing after a
# reopen+retry. Mgmt emits a notification event before raising this, so callers
# should treat it as already-reported and simply back off / recover.
class MgmtSocketError < StandardError; end

# Primary
module BlueHydra
  # 0.0.1 first stable verison
  # 0.0.2 timestamps, feedback loop for info scans, l2ping
  # 0.1.0 first working version with frozen models for Pwn Pulse
  # 1.0.0 many refactors, already in stable sensor release as per 1.7.2
  # 1.1.0 CUI, readability refactor, many small improvements
  # 1.1.1 Range monitoring based on TX power, OSS cleanup
  # 1.1.2 Add pulse reset
  # 1.2.0 drop status sync, restart will use a reset message to reset statuses if we miss both the original message and the daily changed syncs
  VERSION = '1.2.0'

  # Directory that holds the config, the logs and the database in place of the
  # usual ones, or nil. For a replay that must not touch the installed files:
  # the adapter is not read either. Set @@state_dir before requiring this file.
  def self.state_dir
    @@state_dir ||= nil
  end

  # Config file located in /etc/blue_hydra/blue_hydra.yml when installed system-wide
  # or in the local directory if run from a git checkout.
  CONFIG_FILE = if state_dir
              File.join(state_dir, "blue_hydra.yml")
            elsif ENV["BLUE_HYDRA"] == "test"
              File.expand_path('../../blue_hydra.yml', __FILE__)
            elsif Dir.exist?('/etc/blue_hydra')
              '/etc/blue_hydra/blue_hydra.yml'
            else
              File.expand_path('../../blue_hydra.yml', __FILE__)
            end

  # Default configuration values
  #
  # Note: "file" can also be set but has no default value
  DEFAULT_CONFIG = {
    "log_level"          => "info",
    "bt_device"          => "hci0",       # change for external ud100
    "ubertooth_index"    => "0",          # ubertooth device index
    "info_scan_rate"     => 600,          # seconds between info scans of a device (10 minutes)
    "btmon_log"          => false,        # if set will write used btmon output to a log file
    "btmon_rawlog"       => false,        # if set will write raw btmon output to a log file
    "file"               => false,        # if set will read from file, not hci dev
    "rssi_log"           => false,        # if set will log rssi
    "aggressive_rssi"    => false,        # if set will sync all rssi to pulse
    "ui_inc_filter_mode" => :disabled,    # default ui filter mode to start in
    "ui_inc_filter_mac"  => [],           # inclusive ui filter by mac
    "ui_inc_filter_prox" => [],           # inclusive ui filter by prox uuid / major /minor
    "ui_exc_filter_mac"  => [],           # exclude ui filter by mac
    "ui_exc_filter_prox" => [],           # exclude ui filter by prox uuid / major /minor
    "ignore_mac"         => [],           # completely ignore a mac address, both ui and db
    "signal_spitter"     => false,        # make raw signal strength api available on localhost:1124
    "chunker_debug"      => false,
    "le_connect_parallel" => 10,          # max simultaneous direct LE connects (private-address devices)
    # Attempt connects to devices that advertise themselves as non-connectable
    # (ADV_NONCONN_IND / ADV_SCAN_IND). Off by default because such a device
    # cannot accept a connection, so the attempt is a guaranteed failure that
    # costs a batch slot and discovery-off time: over a 47 hour run 733 of the
    # 1329 addresses we attempted had never once advertised as connectable.
    # Devices we have no advertising opinion on yet are still attempted; only a
    # device that has said "not connectable" and never said otherwise is skipped.
    # See BlueHydra::ConnectTracker.
    "connect_to_nonconnectable" => false,
    # GATT scanning: walk each connected LE device's GATT database over ATT on
    # the links the connect paths already raise. Validated by
    # BlueHydra::GattConfig in the config block below; a rejected value falls
    # back to its default with one warn line rather than stopping the sensor.
    "gatt_scan"          => true,         # read once at startup; false opens no ATT bearer
    "gatt_walk_timeout"  => 10,           # seconds per Walk (Walk_Bound), 1..60, Integer or Float
    "gatt_walk_parallel" => 3,            # Walks in flight at most, 1..8, Integer
    "gatt_read_all"      => true          # false reads only the identity characteristics
  }

  # Warnings produced while loading the config. No logger exists yet at that
  # point, so they are parked here and emitted at warn level right after
  # update_logger runs below, still at startup and before any thread starts.
  @@config_warnings = []

  # Create config file with defaults if missing or load and update.
  @@config = if File.exist?(CONFIG_FILE)
               new_config = YAML.load(File.read(CONFIG_FILE))
               #error checking
               # throw something in here to detect non-nil but bad values. such as using .is_a?(Array) for things
               # which we expect to be an array

               if new_config["info_scan_rate"]
                 # handle people putting in negative number by changing them to positive ones
                 new_config["info_scan_rate"] = new_config["info_scan_rate"].abs
                 # handle set non-sense low values to a sane minimum
                 if ( new_config["info_scan_rate"] < 45 && new_config["info_scan_rate"] != 0 )
                   new_config["info_scan_rate"] = 45
                 end
               end
               # GATT options: each rejected value becomes its default plus one
               # warning (Requirements 1.5, 1.6). Merging the normalised values
               # back means the file rewrite below carries the value in effect,
               # as it already does for the clamped info_scan_rate.
               gatt_values, @@config_warnings = GattConfig.normalise(new_config)
               new_config.merge!(gatt_values)
               #conversions
               new_config["ui_inc_filter_mac"].map{|mac|mac.upcase!} if new_config["ui_inc_filter_mac"]
               new_config["ui_inc_filter_prox"].map{|prox|prox.downcase!} if new_config["ui_inc_filter_prox"]
               new_config["ui_exc_filter_mac"].map{|emac|emac.upcase!} if new_config["ui_exc_filter_mac"]
               new_config["ui_exc_filter_prox"].map{|eprox|eprox.downcase!} if new_config["ui_exc_filter_prox"]
               new_config["ignore_mac"].map{|imac|imac.upcase!} if new_config["ignore_mac"]
               #migration
               (new_config["ui_inc_filter_mode"] = new_config["ui_filter_mode"]) if new_config["ui_filter_mode"]
               new_config.reject!{|k,v| v == nil}
               DEFAULT_CONFIG.merge(new_config)
             else
               DEFAULT_CONFIG
             end

  #remove keys we migrated away from
  @@config.keep_if{|k,_| DEFAULT_CONFIG.include?(k)}

  # update the config file with any new values not present, will leave
  # configured values intact but should allow users to pull code changes with
  # new config options and have them show up in the file after running
  File.write(CONFIG_FILE, @@config.to_yaml.gsub("---\n",''))

  # blue_hydra.log will be written to /var/log/blue_hydra if the path exists, or in the local directory
  LOGFILE = if state_dir
              File.join(state_dir, "blue_hydra.log")
            elsif ENV["BLUE_HYDRA"] == "test"
              File.expand_path('../../blue_hydra.log', __FILE__)
            elsif Dir.exist?('/var/log/blue_hydra')
              File.expand_path('/var/log/blue_hydra/blue_hydra.log', __FILE__)
            else
              File.expand_path('../../blue_hydra.log', __FILE__)
            end

  # override logger which does nothing
  class NilLogger
    # nil! :)
    def initialize;     end
    def level=(lvl);    end
    def fatal(msg);     end
    def error(msg);     end
    def warn(msg);      end
    def info(msg);      end
    def debug(msg);     end
    def formatter=(fm); end
  end

  def self.initialize_logger
    # set log level from config
    @@logger = if @@config["log_level"]
                 Logger.new(LOGFILE)
               else
                 NilLogger.new
               end
    @@logger.level = Logger::DEBUG
  end

  def self.update_logger
    @@logger.level = case @@config["log_level"]
                     when "fatal"
                       Logger::FATAL
                     when "error"
                       Logger::ERROR
                     when "warn"
                       Logger::WARN
                     when "info"
                       Logger::INFO
                     when "debug"
                       Logger::DEBUG
                     else
                       Logger::INFO
                     end
  end

  initialize_logger
  update_logger

  # Earliest point a logger with the configured level exists; nothing has
  # started a thread yet.
  @@config_warnings.each { |warning| @@logger.warn(warning) }

  # the RSSI log will only get used if the appropriate config value is set
  #
  # blue_hydra_rssi.log will be written to /var/log/blue_hydra if the path exists, or in the local directory
  RSSI_LOGFILE = if state_dir
              File.join(state_dir, "blue_hydra_rssi.log")
            elsif ENV["BLUE_HYDRA"] == "test"
              File.expand_path('../../blue_hydra_rssi.log', __FILE__)
            elsif Dir.exist?('/var/log/blue_hydra')
              File.expand_path('/var/log/blue_hydra/blue_hydra_rssi.log', __FILE__)
            else
              File.expand_path('../../blue_hydra_rssi.log', __FILE__)
            end

  @@rssi_logger = if @@config["log_level"]
                    Logger.new(RSSI_LOGFILE)
                  else
                    NilLogger.new
                  end
  @@rssi_logger.level = Logger::INFO

  # we dont want logger formatting here, the code defines what we want these
  # lines to be
  @@rssi_logger.formatter = proc {|s,d,p,m| "#{m}\n"}

  # the chunk log will only get used if the appropriate config value is set
  #
  # blue_hydra_chunk.log will be written to /var/log/blue_hydra if the path exists, or in the local directory
  CHUNK_LOGFILE = if state_dir
              File.join(state_dir, "blue_hydra_chunk.log")
            elsif ENV["BLUE_HYDRA"] == "test"
              File.expand_path('../../blue_hydra_chunk.log', __FILE__)
            elsif Dir.exist?('/var/log/blue_hydra')
              File.expand_path('/var/log/blue_hydra/blue_hydra_chunk.log', __FILE__)
            else
              File.expand_path('../../blue_hydra_chunk.log', __FILE__)
            end

  @@chunk_logger = if @@config["log_level"]
                    Logger.new(CHUNK_LOGFILE)
                  else
                    NilLogger.new
                  end
  @@chunk_logger.level = Logger::INFO

  # we dont want logger formatting here, the code defines what we want these
  # lines to be
  @@chunk_logger.formatter = proc {|s,d,p,m| "#{m}\n"}

  # expose the logger as a module function
  def logger
    @@logger
  end

  # expose the logger as a module function
  def rssi_logger
    @@rssi_logger
  end

  # expose the logger as a module function
  def chunk_logger
    @@chunk_logger
  end

  # expose the config as  module function
  def config
    @@config
  end

  # getter for daemon mode option
  def daemon_mode
    @@daemon_mode ||= false
  end

  # setter for daemon mode option
  def daemon_mode=(setting)
    @@daemon_mode = setting
  end

  # getter for fileapi  option
  def file_api
    @@file_api ||= false
  end

  # setter for file api option
  def file_api=(setting)
    @@file_api = setting
  end

  # getter for demo mode option
  def demo_mode
    @@demo_mode ||= false
  end

  # setter for demo mode option
  def demo_mode=(setting)
    @@demo_mode = setting
  end

  # getter for pulse option
  def pulse
    @@pulse ||= false
  end

  # setter for pulse mode option
  def pulse=(setting)
    @@pulse = setting
  end

  # setter/getter/better
  def pulse_debug
    @@pulse_debug ||= false
  end
  def pulse_debug=(setting)
    @@pulse_debug = setting
  end

  # getter for stream builder option
  def stream_builder
    @@stream_builder ||= false
  end

  # setter for stream builder option
  def stream_builder=(setting)
    @@stream_builder = setting
  end

  # getter for stream builder debug option
  def stream_builder_debug
    @@stream_builder_debug ||= false
  end

  # setter for stream builder debug option
  def stream_builder_debug=(setting)
    @@stream_builder_debug = setting
  end

  def no_db
    @@no_db ||= false
  end

  def no_db=(setting)
    @@no_db = setting
  end

  def signal_spitter
    @@signal_spitter ||= false
  end

  def signal_spitter=(setting)
    @@signal_spitter = setting
  end

  def info_scan
    if defined? @@info_scan
      return @@info_scan
    else
      return true
    end
  end

  def info_scan=(setting)
    @@info_scan = setting
  end

  # send_event is the base notification dispatcher. It fans an event out to
  # each notification service that is enabled. Pulse receives the event as-is.
  # Stream Builder receives it as a metric named after the event, with the
  # severity attached as a (low cardinality) dimension.
  #
  # The metric name comes from hash[:key], not from the positional key. Every
  # caller passes 'blue_hydra' positionally -- that is the event *type* Pulse
  # files under -- and puts the event identity in hash[:key]. Naming the metric
  # after the positional argument collapses every event Blue Hydra can raise into
  # a single "blue_hydra" metric, which cannot be alarmed on: a db corruption and
  # a disabled radio become indistinguishable. Events with no :key fall back to
  # the positional value.
  #
  # An event may carry :dimensions, an array of {"name"=>, "value"=>} hashes,
  # to be appended after severity. This exists because the metric name alone
  # cannot always identify what an event is about: report_transport reports the
  # same condition for BR/EDR and for LE, and put the transport only in the
  # human-readable title and message, which this path discards. Anything that
  # needs to be distinguished downstream has to be a dimension, not prose. Keep
  # the values low cardinality - they multiply the published time series.
  #
  # This is the only place the two services are invoked together: Pulse and
  # Stream Builder remain fully decoupled and never call each other.
  def send_event(key, hash)
    BlueHydra::Pulse.send_event(key, hash) if BlueHydra.pulse

    if BlueHydra.stream_builder || BlueHydra.stream_builder_debug
      dimensions = [{ "name" => "severity", "value" => hash[:severity].to_s }]
      dimensions.concat(hash[:dimensions]) if hash[:dimensions]
      BlueHydra::StreamBuilder.send_event(hash[:key] || key, 1, dimensions: dimensions)
    end
  end

  module_function :logger, :config, :daemon_mode, :daemon_mode=, :pulse,
                  :pulse=, :rssi_logger, :demo_mode, :demo_mode=,
                  :pulse_debug, :pulse_debug=, :no_db, :no_db=,
                  :signal_spitter, :signal_spitter=, :chunk_logger,
                  :info_scan, :info_scan=, :file_api, :file_api=,
                  :stream_builder, :stream_builder=,
                  :stream_builder_debug, :stream_builder_debug=, :send_event
end

# require the actual code
require 'blue_hydra/btmon_handler'
require 'blue_hydra/parser'
require 'blue_hydra/pulse'

# Stream Builder support is an optional add-on used when Blue Hydra runs as part
# of the Anemoi container platform. These files may not be shipped in every
# deployment, so we require them defensively: if any are missing we fall back to
# a no-op stub (mirroring the BlueHydra::Pulse stub) and keep running rather
# than dumping an unhandled LoadError backtrace or failing to start.
begin
  require 'blue_hydra/stream_builder_client'
  require 'blue_hydra/metrics_client'
  require 'blue_hydra/stream_builder'
rescue LoadError => e
  # Expected on the open source build, which ships only the stub. Log quietly
  # here (no stdout noise on every run) and fall back to the no-op stub. If a
  # user actually requests --stream-builder without the feature installed,
  # bin/blue_hydra warns them at that point.
  BlueHydra.logger.debug("Stream Builder support not installed, loading no-op stub: #{e.message}")
  require 'blue_hydra/stream_builder_stub'
end

require 'blue_hydra/chunker'
require 'blue_hydra/connect_tracker'
require 'blue_hydra/wake_signal'
require 'blue_hydra/wake_pipe'
require 'blue_hydra/ubertooth_survey'
require 'blue_hydra/mgmt'
require 'blue_hydra/hci_command'
require 'blue_hydra/l2ping'
require 'blue_hydra/le_connect'
require 'blue_hydra/local_identity'
require 'blue_hydra/controller_key'
# GATT scanning. Ordered so each file's own requires are already satisfied:
# gatt_walker needs mgmt and le_connect (above), gatt_scanner needs
# gatt_tracker and gatt_walker. gatt_config is required at the top of this file
# because the config block uses it.
require 'blue_hydra/att_codec'
require 'blue_hydra/att_server'
require 'blue_hydra/value_decoder'
require 'blue_hydra/uuid_names'
require 'blue_hydra/gatt_characteristics'
require 'blue_hydra/gatt_tracker'
require 'blue_hydra/gatt_walker'
require 'blue_hydra/gatt_scanner'
require 'blue_hydra/gatt_metrics'
require 'blue_hydra/runner'
require 'blue_hydra/command'
require 'blue_hydra/device'
require 'blue_hydra/sync_version'
require 'blue_hydra/screen'
require 'blue_hydra/cli_user_interface'
require 'blue_hydra/cli_user_interface_tracker'

# Here we enumerate the local hci adapter hardware address and make it
# available as an internal value

BlueHydra::EnumLocalAddr = Proc.new do
  # Read the adapter address from the kernel mgmt API (Read Controller
  # Information) instead of scraping `hciconfig` output. Returns an array
  # (possibly empty) to preserve the previous contract where callers take
  # .first.
  index = BlueHydra.config["bt_device"].to_s[/\d+/].to_i
  mgmt  = BlueHydra::Mgmt.new(index)
  begin
    address = mgmt.read_address
    address ? [address] : []
  ensure
    mgmt.close
  end
end

begin
  local_adapter_address = BlueHydra.state_dir ? BlueHydra::Mgmt::NO_ADDRESS : BlueHydra::EnumLocalAddr.call.first
  raise "no address for #{BlueHydra.config["bt_device"]}" if local_adapter_address.nil?
rescue
  if ENV["BLUE_HYDRA"] == "test"
    local_adapter_address = "JE:NK:IN:SJ:EN:KI"
    puts "Failed to find mac address for #{BlueHydra.config["bt_device"]}, faking for tests"
  else
    msg = "Unable to read the mac address from #{BlueHydra.config["bt_device"]}"
    BlueHydra.send_event("blue_hydra", {
      key:       'blue_hydra_bt_device_mac_read_error',
      title:     "Blue Hydra cant read mac from BT device #{BlueHydra.config["bt_device"]}",
      message:   msg,
      severity:  'FATAL'
    })
    BlueHydra.logger.error(msg)
    puts msg unless BlueHydra.daemon_mode
    exit 1
  end
end

BlueHydra::LOCAL_ADAPTER_ADDRESS = local_adapter_address

# set all String properties to have a default length of 255
DataMapper::Property::String.length(255)

DB_DIR           = '/etc/blue_hydra'
DB_NAME          = 'blue_hydra.db'
DB_PATH          = File.join(DB_DIR, DB_NAME)

# The database will be stored in /etc/blue_hydra/blue_hydra.db if we are installed
# system-wide.  Otherwise it will attempt to create a sqlite db whereever the run was initiated.
#
# When running the rspec tets the BLUE_HYDRA environmental value will be set to
# 'test' and all tests should run with an in-memory db.
#
# DB_FILE is nil for an in-memory db.
DB_FILE = if BlueHydra.state_dir
            File.join(BlueHydra.state_dir, DB_NAME)
          elsif ENV["BLUE_HYDRA"] == "test" || BlueHydra.no_db
            nil
          elsif Dir.exist?(DB_DIR)
            DB_PATH
          else
            DB_NAME
          end

db_path = DB_FILE ? "sqlite:#{DB_FILE}" : 'sqlite::memory:?cache=shared'

# create the db file
DataMapper.setup(:default, db_path)

def brains_to_floor
  # in the case of an invalid / blank/ corrupt DB file we will back up the old
  # file and then create a new db to proceed.
  db_file = DB_FILE
  unless db_file
    BlueHydra.logger.fatal("The in-memory database cannot be used.")
    puts("The in-memory database cannot be used.")
    exit 1
  end
  BlueHydra.logger.error("#{db_file} is not valid. Backing up to #{db_file}.corrupt and recreating...")
  BlueHydra.send_event("blue_hydra", {
    key:       'blue_hydra_db_corrupt',
    title:     'Blue Hydra DB Corrupt',
    message:   "#{db_file} is not valid. Backing up to #{db_file}.corrupt and recreating...",
    severity:  'ERROR'
  })
  File.rename(db_file, "#{db_file}.corrupt")   #=> 0
  BlueHydra.logger.fatal("Blue_Hydra needs to be restarted for this to take effect.")
  puts("Blue_Hydra needs to be restarted for this to take effect.")
  exit 1
  ## I really wish this works but it doesn't reopen the file and holds the handle on the renamed file
  #DataMapper.setup(:default, db_path)
  #DataMapper.auto_upgrade!
end

# DB Migration and upgrade logic
begin
  begin
    # Upgrade the db..
    # This requires a patched data_objects to work with ruby 3.2 and higher
    DataMapper.auto_upgrade!
  rescue DataObjects::ConnectionError
    brains_to_floor
  rescue NameError
    BlueHydra.logger.fatal("data_objects, part of datamapper, is not compatible with your version of ruby")
    BlueHydra.logger.fatal("A patch is availble here: https://pentoo.org/~zero/data_objects-fixnum2integer.patch")
    puts("data_objects, part of datamapper, is not compatible with your version of ruby")
    puts("A patch is availble here: https://pentoo.org/~zero/data_objects-fixnum2integer.patch")
    exit 1
  end

  #okay, database doesn't appear corrupt at first glance, but let's try a little bit harder...
  we_cool = DataMapper.repository.adapter.select('PRAGMA integrity_check')
  unless we_cool == ["ok"]
    brains_to_floor
  end

  DataMapper.finalize

  # massive speed up of sqlite by using in memory journal, this results in an
  # increased potential of corrupted DBs so the above code is used to recover
  # from that.
  DataMapper.repository.adapter.select('PRAGMA synchronous = OFF')
  DataMapper.repository.adapter.select('PRAGMA journal_mode = MEMORY')
rescue => e
  BlueHydra.logger.error("#{e.class}: #{e.message}")
  log_message = ""
  e.backtrace.each do |line|
    BlueHydra.logger.error(line)
    log_message << line
  end
  BlueHydra.send_event("blue_hydra", {
    key:       'blue_hydra_db_error',
    title:     'Blue Hydra Encountered DB Migration Error',
    message:   log_message,
    severity:  'FATAL'
  })
  exit 1
end

if BlueHydra::SyncVersion.count == 0
  BlueHydra::SyncVersion.new.save
end

BlueHydra::SYNC_VERSION = BlueHydra::SyncVersion.first.version
