module BlueHydra
  # This class is responsible for generating the CLI user interface views. Its
  # a bit crusty and probably could stand for a loving refactor someday.
  #
  # Someday soon...
  class CliUserInterface
    attr_accessor :runner, :cui_timeout, :l2ping_threshold

    # Seconds since a device's last sighting after which it leaves the device
    # table. Shared with Runner#prune_cui_status, which deletes expired rows
    # from the live structure on the parser thread, so the display's filter and
    # the structure's prune agree on what "expired" means.
    CUI_TIMEOUT = 300

    # When we initialize this CUI we pass the runner which allows us to pull
    # information about the threads and queues for our own purposes
    def initialize(runner, cui_timeout = CUI_TIMEOUT)
      @runner = runner
      @cui_timeout = cui_timeout
      @l2ping_threshold = (@cui_timeout - 45)
      @screen = BlueHydra::Screen.new
    end

    # The display snapshot of the device table: a private copy of the runner's
    # cui_status with expired rows left out and the display-only :_seen cell
    # computed in. Both render_cui and api_loop read the table through this.
    #
    # The parser thread is the table's only writer (Requirement 13.15): it
    # creates and updates rows, applies GATT names, and deletes expired rows in
    # Runner#prune_cui_status. This method is the readers' view (Requirement
    # 13.16) and writes nothing. It used to prune the live Hash itself from the
    # CUI thread, which could delete a row while update_cui_status was midway
    # through its statements on that row; and api_loop's JSON.generate used to
    # iterate the live Hash while the parser thread inserted ("can't add a new
    # key into hash during iteration").
    #
    # No mutex: the whole-Hash dup and each row dup are single C-level copies
    # that run atomically under the GVL, so neither iterates the live Hash in
    # Ruby code while the parser thread inserts. Everything after them touches
    # only the copy.
    #
    # Because the structural deletion now runs on the parser thread's cadence
    # (at most once per 60 s, after a chunk), the display must filter for
    # itself to show only devices seen within the timeout; otherwise a row
    # could linger on screen for up to a minute past its expiry. A row with no
    # :last_seen yet (update_cui_status creates the row before it fills that
    # cell) is kept, and gets no :_seen.
    def cui_status
      now  = Time.now.to_i
      rows = @runner.cui_status.dup.transform_values(&:dup)

      unless BlueHydra.config["file"]
        cutoff = now - cui_timeout
        rows.reject! { |_uuid, row| row[:last_seen] && row[:last_seen] < cutoff }
      end

      rows.each_value do |row|
        row[:_seen] = " +#{now - row[:last_seen]}s" if row[:last_seen]
      end

      rows
    end

    # the following methods are simply alliasing data to be passed through from
    # the actual runner class
    def scanner_status
      @runner.scanner_status
    end

    def ubertooth_thread
      @runner.ubertooth_thread
    end

    def result_queue
      @runner.result_queue
    end

    def info_scan_queue
      if BlueHydra.info_scan && BlueHydra.config["info_scan_rate"].to_i != 0
        return @runner.info_scan_queue.length
      else
        return "disabled"
      end
    end

    def l2ping_queue
      @runner.l2ping_queue
    end

    def query_history
      @runner.query_history
    end

    # First-line label naming the transports actually being discovered, e.g.
    # "BREDR+LE devices seen in last 300s".
    #
    # A controller with LE supported but switched off can only ever report
    # classic devices, and from the table alone that looks like a quiet room
    # rather than a half-blind sensor. Naming the transports puts it in front of
    # an interactive user the way the log line and event do for everyone else.
    #
    # Falls back to the original wording while the transports are still unknown
    # (the discovery thread determines them at startup, so the first paint or two
    # can land before that).
    def devices_seen_label
      transports = @runner.listening_mgmt&.enabled_transports
      return "Devices Seen in last #{cui_timeout}s" if transports.nil?
      return "NO TRANSPORT ENABLED, nothing can be discovered" if transports.empty?
      "#{transports.join('+')} devices seen in last #{cui_timeout}s"
    end

    def stop!
      @screen.note("Exiting.......")
      # Request the same graceful shutdown as Ctrl-C instead of exiting here.
      # SIGINT sets the main loop's `done` flag; the main thread then breaks its
      # work loop and runs runner.stop in its ensure. Cleanup MUST run on the
      # main thread because runner.stop kills this cui_thread partway through
      # (so we can't call it from here), and this yields a clean exit status 0
      # (a bare `exit` from here exits 7 via bin/blue_hydra's `exit_status ||= 7`).
      Process.kill("INT", Process.pid)
    end

    # This is the message that gets printed before starting the CUI. It waits
    # til the user hits [Enter] before returning
    def help_message
      puts "\e[H\e[2J"

      msg =  <<HELP
Welcome to \e[34;1mBlue Hydra\e[0m

This will display live information about Bluetooth devices seen in the area.
Devices in this display will time out after #{cui_timeout}s but will still be
available in the BlueHydra Database or synced to pulse if you chose that
option.  #{ BlueHydra.config["file"] ? "\n\nReading data from " + BlueHydra.config["file"]  + '.' : '' }

The "VERS" column in the following table shows mode and version if available.
        CL/BR = Classic mode
        CL4.0 = Classic mode, version 4.0
        BTLE = Bluetooth Low Energy mode
        LE4.1 = Bluetooth Low Energy mode, version 4.1

The "RANGE" column shows distance in meters from the device if known.

Press "f" to change filter mode to the next setting
Press "F" to change filter mode to the previous setting
Press "s" to change sort to the next column to the right
Press "S" to change sort to the next column to the left
Press "r" to reverse the sort order
Press "c" to change the column set
Press "q" to exit

HELP

      if !BlueHydra.config["ignore_mac"].empty?
        msg << "Currently ignoring #{BlueHydra.config["ignore_mac"]}\n\n"
      end
      if !BlueHydra.config["ui_exc_filter_mac"].empty?
        msg << "Currently ui excluding #{BlueHydra.config["ui_exc_filter_mac"]}\n\n"
      end
      if !BlueHydra.config["ui_exc_filter_prox"].empty?
        msg << "Currently ui excluding #{BlueHydra.config["ui_exc_filter_prox"]}\n\n"
      end
      msg << "press [Enter] key to continue...."

      puts msg

      $stdin.gets.chomp
    end

    # Rows and columns of the controlling terminal, which render_cui fits the
    # table to.
    #
    # Read straight off the tty with io/console (a TIOCGWINSZ ioctl) rather than
    # shelling out to `tput lines`. That drops an external binary (ncurses, not
    # present on a bare Alpine image, and a missing tput raised an unrescued
    # Errno::ENOENT here), the TERM/terminfo dependency, and the fork - which is
    # what the old Errno::ENOMEM rescue on this call existed to catch.
    #
    # Deliberately fatal rather than falling back to a default size (io/console
    # ships IO.console_size for that): the CUI is only started for an
    # interactive run - start_cui_thread is skipped in daemon mode - so no
    # console here means the invocation is wrong, and guessing 80x25 would
    # silently render an arbitrarily truncated device table. Note that `exit`
    # from this (non-main) thread does terminate the process.
    def terminal_size
      console = IO.console
      if console.nil?
        message = "BlueHydra could not determine the terminal size: no console " \
                  "is attached to this process. The CLI UI needs a terminal - " \
                  "run blue_hydra from an interactive shell (for a container, " \
                  "give it a tty, e.g. `docker run -it` / `docker exec -it`), " \
                  "or use --daemonize to run without the UI."
        BlueHydra.logger.fatal(message)
        $stderr.puts(message)
        exit 1
      end

      console.winsize
    end

    # Seconds between redraws with no key pressed. The table shows ages in
    # seconds, so it changes without any event.
    REDRAW_INTERVAL = 1

    # Least pause (seconds) between passes, so that nothing readable at once,
    # held keys included, can spin the loop.
    HOT_LOOP_PAUSE = 0.1

    # Run the block with +input+ delivering each key as it is pressed, unechoed,
    # and put the terminal back afterwards. intr: true keeps Ctrl-C and output
    # processing working.
    def with_keyboard(input, &block)
      input.tty? ? input.raw(intr: true, &block) : yield(input)
    end

    # Wait for a key, a resize or the next redraw. Returns the key, nil if there
    # was none, or :closed when +input+ has ended.
    def next_key(input, resize)
      ready, = IO.select([input, resize.io].compact, nil, nil, REDRAW_INTERVAL)
      return nil unless ready
      resize.clear if ready.include?(resize.io)
      return nil unless input && ready.include?(input)
      key = input.read_nonblock(1, exception: false)
      key == :wait_readable ? nil : key || :closed
    rescue SystemCallError, IOError
      :closed
    end

    # the main work loop which prints the actual data to screen
    def cui_loop(input = STDIN)
      with_keyboard(input) { draw_loop(input) }
    ensure
      @screen.finish
    end

    def draw_loop(keyboard)
      paused        = false
      sort        ||= :_seen # default sort attribute
      filter_mode   = BlueHydra.config["ui_inc_filter_mode"]
      order       ||= "ascending" #default sort order

      # set default printable keys, aka column headers
      printable_keys ||= [
        :_seen, :vers, :address, :rssi, :name, :manuf, :type, :range
      ]

      #set default minimum set of sortable keys
      sortable_keys ||= [
        :last_seen, :vers, :address, :rssi
      ]

      #set default for filter modes
      filter_modes ||= [
        :hilight, :exclusive, :disabled
      ]

      unless filter_modes.include?(filter_mode)
        filter_mode = :disabled
      end

      # if we are in debug mode we will also print the UUID so we can figure
      # out what record is being displayed in the DB
      if BlueHydra.config["log_level"] == 'debug'
        unless printable_keys.include?(:uuid)
          printable_keys.unshift :uuid
        end
      end

      resize = BlueHydra::WakePipe.new
      trap("SIGWINCH") { resize.ring }

      input = nil
      loop do
        # handle the input character
        case
        when " " == input
          if paused
            paused = false
            @screen.note(nil)
          else
            paused = true
            @screen.note("*** paused ***")
          end
        when ["q","Q"].include?(input) # bail out yo
          stop!
        when input == "f" # change filter mode forward
          if filter_mode == filter_modes.last
            # if current key is last key we just rotate back to the first key
            filter_mode = filter_modes.first

          elsif filter_modes.include?(filter_mode)
            # increment the index of the key used to go to the filter mode
            filter_mode = filter_modes[filter_modes.index(filter_mode) + 1]
          else
            # default filter_mode
            filter_mode = :hilight
          end
        when input == "F" # change filter mode backward
          if filter_mode == filter_modes.first
            # if current key is first key we just rotate back to the last key
            filter_mode = filter_modes.last

          elsif filter_modes.include?(filter_mode)
            # increment the index of the key used to go to the filter mode
            filter_mode = filter_modes[filter_modes.index(filter_mode) - 1]
          else
            # default filter mode
            filter_mode = :hilight
          end
        when input == "s" # change key used for sorting moving left to right
          if sort == sortable_keys.last
            # if current key is last key we just rotate back to the first key
            sort = sortable_keys.first

          elsif sortable_keys.include?(sort)
            # if the key we are sorting on is included (ie columns haven't
            # changed) increment the index of the key used to go to the
            # next column for sorting
            sort = sortable_keys[sortable_keys.index(sort) + 1]
          else
            # TODO is this needed with below?
            # default sort order
            sort = :_seen
          end
        when input == "S" # change key used for sorting moving right to left
          if sort == sortable_keys.first
            # if current key is first key we just rotate back to the last key
            sort = sortable_keys.last

          elsif sortable_keys.include?(sort)
            # if the key we are sorting on is included (ie columns haven't
            # changed) increment the index of the key used to go to the
            # next column for sorting
            sort = sortable_keys[sortable_keys.index(sort) - 1]
          else
            # TODO is this needed with below?
            # default sort order
            sort = :_seen
          end
        when ["r","R"].include?(input) # toggle sort order
          if order == "ascending"
            order = "descending"
          elsif order == "descending"
            order = "ascending"
          end
        when input == "c" # toggle alternate keys
          if printable_keys.include?(:le_proximity_uuid)
            [
              :le_proximity_uuid,
              :le_major_num,
              :le_minor_num
            ].each {|k| printable_keys.delete(k)}
            printable_keys += [ :company, :le_company_data ]
          elsif printable_keys.include?(:company)
            [
              :company,
              :le_company_data
            ].each {|k| printable_keys.delete(k)}
          else
            printable_keys += [
              :le_proximity_uuid, :le_major_num, :le_minor_num
            ]
          end
        end

        @screen.repaint if input.is_a?(String)

        # render the cui with and get back list of currently sortable keys for
        # next iteration of loop
        unless paused
          sortable_keys = render_cui(*terminal_size,sort,order,printable_keys,filter_mode)
        end
        if sortable_keys.nil? || !sortable_keys.include?(sort)
          # if we have remove the column we were sorting on
          # reset the sort order to the default
          sort = :_seen
        end

        sleep HOT_LOOP_PAUSE
        input = next_key(keyboard, resize)
        keyboard = nil if input == :closed
      end
    end

    SHORT_TITLES = { le_major_num: :major, le_minor_num: :minor }.freeze

    # Free text columns, narrowed when the table is wider than the terminal.
    SHRINKABLE_KEYS = [:name, :manuf, :type, :company, :le_company_data]

    # Narrow the widest free text columns in +widths+ until the table fits or
    # each is down to its title.
    def fit_columns(keys, titles, widths, max_width)
      return unless max_width.positive?
      least  = keys.zip(titles).to_h { |key, title| [key, title.rstrip.length] }
      excess = keys.sum { |key| widths[key] } + 3 * (keys.size - 1) - max_width
      while excess > 0
        widest = (keys & SHRINKABLE_KEYS).select { |key| widths[key] > least[key] }.max_by { |key| widths[key] }
        return unless widest
        widths[widest] -= 1
        excess -= 1
      end
    end

    def clip(line, max_width)
      max_width.positive? ? line[0, max_width] : line
    end

    # A device chooses its own name, so it may hold newlines or escapes.
    def cell(value, width)
      value.to_s.gsub(/[[:cntrl:]]/, ".")[0, width]
    end

    def word_wrap(text, width)
      text.scan(/\S.{0,#{width - 1}}(?=\s|\z)|\S{#{width}}/)
    end

    # A block across the top of the screen while the adapters do not match.
    def mismatch_block(status, max_width)
      inner = [(max_width.positive? ? [max_width, 78].min : 78) - 6, 1].max
      rows  = BlueHydra::SignalCompare.warning_lines(status).flat_map { |line| word_wrap(line, inner) }
      return "" if rows.empty?
      edge = "!" * (inner + 6)
      [edge, *rows.map { |row| "!! #{row.ljust(inner)} !!" }, edge].map { |row| "\e[41;37;1m#{row}\e[0m\n" }.join
    end

    def adapter_comparison(status)
      return "Comparing adapters: nothing to compare with --no-info" unless BlueHydra.info_scan
      return "Comparing adapters: #{status.devices} of #{BlueHydra::SignalCompare::ENOUGH} devices" if status.difference.nil?
      listener, connector = BlueHydra.config.values_at("bt_device", "bt_connect_device")
      apart = status.difference.round
      heard = apart.zero? ? "as well as" : "#{apart.abs} dB #{apart.negative? ? 'weaker' : 'stronger'} than"
      "Comparing adapters: #{listener} hears devices #{heard} #{connector}#{' (roughly, different models)' if BlueHydra::SignalCompare.rough}"
    end

    # Break each line of +text+ where the terminal would, colours not counted.
    def wrap_lines(text, max_width)
      return text unless max_width.positive?
      text.gsub(/(?:(?:\e\[[0-9;]*m)*[^\e\n]){#{max_width}}(?=(?:\e\[[0-9;]*m)*[^\e\n])/) { |line| "#{line}\n" }
    end

    # this method gets called over and over in the cui loop to print the data
    # table as json to a file for a web interface.  Someone thought this was a good idea.
    #
    # The JSON is generated from the display snapshot (cui_status), never from
    # the runner's live table, so this thread writes nothing into cui_status and
    # never iterates it while the parser thread inserts. Every row therefore
    # carries _seen; before, it appeared only when a CUI render had happened to
    # write it into the live row.
    def api_loop
      begin
        loop do
          File.write("/dev/shm/blue_hydra.json", JSON.generate(cui_status))
          unless BlueHydra.config["file"]
            File.write("/dev/shm/blue_hydra_internal.json", JSON.generate(
              {processing_speed: "#{@runner.processing_speed.round}/s",
               db_stunned: @runner.stunned,
               result_queue: @runner.results_waiting,
               info_scan_queue: info_scan_queue,
               l2ping_queue: l2ping_queue.length,
              })
            )
          end
          sleep 1
        end
      rescue => e
        BlueHydra.logger.error("API thread #{e.message}")
        e.backtrace.each do |x|
          BlueHydra.logger.error("#{x}")
        end
        BlueHydra.send_event("blue_hydra",
        {key: 'blue_hydra_cui_thread_error',
        title: 'Blue Hydras api Thread Encountered An Error',
        message: "#{e.message}",
        severity: 'ERROR'
        })
      end
    end

    # this method gets called over and over in the cui loop to print the data
    # table
    #
    # == Parameters:
    #   max_height ::
    #     integer value for height of output terminal
    #   max_width ::
    #     integer value for width of output terminal, 0 if it does not say
    #   sort ::
    #      symbol key to indicate what attribute table should be sorted on
    #   order ::
    #     symbol key to determine if we should reverse the sort order from asc
    #     to desc
    #   printable_keys ::
    #     list of keys to be printed as table headers
    def render_cui(max_height,max_width,sort,order,printable_keys,filter_mode)
      begin

        # one display snapshot per render (see cui_status): everything below
        # reads rows and never touches the runner's live table
        rows = cui_status

        # skip if we are reading from a file
        unless BlueHydra.config["file"]
          # percentage of time the controller is actually scanning (discovery
          # on) vs stopped for a connect / info / l2ping window. Sourced from the
          # mgmt kernel Discovering events.
          if @runner.listening_mgmt
            scanning_pct = "#{@runner.listening_mgmt.scanning_percentage.round}%"
          else
            scanning_pct = "not started"
          end

          # check status of ubertooth
          if scanner_status[:ubertooth]
            if scanner_status[:ubertooth].class == Integer
              ubertooth_time = Time.now.to_i - scanner_status[:ubertooth]
            else
              ubertooth_time = scanner_status[:ubertooth]
            end
          else
            ubertooth_time = "Starting detection..."
          end
        end

        # pbuff is the print buffer we build up to write to the screen, each
        # time we append lines to pbuff we need to increment the lines count
        # so that we know how many lines we are trying to output.
        comparison = BlueHydra::SignalCompare.status if BlueHydra.config["bt_connect_device"]
        pbuff = +""
        pbuff << mismatch_block(comparison, max_width) if comparison
        lines = 1

        # first line, blue hydra wrapped in blue
        pbuff << "\e[34;1mBlue Hydra\e[0m : "
        # unless we are reading from a file we will ad this to the first line
        if BlueHydra.config["file"]
          pbuff << "Reading data from " + BlueHydra.config["file"]
        else
          pbuff << devices_seen_label
        end
        pbuff << ", processing_speed: #{@runner.processing_speed.round}/s, DB Stunned: #{@runner.stunned}"
        pbuff << "\n"
        lines += 1

        # second line, information about runner queues to help determine if we
        # have a backlog. backlogs mean that the data being displayed may be
        # delayed
        pbuff << "Queue status: result_queue: #{@runner.results_waiting}, info_scan_queue: #{info_scan_queue}, l2ping_queue: #{l2ping_queue.length}\n"
        lines += 1

        # unless we are reading from a file we add a line with information
        # about the status of the discovery and ubertooth timers from the
        # runner
        unless BlueHydra.config["file"]
          pbuff <<  "Scanning uptime: #{scanning_pct}, Ubertooth status: #{ubertooth_time}, Filter mode: #{filter_mode}\n"
          lines += 1
          BlueHydra::Adapters.notices.each do |notice|
            word_wrap(notice, max_width.positive? ? max_width : 200).each { |row| pbuff << "\e[31;1m#{row}\e[0m\n" }
          end
          pbuff << adapter_comparison(comparison) << "\n" if comparison
        end

        # when debugging, add a line below the discovery status showing the
        # chunker health counters so chunking problems are visible live
        if BlueHydra.config["log_level"] == 'debug'
          pbuff << "Chunker: multi-address-line: #{BlueHydra::CliUserInterfaceTracker.multi_address_chunk_count}, " \
                   "multiple-unique-address: #{BlueHydra::CliUserInterfaceTracker.multi_unique_address_chunk_count}, " \
                   "zero-address: #{BlueHydra::CliUserInterfaceTracker.zero_address_chunk_count}, " \
                   "truncation-detected: #{BlueHydra::CliUserInterfaceTracker.truncation_detected_count}, " \
                   "handle-mapped: #{BlueHydra::CliUserInterfaceTracker.handle_mapped_count}, " \
                   "handle-unmapped: #{BlueHydra::CliUserInterfaceTracker.handle_unmapped_count}\n"
          lines += 1
          # Every add should end up in exactly one of connected / failed /
          # timeout / lost, so added == connected + failed + timeout + lost is
          # the invariant to watch. connected counts EVENTS though, and the kernel re-connects a
          # device on every advertisement until it is removed, so a handful of
          # chatty devices can push it above added on its own.
          pbuff << "Auto-connect: added: #{BlueHydra::CliUserInterfaceTracker.auto_connect_added_count}, " \
                   "connected: #{BlueHydra::CliUserInterfaceTracker.auto_connect_connected_count}, " \
                   "failed: #{BlueHydra::CliUserInterfaceTracker.auto_connect_failed_count}, " \
                   "timeout: #{BlueHydra::CliUserInterfaceTracker.auto_connect_timeout_count}, " \
                   "lost: #{BlueHydra::CliUserInterfaceTracker.auto_connect_lost_count}, " \
                   "add-err: #{BlueHydra::CliUserInterfaceTracker.auto_connect_add_failed_count}\n"
          lines += 1
          # Private-address devices, which the kernel auto-connect list refuses -
          # we connect to those ourselves. Usually the larger population.
          # Discovery re-arm health; how to read the counters is in AGENTS.md.
          if (mgmt = runner.listening_mgmt)
            pbuff << "Discovery re-arm: issued: #{mgmt.rearm_count}, " \
                     "rate-limited: #{mgmt.rearm_skipped_count}, " \
                     "owed-sent: #{mgmt.rearm_owed_count}, " \
                     "watchdog: #{mgmt.rearm_watchdog_count}, " \
                     "refused: #{mgmt.rearm_failed_count}, " \
                     "off-for: #{'%.1f' % mgmt.discovery_off_for}s\n"
            lines += 1
            # drops one ahead of restored means the controller is absent right
            # now and its commands are being held.
            [["Controller", mgmt], ["Connecting controller", (runner.mgmt unless runner.mgmt.equal?(mgmt))]].each do |label, one|
              next unless one
              pbuff << "#{label}: drops: #{one.controller_drop_count}, restored: #{one.controller_generation}, " \
                       "power-on-ignored: #{one.power_on_ignored_count}\n"
              lines += 1
            end
          end
          pbuff << "Messages dropped: " +
                   [:btmon, (:btmon_connector if BlueHydra.config["bt_connect_device"]), :mgmt, :hci].compact.map { |name| "#{name}: #{BlueHydra::SocketQueue.drops(name) || 'unknown'}" }.join(", ") + "\n"
          lines += 1
          # conn-limit sits here and not on the GATT line: EMLINK is the local
          # controller refusing a direct connect for want of a link slot, a
          # Direct_Connect_Path outcome, even though held GATT Walks are the
          # usual reason the slots are gone.
          pbuff << "Direct LE: connected: #{BlueHydra::CliUserInterfaceTracker.le_direct_connected_count}, " \
                   "unreachable: #{BlueHydra::CliUserInterfaceTracker.le_direct_failed_count}, " \
                   "error: #{BlueHydra::CliUserInterfaceTracker.le_direct_error_count}, " \
                   "abandoned: #{BlueHydra::CliUserInterfaceTracker.le_direct_abandoned_count}, " \
                   "conn-limit: #{BlueHydra::CliUserInterfaceTracker.le_direct_conn_limit_count}, " \
                   "passed-over: #{BlueHydra::CliUserInterfaceTracker.le_direct_passed_over_count}, " \
                   "dropped: #{BlueHydra::CliUserInterfaceTracker.le_direct_dropped_count}, " \
                   "queued: #{runner.le_direct_pending ? runner.le_direct_pending.size : 0}\n"
          lines += 1
          # GATT walk health, in GattScanner::COUNTERS order so the line reads
          # the same as the invariant: attempted == in-flight + the outcome
          # counters. No scanner (gatt_scan false, or a runner that has not
          # grown the accessor) renders all zeros rather than dropping the line,
          # so the Device_Validation scripts always find it. name-unknown is the
          # Uuid_Formatter's, not the scanner's, hence read from UuidNames.
          scanner  = runner.respond_to?(:gatt_scanner) && runner.gatt_scanner
          counters = scanner ? scanner.counters : BlueHydra::GattScanner::ZERO_COUNTERS
          pbuff << "GATT: " +
                   BlueHydra::GattScanner::COUNTERS.map { |name| "#{name}: #{counters[name]}" }.join(", ") +
                   ", name-unknown: #{BlueHydra::UuidNames.name_unknown_count}\n"
          lines += 1
          # asked: connections wanted for it, repeats: how many of ok were not
          # the device's first, failed: strikes against it, given
          # up: devices past the limit. gone is LE devices not seen for a while
          # when their turn came.
          pbuff << "Requests: " +
                   BlueHydra::ConnectTracker.counters.map { |request, n|
                     "#{request} asked: #{n[:asked]} ok: #{n[:succeeded]} repeats: #{n[:repeats]} failed: #{n[:failed]} given-up: #{n[:given_up]}" +
                       (n[:not_due] ? " not-due: #{n[:not_due]}" : "")
                   }.join(", ") + ", gone: #{BlueHydra::CliUserInterfaceTracker.le_gone_count}\n"
          lines += 1
        end

        # the lines above are left to wrap in a narrow terminal, to keep every
        # counter readable
        pbuff = wrap_lines(pbuff, max_width)
        lines = pbuff.count("\n") + 1

        # initialize a hash to track column widths, default value is 0
        max_lengths = Hash.new(0)

        # guide for how we should justify (left / right), default is left so
        # really only adding overrides at this point.
        justifications = {
          _seen: :right,
          rssi:  :right,
          range: :right
        }

        # nothing to do if the snapshot is empty (no devices or all expired)
        unless rows.empty?

          # for each of the values we need to
          rows.values.each do |hsh|
            # :_seen is already in the snapshot row (cui_status computes it)
            # loop through the keys and figure out what the max value for the
            # width of the column is. This includes the length of the actual
            # header key itself
            printable_keys.each do |key|
              key_length = SHORT_TITLES.fetch(key, key).length
              if v = hsh[key].to_s
                if v.length > max_lengths[key]
                  if v.length > key_length
                    max_lengths[key] = v.length
                  else
                    max_lengths[key] = key_length
                  end
                end
              end
            end
          end

          # select the keys which have some value greater than 0
          keys = printable_keys.select{|k| max_lengths[k] > 0}

          # reusable proc for formatting the keys
          prettify_key = Proc.new do |key|

            # shorten some names
            k = SHORT_TITLES.fetch(key, key)

            # upcase the key
            k = k.upcase

            # if the key is the same as the sort value we need to add an
            # indicator and also determine if the values are sorted ascending
            # (^) or descending (v)
            if key == sort

              # determine order and add the sort indicator to the key
              z = order == "ascending" ? "^" : "v"
              k = "#{k} #{z}"

              # expand max length for the key column if adding the sort
              # indicator makes the key length greater than the current
              # tracked length for the column width
              if k.length > max_lengths[key]
                max_lengths[key] = k.length
              end
            end

            # replace underscores with spaces and left justify
            k.to_s.ljust(max_lengths[key]).gsub("_"," ")
          end

          # map across the keys and use the pretify key to clean up the key
          # before joining with | characters to create the header row
          titles = keys.map{|k| prettify_key.call(k)}
          fit_columns(keys, titles, max_lengths, max_width)
          header = keys.zip(titles).map{|k, title| title[0, max_lengths[k]]}.join(' | ')

          # underline and add to pbuff
          pbuff << "\e[0;4m#{clip(header, max_width)}\e[0m\n"
          lines += 1

          # customize some of the sort options to handle integer values
          # which may be string wrapped in strange ways
          d = rows.values.sort_by do |x|
            if sort == :rssi || sort == :_seen
              x[sort].to_s.strip.to_i
            elsif sort == :range
              x[sort].strip.to_f rescue 2**256
            else
              # default sort is alpha sort
              x[sort].to_s
            end
          end

          # rssi values are neg numbers and so we want to just go ahead and
          # reverse the sort to beging by default
          if sort == :rssi
            d.reverse!
          end

          # if order is reverse we should go ahead and reverse the table data
          if order == "descending"
            d.reverse!
          end

          # iterate across the sorted data
          d.each do |data|

            #here we handle exclude filters
            if BlueHydra.config["ui_exc_filter_mac"].include?(data[:address])
              next
            end
            if BlueHydra.config["ui_exc_filter_prox"].include?("#{data[:le_proximity_uuid]}-#{data[:le_major_num]}-#{data[:le_minor_num]}")
              next
            end

            #here we handle inc filter/hilight control
            hilight = "0"
            unless filter_mode == :disabled
              skip_data = true
              if BlueHydra.config["ui_inc_filter_mac"].empty? && BlueHydra.config["ui_inc_filter_prox"].empty?
                skip_data = false
              else
                if BlueHydra.config["ui_inc_filter_mac"].include?(data[:address])
                  skip_data = false
                  hilight = "7" if filter_mode == :hilight
                elsif BlueHydra.config["ui_inc_filter_prox"].include?("#{data[:le_proximity_uuid]}-#{data[:le_major_num]}-#{data[:le_minor_num]}")
                  skip_data = false
                  hilight = "7" if filter_mode == :hilight
                end
              end
              next if ( skip_data && filter_mode == :exclusive )
            end

            #prevent classic devices from expiring by forcing them onto the l2ping queue
            unless BlueHydra.config["file"]
              # a snapshot row may not have :last_seen yet (see cui_status);
              # it cannot be stale, so skip it rather than compare nil
              if data[:vers] =~ /cl/i && data[:last_seen]
                ping_time = (Time.now.to_i - l2ping_threshold)
                query_history[data[:address]] ||= {}
                if (query_history[data[:address]][:l2ping].to_i < ping_time) && (data[:last_seen] < ping_time)
                  l2ping_queue.push({
                    command: :l2ping,
                    address: data[:address]
                  })

                  query_history[data[:address]][:l2ping] = Time.now.to_i
                end
              end
            end

            # stop printing if we are at the max_height value. this is why
            # incrementing lines is important
            next if lines >= max_height

            # choose a color code for the row based on how recently its been
            # since initially detecting
            color = case
                    when data[:created] > Time.now.to_i - 10  # in last 10 seconds
                      "\e[#{hilight};32m" # green
                    when data[:created] > Time.now.to_i - 30  # in last 30 seconds
                      "\e[#{hilight};33m" # yellow
                    when data[:last_seen] < (Time.now.to_i - cui_timeout + 20) # within 20 seconds expiring
                      "\e[#{hilight};31m" # red
                    else
                      "\e[#{hilight}m"
                    end

            # for each key determin if the data should be left or right
            # justified
            x = keys.map do |k|

              if data[k]
                if justifications[k] == :right
                  cell(data[k], max_lengths[k]).rjust(max_lengths[k])
                else
                  v = data[k]
                  if BlueHydra.demo_mode
                    if k == :address
                      mac_chars = "A-F0-9:"
                      v = v.gsub(
                        /^[#{mac_chars}]{5}|[#{mac_chars}]{5}$/,
                        '**:**'
                      )
                    end
                  end
                  cell(v, max_lengths[k]).ljust(max_lengths[k])
                end
              else
                ''.ljust(max_lengths[k])
              end
            end

            # join the data after justifying and add to the pbuff
            #
            # We did it! :D
            pbuff <<  "#{color}#{clip(x.join(' | '), max_width)}\e[0m\n"
            lines += 1
          end
        else
          # when empty just tack on this line to the pbuff
          pbuff <<  "No recent devices..."
        end

        @screen.draw(pbuff.split("\n"), max_height, max_width)

        # keys are returned back to the cui_loop so it can update its
        # pre-processing for sort etc
        return keys

      rescue => e
        BlueHydra.logger.error("CUI thread #{e.message}")
        e.backtrace.each do |x|
          BlueHydra.logger.error("#{x}")
        end
        BlueHydra.send_event("blue_hydra",
        {key: 'blue_hydra_cui_thread_error',
        title: 'Blue Hydras CUI Thread Encountered An Error',
        message: "#{e.message}",
        severity: 'ERROR'
        })
      end
    end
  end
end
