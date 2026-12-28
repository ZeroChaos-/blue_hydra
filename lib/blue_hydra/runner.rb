module BlueHydra

  # This class is a wrapper for all the core functionality of  Blue Hydra. It
  # is responsible for managing all the threads for device interaction, data
  # processing and, when not in daemon mode, the CLI UI thread and tracker.
  class Runner

    attr_accessor :command,
                  :raw_queue,
                  :chunk_queue,
                  :cui_name_queue,
                  :result_queue,
                  :btmon_thread,
                  :discovery_thread,
                  :ubertooth_thread,
                  :chunker_thread,
                  :parser_thread,
                  :signal_spitter_thread,
                  :cui_status,
                  :cui_thread,
                  :api_thread,
                  :info_scan_queue,
                  :query_history,
                  :scanner_status,
                  :l2ping_queue,
                  :result_thread,
                  :stunned,
                  :processing_speed,
                  :mgmt,
                  :hci,
                  :le_connect,
                  :gatt_scanner,
                  :auto_connect_list,
                  :le_pending,
                  :le_direct_pending,
                  :le_info_scan_queue

    # if we have been passed the 'file' option in the config we should try to
    # read out the file as our data source. This allows for btmon captures to
    # be replayed and post-processed.
    #
    # Supported filetypes are .xz, .gz or plaintext
    if BlueHydra.config["file"]
      if BlueHydra.config["file"] =~ /\.xz$/
        @@command = "xzcat #{BlueHydra.config["file"]}"
      elsif BlueHydra.config["file"] =~ /\.gz$/
        @@command = "zcat #{BlueHydra.config["file"]}"
      else
        @@command = "cat #{BlueHydra.config["file"]}"
      end
    else
      # Why is --columns here? Because Bluez 5.72 crashes without it
      @@command = "btmon --columns 170 -T -i #{BlueHydra.config["bt_device"]}"
    end
    if ! ::File.executable?(`command -v #{@@command.split[0]} 2> /dev/null`.chomp)
      BlueHydra.logger.fatal("Failed to find: '#{@@command.split[0]}' which is needed for the current setting...")
      exit 1
    end

    # Chunks parsed so far, counted by the parser thread.
    attr_reader :chunks_parsed

    def initialize
      @chunks_parsed = 0
      # The Auto_Connect_Mirror: address => mgmt LE address type for exactly
      # the addresses in auto_connect_list. auto_connect_list itself belongs to
      # the discovery thread alone, but the GATT handoff for an auto-connected
      # Link runs on the Mgmt reader thread (see install_gatt_handoff), which
      # must find out whether a Device Connected is for an address we added and
      # with which type. It reads this copy instead. Written only beside the
      # list's own mutations (add_to_auto_connect, remove_from_auto_connect,
      # clear_auto_connect, the reset in #start), and only under the mutex for
      # the hash operation itself - never across a mgmt command - so the
      # reader's lookup cannot queue behind an Add Device the kernel is slow to
      # answer.
      @auto_connect_mirror       = {}
      @auto_connect_mirror_mutex = Mutex.new
      # Serialises btmon restarts (follow_controller, on the Mgmt presence
      # watcher) with stop, so a restore during shutdown starts no new btmon.
      @btmon_mutex = Mutex.new
      # What scan_phase, connect_phase and pause_until_restored wait on: rung
      # for a queued LE info scan, a connection event and a controller restore.
      @discovery_wake = BlueHydra::WakeSignal.new
      # Owned by the discovery thread: devices in le_pending and
      # le_direct_pending that are wanted for a GATT walk only, and classic
      # addresses waiting for their one retry, with the time it is due.
      @connect_reasons = {}
      @classic_retries = {}
      # Owned by the parser thread: address => id of its row in cui_status.
      @cui_row_ids = {}
    end

    # A callable taking nothing, run on a thread of its own when one of the
    # threads the process cannot do without has ended. Set before #start.
    attr_accessor :on_thread_end

    # Have on_thread_end run once the thread in accessor +name+ ends, unless
    # another has replaced it by then (restart_btmon_thread).
    def watch_thread(name)
      watched = public_send(name)
      Thread.new do
        begin
          watched.join
        rescue Exception
          nil # raised by the thread that ended, which has reported it
        end
        current = @btmon_mutex.synchronize { public_send(name) }
        on_thread_end&.call if current.equal?(watched)
      end
    end

    # Start the runner after being initialized
    #
    # == Parameters
    #   command ::
    #     the command to run, typically btmon -T -i hci0 but will be different
    #     if running in file mode
    def start(command=@@command)
      @stopping = false
      begin
        BlueHydra.logger.debug("Runner starting with command: '#{command}' ...")

        # Check if we have any devices
        if !BlueHydra::Device.first.nil?
          #If we have devices, make sure to clean up their states and sync it all

          # Since it is unknown how long it has been since the system run last
          # we should look at the DB and mark timed out devices as offline before
          # starting anything else
          BlueHydra.logger.info("Marking older devices as 'offline'...")
          BlueHydra::Device.mark_old_devices_offline(true)

          # Sync everything to pwnpulse if the system is connected to the Pwnie
          # Express cloud
          BlueHydra.logger.info("Syncing all hosts to Pulse...") if BlueHydra.pulse
          BlueHydra::Device.sync_all_to_pulse

          # Sync everything to Stream Builder if enabled (Anemoi platform)
          BlueHydra.logger.info("Syncing all hosts to Stream Builder...") if BlueHydra.stream_builder
          BlueHydra::Device.sync_all_to_stream_builder
        else
          BlueHydra.logger.info("No devices found in DB, starting clean.")
        end
        BlueHydra::Pulse.reset

        # Query History is used to track what addresses have been pinged
        self.query_history   = {}

        # Devices currently in the kernel LE auto-connect list (mgmt Add Device),
        # keyed by address => {address_type:, added_at:, connected:}. Bounded by
        # CONNECT_PENDING_LIMIT; entries are removed event-driven during the
        # CONNECT phase (Device Disconnected/Connect Failed) or cleared when the
        # phase ends. The mirror the Mgmt reader consults is emptied with it.
        self.auto_connect_list = {}
        @auto_connect_mirror_mutex.synchronize { @auto_connect_mirror.clear }

        # LE info-scan requests waiting for a slot in the auto-connect list,
        # keyed by address => le_address_type (FIFO, deduped). Requests are held
        # here (never dropped) when the auto-connect list is full.
        self.le_pending = {}

        # LE devices the kernel auto-connect list cannot accept (private
        # addresses - see BlueHydra::Mgmt.identity_address?), keyed by
        # address => mgmt address_type. Drained by the direct-connect phase.
        #
        # Unlike le_pending its length is limited (request_le_direct_connect).
        self.le_direct_pending = {}

        # Stunned
        self.stunned = false

        # the command used to capture data
        self.command         = command

        # various queues used for thread intercommunication, could be replaced
        # by true IPC sockets at some point but these work prety damn well
        self.raw_queue          = Queue.new # btmon thread   -> chunker thread
        self.chunk_queue        = Queue.new # chunker thread -> parser thread
        self.cui_name_queue     = Queue.new # GATT walk threads -> parser thread (Device Names for the CUI table)
        self.result_queue       = Queue.new # parser thread, GATT walk threads -> result thread
        self.info_scan_queue    = Queue.new # result thread  -> discovery thread (classic)
        self.le_info_scan_queue = Queue.new # result thread  -> discovery thread (LE, serviced during discovery)
        self.l2ping_queue       = Queue.new # result thread  -> discovery thread

        register_gatt_metrics

        # start the result processing thread
        start_result_thread

        # RSSI API
        if BlueHydra.signal_spitter
          @rssi_data_mutex = Mutex.new #this is used by parser thread too
          @rssi_data = {}
          start_signal_spitter_thread
        end

        # start the thread responsible for parsing the chunks into little data
        # blobs to be sorted in the db
        start_parser_thread

        # start the thread responsible for breaking the filtered btmon output
        # into chunks by device, basically a pre-parser
        start_chunker_thread

        # start the thread which runs the command, typically btmon so this is
        # the btmon thread but this thread will also run the xzcat, zcat or cat
        # commands for files
        start_btmon_thread

        # helper hashes for tracking status of the scanners and also the in
        # memory copy of data for the CUI
        self.scanner_status  = {}
        self.cui_status      = {}

        # another thread which operates the actual device discovery, not needed
        # if reading from a file since btmon will just be getting replayed
        unless ENV["BLUE_HYDRA"] == "test"
          start_discovery_thread unless BlueHydra.config["file"]
        end

        # start the thread responsible for printing the CUI to screen unless
        # we are in daemon mode
        start_cui_thread unless BlueHydra.daemon_mode

        # start the thread responsible for printing the file api if requested
        start_api_thread if BlueHydra.file_api

        # unless we are reading from a file we need to determine if we have an
        # ubertooth available and then initialize a thread to manage that
        # device as needed
        unless BlueHydra.config["file"]
          # Handle ubertooth
          # add in additional hardware detection using `lsusb -d 1d50:6002` exit code
          if ::File.executable?(`command -v lsusb 2> /dev/null`.chomp)
            self.scanner_status[:ubertooth] = "lsusb available"
            lsusb = BlueHydra::Command.execute3("lsusb -d '1d50:6002'")
            if lsusb[:exit_code] == 0
              self.scanner_status[:ubertooth] = "Hardware found, checking for ubertooth-util"
              if ::File.executable?(`command -v ubertooth-util 2> /dev/null`.chomp)
                self.scanner_status[:ubertooth] = "Detecting"
                ubertooth_util_v = BlueHydra::Command.execute3("ubertooth-util -v -U #{BlueHydra.config["ubertooth_index"]}")
                if ubertooth_util_v[:exit_code] == 0
                  self.scanner_status[:ubertooth] = "Found hardware"
                  BlueHydra.logger.debug("Found ubertooth hardware")
                  sleep 1
                  ubertooth_util_r = BlueHydra::Command.execute3("ubertooth-util -r -U #{BlueHydra.config["ubertooth_index"]}")
                  if ubertooth_util_r[:exit_code] == 0
                    self.scanner_status[:ubertooth] = "hardware responsive"
                    BlueHydra.logger.debug("hardware is responsive")
                    sleep 1
                    if system("ubertooth-rx -h 2>&1 | grep -q Survey")
                      BlueHydra.logger.debug("Found working ubertooth-rx -z")
                      self.scanner_status[:ubertooth] = "ubertooth-rx"
                      ubertooth_rx_firmware = BlueHydra::Command.execute3("ubertooth-rx -z -t 1 -U #{BlueHydra.config["ubertooth_index"]}")
                      ubertooth_firmware_check(ubertooth_rx_firmware[:stderr])
                      if ubertooth_rx_firmware[:exit_code] == 0
                        @ubertooth_command = "ubertooth-rx -z -t 40 -U #{BlueHydra.config["ubertooth_index"]}"
                      end
                    end
                    unless @ubertooth_command
                      sleep 1
                      ubertooth_scan_firmware = BlueHydra::Command.execute3("ubertooth-scan -t 1 -U #{BlueHydra.config["ubertooth_index"]}")
                      ubertooth_firmware_check(ubertooth_scan_firmware[:stderr])
                      if ubertooth_scan_firmware[:exit_code] == 0
                        BlueHydra.logger.debug("Found working ubertooth-scan")
                        self.scanner_status[:ubertooth] = "ubertooth-scan"
                        # It block-buffers its stdout when that is a pipe.
                        unbuffer = "stdbuf -oL " if BlueHydra::Command.which("stdbuf")
                        @ubertooth_command = "#{unbuffer}ubertooth-scan -t 40 -U #{BlueHydra.config["ubertooth_index"]}"
                      else
                        if self.scanner_status[:ubertooth] != 'Disabled, firmware upgrade required'
                          BlueHydra.logger.error("Unable to find ubertooth-scan or ubertooth-rx -z, ubertooth disabled.")
                          self.scanner_status[:ubertooth] = "Unable to find ubertooth-scan or ubertooth-rx -z"
                        end
                      end
                    end
                  else
                    self.scanner_status[:ubertooth] = "hardware unresponsive"
                    if !ubertooth_util_r[:stdout].nil? && ubertooth_util_r[:stdout] != ""
                      ubertooth_util_r[:stdout].split("\n").each do |ln|
                        BlueHydra.logger.debug(ln)
                      end
                    end
                    if !ubertooth_util_r[:stderr].nil? && ubertooth_util_r[:stderr] != ""
                      ubertooth_util_r[:stderr].split("\n").each do |ln|
                        BlueHydra.logger.debug(ln)
                      end
                    end
                    BlueHydra.logger.error("hardware is present but ubertooth-util -r fails")
                  end
                  start_ubertooth_thread if @ubertooth_command
                else
                  self.scanner_status[:ubertooth] = "No hardware detected"
                  if !ubertooth_util_v[:stdout].nil? && ubertooth_util_v[:stdout] != ""
                    ubertooth_util_v[:stdout].split("\n").each do |ln|
                      BlueHydra.logger.debug(ln)
                    end
                  end
                  if !ubertooth_util_v[:stderr].nil? && ubertooth_util_v[:stderr] != ""
                    ubertooth_util_v[:stderr].split("\n").each do |ln|
                      BlueHydra.logger.debug(ln)
                    end
                  end
                  BlueHydra.logger.info("No ubertooth hardware detected")
                end
              else
                self.scanner_status[:ubertooth] = "ubertooth-util missing"
                BlueHydra.logger.info("Unable to use ubertooth without ubertooth-util installed")
              end
            else
              self.scanner_status[:ubertooth] = "No hardware detected"
            end
          else
            self.scanner_status[:ubertooth] = "Please install lsusb"
            BlueHydra.logger.info("Unable to detect ubertooth without lsusb installed")
          end
        end

      rescue => e
        BlueHydra.logger.error("Runner master thread: #{e.message}")
        e.backtrace.each do |x|
          BlueHydra.logger.error("#{x}")
        end
        BlueHydra.send_event('blue_hydra',
        {key: 'blue_hydra_master_thread_error',
        title: 'Blue Hydras Master Thread Encountered An Error',
        message: "Runner master thread: #{e.message}",
        severity: 'ERROR'
        })
      end
    end

    # this is a helper method which resports status of queue depth and thread
    # health. Mainly used from bin/blue_hydra work loop to make sure everything
    # is alive or to exit gracefully
    def status
      x = {
        raw_queue:         self.raw_queue.length,
        chunk_queue:       self.chunk_queue.length,
        result_queue:      self.result_queue.length,
        info_scan_queue:   self.info_scan_queue.length,
        le_info_scan_queue: self.le_info_scan_queue.length,
        l2ping_queue:      self.l2ping_queue.length,
        btmon_thread:      self.btmon_thread.status,
        chunker_thread:    self.chunker_thread.status,
        parser_thread:     self.parser_thread.status,
        result_thread:     self.result_thread.status,
        stopping:          @stopping
      }

      unless BlueHydra.config["file"]
        x[:discovery_thread] = self.discovery_thread.status
        x[:ubertooth_thread] = self.ubertooth_thread.status if self.ubertooth_thread
      end

      if BlueHydra.signal_spitter
        x[:signal_spitter_thread] = self.signal_spitter_thread.status
      end

      x[:cui_thread] = self.cui_thread.status unless BlueHydra.daemon_mode
      x[:api_thread] = self.api_thread.status if BlueHydra.file_api

      x
    end

    # stop method this stops the threads but attempts to allow the result queue
    # to drain before fully exiting to prevent data loss
    def stop
      return if @stopping
      @stopping = true
      BlueHydra.logger.info("Runner stopped. Exiting after clearing queue...")

      # Tell the three components that act on their own initiative before
      # anything else happens, because all three outlive this decision. The
      # Mgmt and HciCommand reader threads run until the closes further down,
      # and both react to kernel events by ISSUING commands - Mgmt re-arms
      # discovery when it sees discovery stop, HciCommand reads a remote version
      # when it sees a connection complete. The shutdown reset below generates
      # exactly those events, so left uninformed they spend the shutdown undoing
      # it. The GattScanner's Walk threads outlive the discovery thread too, and
      # its flag makes them refuse new handoffs (Requirement 14.1), send no
      # further ATT PDU (14.6) and push no result (14.3) from this point; a
      # handoff that still arrives - from process_connection_events or a
      # connect_batch thread - before the discovery thread is joined below is
      # turned away by the same flag.
      self.mgmt.stopping!         if self.mgmt
      self.hci.stopping!          if self.hci
      self.gatt_scanner.stopping! if self.gatt_scanner
      @btmon_mutex.synchronize do
        if self.btmon_thread
          self.btmon_thread.kill # stop this first thread so data stops flowing ...
          # ...then wait for it to actually finish unwinding. Its ensure closes
          # the btmon gzip log(s), which writes the gzip trailer; without joining
          # here that close races with process teardown and can leave a truncated
          # ("unexpected end of file") log. Bounded so a wedged thread can't hang
          # shutdown.
          self.btmon_thread.join(5)
        end
      end
      unless BlueHydra.config["file"] #then stop doing anything if we are doing anything
        # Kill both, then WAIT for them to unwind, for the same reason the btmon
        # thread is joined above. These two are the ones that run external
        # commands - hcitool info, ubertooth-rx/-scan - and Command.execute3's
        # ensure is what stops those children, signalling and reaping them with a
        # short bound. Thread#kill only schedules the unwind, so without a join
        # here the reset and the queue drain below race that cleanup, and process
        # teardown can win: the child then outlives us still holding the
        # controller or the USB radio. Bounded so a wedged thread cannot hang
        # shutdown, and sized above execute3's own TERM+KILL budget so a child
        # that needs escalating still gets it.
        [self.discovery_thread, self.ubertooth_thread].compact.each(&:kill)
        [self.discovery_thread, self.ubertooth_thread].compact.each { |t| t.join(5) }
        if self.gatt_scanner
          # With the discovery thread gone no handoff can follow, so now stop
          # the Walks it started: close every Att_Bearer, including one whose
          # connect is still pending, and wait up to 1 s in total for the Walk
          # threads to exit (Requirements 14.2, 14.4, 14.5). This runs before
          # the reset below so no ATT traffic is on a Link the power cycle is
          # about to drop. Threads still running after the budget are logged by
          # the scanner and left to exit on their own, never killed. Best effort
          # - a failure here must not keep the reset and the closes from
          # happening.
          begin
            self.gatt_scanner.shutdown
          rescue => e
            BlueHydra.logger.error("gatt scanner shutdown failed: #{e.message}")
          end
        end
        if self.mgmt
          release_auto_connect
          # A final reset drops the open connections before the control socket
          # closes. Best effort - never let shutdown hang on it. No
          # Reset_Deferral: gatt_scanner.shutdown has just closed every bearer,
          # so there is no Walk to wait for (Requirement 14.2).
          begin
            hci_reset(defer_for_walks: false)
          rescue => e
            BlueHydra.logger.error("mgmt reset on shutdown failed: #{e.message}")
          end
          # close the shared mgmt control socket now that the discovery thread
          # (its only user) has stopped issuing commands
          self.mgmt.close
        end

        if self.hci
          # close the raw HCI version-read socket / reader thread
          begin
            self.hci.close
          rescue => e
            BlueHydra.logger.error("hci socket close on shutdown failed: #{e.message}")
          end
        end
      end

      drain_pipeline

      # flush any remaining accumulated device sync counts to Stream Builder
      # so the final partial interval is not lost on shutdown
      BlueHydra::StreamBuilder.flush_device_sync_counts!

      if BlueHydra.no_db
        # when we know we are storing no database it makes no sense to leave the devices online
        # tell pulse in advance that we are clearing this database so things do not get confused
        # when bringing an older database back online
        # this is our protection against running "blue_hydra; blue_hydra --no-db; blue_hydra"
        BlueHydra.logger.info("Queue clear! Resetting Pulse then exiting.")
        BlueHydra::Pulse.reset
        BlueHydra.logger.info("Pulse reset! Exiting.")
      else
        BlueHydra.logger.info("Queue clear! Exiting.")
      end

      self.chunker_thread.kill        if self.chunker_thread
      self.parser_thread.kill         if self.parser_thread
      self.result_thread.kill         if self.result_thread
      self.api_thread.kill            if self.api_thread
      self.cui_thread.kill            if self.cui_thread
      self.signal_spitter_thread.kill if self.signal_spitter_thread

      self.raw_queue          = nil
      self.chunk_queue        = nil
      self.cui_name_queue     = nil
      self.result_queue       = nil
      self.info_scan_queue    = nil
      self.le_info_scan_queue = nil
      self.l2ping_queue       = nil
    end

    # Put on result_queue at shutdown, behind the last result.
    RESULTS_END = :results_end

    # How often (seconds) the shutdown drain logs the queue depth, and how long
    # a stage may go without taking anything off its queue before it is given
    # up as wedged. A working stage is never cut short: in file mode most of the
    # capture is still queued when stop is called.
    DRAIN_REPORT = 5
    DRAIN_STALL  = 60

    # Let the chunker, the parser and the result thread finish their queues in
    # that order, so that nothing is added behind a stage that has ended.
    # Closing a queue hands its reader the entries left and then nil.
    def drain_pipeline
      self.raw_queue.close if self.raw_queue
      drain_stage("raw_queue", self.raw_queue, self.chunker_thread)
      self.chunk_queue.close if self.chunk_queue
      drain_stage("chunk_queue", self.chunk_queue, self.parser_thread)
      self.result_queue.push(RESULTS_END) if self.result_thread
      drain_stage("result_queue", self.result_queue, self.result_thread)
    end

    # Wait for +thread+ to work off +queue+ and end. One that has already died
    # ends the wait at once.
    def drain_stage(name, queue, thread)
      return unless thread
      depth   = queue.length
      stalled = 0
      until thread.join(DRAIN_REPORT)
        remaining = queue.length
        BlueHydra.logger.info("Remaining #{name} depth: #{remaining}") unless self.cui_thread
        stalled = remaining < depth ? 0 : stalled + DRAIN_REPORT
        depth   = remaining
        next if stalled < DRAIN_STALL
        BlueHydra.logger.error("Nothing taken off #{name} for #{stalled}s, exiting with #{remaining} entries left")
        thread.kill
        thread.join(1)
        break
      end
    end

    # Start the thread which runs the specified command
    # replacing is a btmon thread being stopped, waited for before the new
    # btmon starts so the two never both read.
    def start_btmon_thread(replacing = nil)
      BlueHydra.logger.info("Btmon thread starting")
      self.btmon_thread = Thread.new do
        begin
          replacing&.join(5)
          # spawn the handler for btmon and pass in the shared raw queue as a
          # param so that it can feed data back into the runner threads
          BlueHydra::BtmonHandler.new(
            self.command,
            self.raw_queue
          )
        rescue BtmonExitedError
          BlueHydra.logger.error("Btmon thread exiting...")
          BlueHydra.send_event('blue_hydra',
            {key: 'blue_hydra_btmon_exited',
          title: 'Blue Hydras Btmon Thread Exited',
          message: "Btmon Thread exited...",
          severity: 'ERROR'
          })
        rescue => e
          BlueHydra.logger.error("Btmon thread #{e.message}")
          e.backtrace.each do |x|
            BlueHydra.logger.error("#{x}")
          end
          BlueHydra.send_event('blue_hydra',
          {key: 'blue_hydra_btmon_thread_error',
          title: 'Blue Hydras BTmon Thread Encountered An Error',
          message: "Btmon thread #{e.message}",
          severity: 'ERROR'
          })
        end
      end
      watch_thread(:btmon_thread)
    end

    def ubertooth_firmware_check(ubertooth_stderr)
      if ubertooth_stderr =~ /Please upgrade to latest released firmware/
        self.scanner_status[:ubertooth] = 'Disabled, firmware upgrade required'
        BlueHydra.logger.error("Ubertooth disabled, firmware upgrade required to match host software")
        ubertooth_stderr.split("\n").each do |ln|
          BlueHydra.logger.error(ln)
        end
        return false
      end
      return true
    end

    # Run a single discovery cycle using the kernel Bluetooth mgmt API. This
    # replaces the external dbus `test-discovery` helper: it cooperates with
    # bluetoothd at the kernel level instead of fighting it at the raw hci
    # layer. Starts discovery, lets it run for +discovery_time+ seconds, then
    # stops it. If the controller is not ready, BlueHydra::Mgmt recovers
    # internally (power on, rfkill, or holding the command while an absent controller
    # comes back and is restored) and, failing that, raises BluezNotReadyError
    # for us to escalate.
    def run_mgmt_discovery(discovery_time)
      # Reset before enabling discovery (the SCAN-on transition). SAFE here: the
      # previous CONNECT phase cleared auto_connect_list, so the kernel auto-
      # connect list is empty at this point. The power-cycle re-initializes the
      # controller, which restores the kernel's post-connection interrogation
      # (Read Remote Version) that version reads depend on - removing this reset
      # (item 9) is what regressed version reads (item 19).
      hci_reset

      # Discovery is the whole job: a controller that will not start it produces
      # no data at all. See retry_start_discovery for when that is retried and
      # when it kills the process.
      status = mgmt.start_discovery
      status = retry_start_discovery(status) unless BlueHydra::Mgmt.discovery_on?(status)
      note_discovery_already_on(status)
      @discovery_ever_started = true

      # Info scan disabled: stay in continuous discovery (the reader thread keeps
      # it alive) - no CONNECT phase, since nothing is enqueued for LE/classic
      # info in that mode. l2ping still runs in the discovery-thread drain (gated
      # only by file-replay mode), briefly suppressing discovery per probe.
      unless BlueHydra.info_scan
        sleep discovery_time
        return
      end

      # SCAN phase (discovery on): populate the auto-connect list. Then, only if
      # we queued anything, a CONNECT phase to let those devices connect.
      scan_phase(discovery_time)
      refresh_le_identity_if_restored
      unless auto_connect_list.empty?
        connect_phase
        sleep RESUME_DISCOVERY_WINDOW if direct_backlog?
      end

      # Then the devices the kernel list could not take. Deliberately after the
      # auto-connect phase: those adds are already in the kernel and cost us
      # nothing to wait on, whereas these are active connects we pay for.
      refresh_le_identity_if_restored
      le_direct_connect_phase unless le_direct_pending.empty?
    end

    DISCOVERY_ERROR_PAUSE = 20

    def retry_pause_text
      "retrying in #{DISCOVERY_ERROR_PAUSE}s, or once the controller is restored"
    end

    # Pause after a failed discovery loop pass, ending early if the controller
    # has been restored since +generation+ was read at the start of that pass.
    # @discovery_wake also rings for every LE info scan queued and connection
    # event, so a ring alone must not end the pause.
    def pause_until_restored(generation)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + DISCOVERY_ERROR_PAUSE
      loop do
        seen = @discovery_wake.count
        return if mgmt.controller_generation != generation
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return if remaining <= 0
        @discovery_wake.wait(seen, remaining)
      end
    end

    # SCAN phase: keep discovery on and feed the auto-connect list. Devices are
    # added ONLY here, while discovering. No TTL sweep - the list accumulates
    # freshly-requested advertisers up to CONNECT_PENDING_LIMIT; overflow waits
    # (never dropped) in le_pending for the next round.
    #
    # While a whole discovery pass is owed no device is added, since the first to
    # advertise would end the pass.
    #
    # A backlog ends the phase early, but not before MIN_SCAN_TIME: with a
    # backlog the list is full on the first pass, and every cycle would
    # otherwise go straight to its CONNECT phase without scanning.
    def scan_phase(seconds)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @hold_connects = full_pass_owed?
      turn_taken = false
      loop do
        seen = @discovery_wake.count
        refresh_le_identity_if_restored
        scanned = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        @hold_connects &&= full_pass_owed? && scanned < FULL_PASS_LIMIT
        unless @hold_connects || turn_taken
          @auto_connect_waits = !@auto_connect_waits && direct_backlog?
          turn_taken = true
        end
        service_le_info_scans

        # Prune devices that have finished their connect/interrogate/disconnect
        # cycle BEFORE topping the list back up. The kernel's ACTION_AUTO_CONNECT
        # reconnects a device on every advertisement until we Remove Device, so
        # a device left in the list is re-connected over and over for the whole
        # scan window (observed: 10 devices producing 65 connections). Removing
        # it as soon as its first cycle completes stops that churn; the freed
        # slot lets fill_auto_connect pipeline in the next pending device.
        process_connection_events

        fill_auto_connect

        limit = if @hold_connects
                  FULL_PASS_LIMIT
                elsif connect_backlog?
                  [MIN_SCAN_TIME, seconds].min
                else
                  seconds
                end
        scanned = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        break if limit - scanned <= 0
        @discovery_wake.wait(seen, limit - scanned)
      end
    ensure
      @hold_connects = false
    end

    def connect_backlog?
      self.auto_connect_list.size >= CONNECT_PENDING_LIMIT || direct_backlog? || !info_scan_queue.empty?
    end

    # More private addresses waiting for their version than one batch holds? The
    # auto-connect list then gets only every other cycle. Item finders, which fill it in a crowd,
    # advertise every 2 s, so one connect to them takes as long as several to
    # phones, whose addresses are also the ones about to change.
    def direct_backlog?
      self.le_direct_pending.each_key.count { |address| @connect_reasons[address] == :version } >= LE_DIRECT_CONNECT_PARALLEL
    end

    # Has discovery gone FULL_PASS_INTERVAL without one whole pass? Every LE
    # connect stops discovery, and among enough devices there is always another
    # to connect to: with 540 emulated ones no inquiry was ever sent, so no
    # classic device was found, and discovery was on for a tenth of the time.
    def full_pass_owed?
      Time.now - mgmt.full_pass_at >= FULL_PASS_INTERVAL
    end

    # CONNECT phase: suppress discovery so the kernel's auto-connect scan gets
    # the radio, then react to mgmt connection events until the pending set
    # empties (primary exit) or DISCOVERY_OFF_BUDGET elapses (sole time-based
    # safety net). No new devices are added here. On exit the auto-connect list
    # is cleared so the in-memory view matches the kernel, and discovery resumes
    # on the next cycle's start_discovery (which clears the suppression flag).
    def connect_phase
      started = Time.now
      disable_scan_before_connect # sets @discovery_suppressed + Stop Discovery
      deadline = Time.now + DISCOVERY_OFF_BUDGET
      loop do
        seen = @discovery_wake.count
        process_connection_events
        break if self.auto_connect_list.empty? # primary exit: all queries done
        remaining = deadline - Time.now
        break if remaining <= 0                # safety net
        @discovery_wake.wait(seen, remaining)
      end
      clear_auto_connect
      BlueHydra.logger.debug("connect_phase: took %.2fs" % (Time.now - started))
    ensure
      # Leaving discovery off here used to be harmless, because the next cycle
      # started with hci_reset + start_discovery. It is not harmless once the
      # direct-connect phase and the classic drain can follow: the off-window just
      # continues into them, which is how a single window reached 35s on device.
      # The drain disables scanning per operation anyway, so handing it a
      # discovering controller costs nothing.
      resume_discovery_after_connects
    end

    # Drain the LE info-scan queue into the auto-connect machinery. Must run only
    # from the discovery thread (it touches le_pending / auto_connect_list).
    # request_leinfo holds overflow in le_pending (never dropped), so it is safe
    # to drain the whole queue here.
    def service_le_info_scans
      until le_info_scan_queue.empty?
        request = le_info_scan_queue.pop
        request_leinfo(request[:address], request[:le_address_type], request[:reason])
      end
    end

    # Controller index (the N in hciN) parsed from the configured bt_device.
    def mgmt_index
      BlueHydra.config["bt_device"][/\d+/].to_i
    end

    # Mgmt#on_controller_restored, on the presence watcher thread, after every
    # restore: bt_device, which hcitool and the log lines read, and btmon,
    # started with -i, follow a controller that came back under another index.
    # Must not block; the LE identity, which needs mgmt commands, is
    # refreshed by the discovery thread (refresh_le_identity_if_restored).
    def follow_controller(index)
      return if index == mgmt_index
      old = BlueHydra.config["bt_device"]
      BlueHydra.config["bt_device"] = "hci#{index}"
      BlueHydra.logger.warn("#{old} came back as hci#{index}, following it")
      restart_btmon_thread
    end

    # The new thread is assigned before the old one is killed: bin/blue_hydra
    # exits when btmon_thread is a dead thread.
    def restart_btmon_thread
      @btmon_mutex.synchronize do
        return if @stopping
        return unless self.command.to_s.start_with?("btmon")
        self.command = self.command.sub(/-i \S+/, "-i #{BlueHydra.config["bt_device"]}")
        old = self.btmon_thread
        start_btmon_thread(old)
        old&.kill
      end
    end

    # On the discovery thread, at cycle start, every scan pass (a restore wakes
    # it) and before each connect phase, so walks and connects bind to the
    # restored controller's identity soon after a restore.
    def refresh_le_identity_if_restored
      refresh_le_identity if mgmt.controller_generation != @le_identity_generation
    end

    # The address and type LeConnect and the GATT bearer bind to; see
    # LocalIdentity. Read by walk threads, so it is replaced whole.
    def le_identity
      @le_identity
    end

    # Resolve the LE identity at startup and after every restore (a controller
    # that comes back is a new kernel device, and a static address or
    # force_static_address set on the old one may be gone). An identity that
    # cannot be determined is fatal: connecting unbound could leave from
    # another adapter.
    def refresh_le_identity
      @le_identity_generation = mgmt.controller_generation
      _supported, current = mgmt.read_settings
      indexes = mgmt.controller_indexes
      alone = indexes == [mgmt.index]
      identity = BlueHydra::LocalIdentity.resolve(
        public_address: BlueHydra::LOCAL_ADAPTER_ADDRESS, current_settings: current, index: mgmt.index,
        probe: alone ? -> { BlueHydra::LocalIdentity.probe } : nil, assigned: mgmt.assigned_static_address
      )
      unless identity.address
        others = alone ? "" : "; other controllers present (#{(indexes || []).map { |i| "hci#{i}" }.join(' ')})"
        le_identity_fatal("#{identity.detail}#{others}")
      end
      @le_identity = identity.to_pair.freeze
      summary = [identity.source, identity.type]
      return if summary == @le_identity_summary
      @le_identity_summary = summary
      device = BlueHydra.config["bt_device"]
      kind = identity.type == BlueHydra::Mgmt::LE_RANDOM ? "static random" : "public"
      BlueHydra.logger.info("LE connects bind to #{device}'s #{kind} identity (from #{identity.source})")
    end

    # The identity is resolved before the first cycle's hci_reset powers the
    # controller, but a controller with no address has none until Mgmt's
    # power-on sets a static one, and the probe needs it up. Best effort: a
    # failure is logged and the identity check reports what it then finds.
    def power_on_for_identity
      _supported, current = mgmt.read_settings
      return if current && (current & BlueHydra::Mgmt::SETTING_POWERED) != 0
      status = mgmt.set_powered(true)
      return if status == BlueHydra::Mgmt::STATUS_SUCCESS
      BlueHydra.logger.warn("mgmt: powering on #{BlueHydra.config["bt_device"]} failed " \
                            "(status #{BlueHydra::Mgmt.status_label(status)})")
    rescue => e
      BlueHydra.logger.warn("mgmt: powering on #{BlueHydra.config["bt_device"]} failed: #{e.message}")
    end

    def le_identity_fatal(detail)
      device = BlueHydra.config["bt_device"]
      message = "#{device} uses a static random identity address that blue_hydra cannot determine " \
                "(#{detail}). Mount debugfs (/sys/kernel/debug, readable as root) or run with only " \
                "this adapter attached; connecting without it could leave from another adapter"
      unless BlueHydra.daemon_mode
        self.cui_thread.kill if self.cui_thread
        puts message
      end
      BlueHydra.logger.fatal(message)
      BlueHydra.send_event('blue_hydra',
        {key: 'blue_hydra_le_identity_error',
        title: 'Blue Hydra Cannot Determine The Adapter LE Identity',
        message: message,
        severity: 'FATAL'
        })
      exit 1
    end

    # Run a connect-based classic scan (the block returns the command's stderr,
    # or nil on success). Stage B of item 9: instead of power-cycling the
    # controller before every connect, we try once and only hci_reset + retry
    # once if the connection itself failed in a way a reset may clear (see
    # RESET_WORTHY_CONNECT_ERROR). Returns the final stderr.
    def scan_with_reset_retry
      errors = yield
      if errors && errors =~ RESET_WORTHY_CONNECT_ERROR
        BlueHydra.logger.debug("connect failed (#{errors.chomp}); resetting and retrying once")
        hci_reset
        errors = yield
      end
      errors
    end

    # Keep contiguous discovery-off time within DISCOVERY_OFF_BUDGET during the
    # classic/l2ping drain. Called BETWEEN per-device operations: if discovery
    # has been off at least the budget since +off_since+, resume discovery for a
    # short RESUME_DISCOVERY_WINDOW so scanning actually happens, then return a
    # fresh off_since. Otherwise returns off_since unchanged. A single in-flight
    # operation can still overrun the budget (it cannot be interrupted); this
    # bounds the off-time across a backlog of operations.
    # Hand the radio back to scanning if discovery has been off longer than the
    # budget, then return a fresh reference point.
    #
    # The elapsed time comes from mgmt.discovery_off_for - the kernel's own
    # Discovering events - not from the caller's clock. A caller that starts
    # timing at its own entry cannot see time an earlier phase already spent with
    # discovery off, and that undercounting is how a 6s budget produced a 35s
    # window on device: connect_phase spent its budget, then the direct-connect
    # phase started counting from zero.
    #
    # +off_since+ is kept for callers that want to thread a reference point
    # through, but it is only a fallback for when mgmt is unavailable.
    def resume_discovery_if_over_budget(off_since)
      off_for = mgmt ? mgmt.discovery_off_for : (Time.now - off_since)
      return off_since if off_for < DISCOVERY_OFF_BUDGET

      BlueHydra.logger.debug("discovery off for %.2fs (budget %ds), yielding to scanning" %
                             [off_for, DISCOVERY_OFF_BUDGET])
      warn_resume_failed("mid-drain", mgmt.start_discovery)
      sleep RESUME_DISCOVERY_WINDOW
      Time.now
    end

    # Maximum devices allowed in the kernel LE auto-connect list at once.
    AUTO_CONNECT_LIMIT = 32

    # Single bound (seconds) on how long discovery may be continuously off - the
    # CONNECT phase and the classic drain. Sole time-based safety net.
    #
    # Must stay ABOVE the worst-case single bounded operation, or one operation can
    # spend the whole budget and the bound stops meaning anything. Those are the
    # observed LE connect (~5.5s) and Mgmt::DEFAULT_TIMEOUT, which is why raising
    # that timeout to 6s raised this to 7s with it.
    DISCOVERY_OFF_BUDGET = 7
    # Max devices we admit into a single CONNECT phase (<= AUTO_CONNECT_LIMIT).
    CONNECT_PENDING_LIMIT = AUTO_CONNECT_LIMIT
    # Least time (seconds) a SCAN phase lasts; see scan_phase.
    MIN_SCAN_TIME = 1
    # Seconds after a whole discovery pass (Mgmt::FULL_PASS) until the next is
    # owed, which bounds how long connects may keep interrupting discovery.
    FULL_PASS_INTERVAL = 15
    # Longest (seconds) a SCAN phase holds connects back for a pass, in case
    # something else keeps interrupting it.
    FULL_PASS_LIMIT = Mgmt::FULL_PASS + 3
    # Pause (seconds) in the discovery loop so that cycles which end at once
    # cannot spin.
    HOT_LOOP_PAUSE = 0.1
    # Small scanning window inserted into a long classic drain when the
    # discovery-off budget is exceeded, and between two full connect phases, so
    # scanning actually happens.
    RESUME_DISCOVERY_WINDOW = 2
    # Total Start Discovery attempts on a cycle after the first, before giving up.
    #
    # Two, i.e. one retry. Little reaches this: BUSY means discovery is already
    # running (Mgmt::DISCOVERY_ON_STATUSES) and NOT_POWERED is handled by rfkill
    # recovery inside exec_command, leaving the genuinely ambiguous middle - FAILED,
    # NO_RESOURCES - where one second look is worth having. Raising the count does
    # not buy tolerance, it only delays the verdict; the BUSY crash that looked
    # like it wanted more attempts wanted the status read correctly instead.
    START_DISCOVERY_ATTEMPTS = 2

    # Pause before that retry (see retry_start_discovery). Long enough that a
    # controller which is merely slow gets a real chance to become responsive,
    # short enough that a dead one is not left sitting there. Stays inside the
    # 6-10s window this retry was specified for.
    START_DISCOVERY_RETRY_DELAY = 8
    # Bounded connect timeout for the native L2CAP reachability probe.
    L2CAP_CONNECT_TIMEOUT = 4

    # How many direct LE connects to run at once (config le_connect_parallel).
    # These are real radio operations, so this is the knob that trades
    # discovery-off time against how fast the private-address backlog drains:
    # one batch costs about one connect timeout regardless of its size, so a
    # bigger number drains more devices per discovery-off window.
    LE_DIRECT_CONNECT_PARALLEL = (BlueHydra.config["le_connect_parallel"] || 10).to_i

    # Cap on the direct-connect backlog. Devices rotate private addresses (often
    # every 15 minutes), so the end of a deep queue would be tried too late.
    LE_DIRECT_PENDING_LIMIT = 256

    # hcitool/l2ping connect errors that a controller reset may clear, as
    # opposed to "no route to host" / "host is down" (the device is simply not
    # reachable, so a reset would not help). Used to decide whether to reset and
    # retry a failed classic connect (item 9, stage B).
    RESET_WORTHY_CONNECT_ERROR = /create connection: (Input\/output|I\/O) error|Command Disallowed/i

    # Request an LE info scan for a device, routing it to whichever mechanism can
    # actually reach it.
    #
    # Devices with an identity address go to the kernel auto-connect list (mgmt
    # Add Device), which is opportunistic and effectively free - the kernel
    # connects whenever the device next advertises. Devices with a private
    # address CANNOT be added at all (add_device answers INVALID_PARAMS for a
    # non-identity address), so they go to the direct-connect queue instead.
    # Checking here rather than discovering it from the mgmt reply saves a
    # guaranteed-failed round-trip per device per cycle - most LE hardware uses
    # private addresses, so that was the majority of our Add Device traffic.
    #
    # For the auto-connect path the request is NEVER dropped: if the kernel list
    # is full (AUTO_CONNECT_LIMIT) the device waits in le_pending (a FIFO,
    # deduped by address) until a slot frees up. Devices already in the
    # auto-connect list are ignored (already being handled).
    #
    # +reason+ is why it is wanted (ConnectTracker.ask_le), which decides who goes
    # first (CONNECT_ORDER).
    def request_leinfo(address, le_address_type, reason = :version)
      @connect_reasons[address] = reason

      unless BlueHydra::Mgmt.identity_address?(address, mgmt_le_address_type(le_address_type))
        request_le_direct_connect(address, le_address_type)
        return
      end

      return if self.auto_connect_list.key?(address)
      # Hash keeps insertion order (FIFO) and dedupes by address.
      self.le_pending[address] = le_address_type
      fill_auto_connect
    end

    # Queue a private-address LE device for a direct connect. When
    # LE_DIRECT_PENDING_LIMIT devices are waiting, the one not seen for the
    # longest time makes room: it is the likeliest to be out of range. The one
    # waiting longest is about to be tried.
    def request_le_direct_connect(address, le_address_type)
      if self.le_direct_pending.size >= LE_DIRECT_PENDING_LIMIT && !self.le_direct_pending.key?(address)
        out = BlueHydra::ConnectTracker.least_recently_seen(self.le_direct_pending.keys)
        self.le_direct_pending.delete(out)
        @connect_reasons.delete(out)
        BlueHydra::ConnectTracker.dropped(out)
        BlueHydra::CliUserInterfaceTracker.increment_le_direct_dropped_count
      end
      self.le_direct_pending[address] = mgmt_le_address_type(le_address_type)
    end

    CONNECT_ORDER = { version: 0, gatt: 1, repeat: 2 }.freeze

    # The next [address, address type] to connect to from le_pending or
    # le_direct_pending, or nil: first those without a version, then those never
    # walked, then repeats, and among equals the one that has waited longest. A
    # device not seen for a while has left, and is dropped here, as is a repeat
    # once a first read is wanted; both are asked for again if they are seen.
    def take_waiting(pending)
      until pending.empty?
        address = pending.each_key.min_by { |waiting| CONNECT_ORDER.fetch(@connect_reasons[waiting], 0) }
        type    = pending.delete(address)
        @connect_reasons.delete(address)
        gone    = BlueHydra::ConnectTracker.gone?(address)
        return [address, type] unless gone || BlueHydra::ConnectTracker.held?(address)
        BlueHydra::ConnectTracker.dropped(address)
        BlueHydra::CliUserInterfaceTracker.increment_le_gone_count if gone
      end
    end

    # Promote as many pending LE devices into the auto-connect list as will fit
    # (up to CONNECT_PENDING_LIMIT). Called during the SCAN phase and on each new
    # request so pending devices flow in as slots free. No TTL sweep - entries
    # are removed event-driven during the CONNECT phase, not by aging here.
    def fill_auto_connect
      return if @hold_connects || @auto_connect_waits
      while self.auto_connect_list.size < CONNECT_PENDING_LIMIT && (waiting = take_waiting(self.le_pending))
        add_to_auto_connect(*waiting)
      end
    end

    # Add one LE device to the kernel auto-connect list (mgmt Add Device,
    # auto-connect action) and record it. Capacity is the caller's
    # responsibility (see fill_auto_connect); this just performs the add.
    #
    # A Timeout::Error from add_device is counted as an add failure and
    # swallowed here rather than left to the discovery loop's generic rescue.
    # The kernel serialises Add Device behind an in-flight LE create-connection,
    # so with a connection attempt pending (longer still when a GATT walk holds
    # a link) the reply can arrive after Mgmt::DEFAULT_TIMEOUT. On device that
    # propagated out of scan_phase as "Discovery loop crashed: mgmt: timed out
    # awaiting reply to opcode 0x0033" and cost a 20s sleep plus a restart of the
    # cycle for one slow device. The address is not re-queued: like a
    # non-success status it is asked for again when next seen.
    # Any other exception still reaches the discovery loop's handler.
    def add_to_auto_connect(address, le_address_type)
      addr_type = mgmt_le_address_type(le_address_type)
      # Read before the send: the reader thread can queue this entry's Device
      # Connected before this thread wakes from the reply, so a stamp read after
      # it could discard the entry's own event as stale.
      event_seq = mgmt.connection_event_seq
      begin
        status = mgmt.add_device(address, addr_type)
      rescue Timeout::Error
        BlueHydra::CliUserInterfaceTracker.increment_auto_connect_add_failed_count
        BlueHydra.logger.warn(
          "mgmt add device for #{address} timed out after " \
          "#{BlueHydra::Mgmt::DEFAULT_TIMEOUT}s awaiting the kernel's reply; skipping it this cycle"
        )
        BlueHydra::ConnectTracker.refused(address)
        return
      end
      if status == BlueHydra::Mgmt::STATUS_SUCCESS
        self.auto_connect_list[address] = {
          address_type: addr_type, added_at: Time.now, connected: false,
          generation: mgmt.controller_generation, event_seq: event_seq
        }
        # Mirror written after the mgmt reply, under the mutex for the store
        # only, so the reader thread's lookup never waits on add_device.
        @auto_connect_mirror_mutex.synchronize { @auto_connect_mirror[address] = addr_type }
        BlueHydra::CliUserInterfaceTracker.increment_auto_connect_added_count
      else
        # a mgmt-level add failure is logged and not re-queued (it is asked for
        # again when next seen); the pending-queue hold is only for the capacity
        # case, which fill_auto_connect handles.
        #
        # INVALID_PARAMS here should now be unreachable: request_leinfo routes
        # non-identity addresses to the direct-connect path instead of letting
        # them reach Add Device. If it shows up again, the address classifier and
        # the kernel have diverged.
        BlueHydra::CliUserInterfaceTracker.increment_auto_connect_add_failed_count
        BlueHydra::ConnectTracker.refused(address)
        BlueHydra.logger.error("mgmt add device failed for #{address} (status #{BlueHydra::Mgmt.status_label(status)})")
      end
    end

    # Remove a single device from the auto-connect list (mgmt Remove Device) and
    # drop our bookkeeping for it.
    #
    # The local entry is dropped unconditionally, even when the mgmt removal
    # fails. This hash doubles as the set of devices the CONNECT phase is still
    # working (connect_phase exits when it empties, fill_auto_connect sizes
    # capacity off it), so keeping a stuck entry would wedge both. The cost of
    # dropping it is that a failed removal leaks the kernel-side hci_conn_params
    # entry: that is host state, so the hci_reset before the next discovery does
    # NOT clear it, and nothing will retry the removal later. To keep a transient
    # failure from leaking a slot we retry once here, then give up and log loudly
    # (a persistent leak eventually starves AUTO_CONNECT_LIMIT).
    #
    # The mirror entry goes with the list entry, before the mgmt Remove Device,
    # so the two never disagree while this thread is blocked on the reply.
    #
    # An entry added before the controller dropped and came back is not
    # removed from the kernel: that list went with the old kernel device
    # (hci_release_dev -> hci_conn_params_clear_all in net/bluetooth/
    # hci_core.c) and the new one starts empty, so Remove Device would only
    # be refused and logged as a leak.
    def remove_from_auto_connect(address)
      entry = self.auto_connect_list.delete(address)
      @auto_connect_mirror_mutex.synchronize { @auto_connect_mirror.delete(address) }
      return unless entry
      return if lost_with_controller?(entry)

      status = mgmt.remove_device(address, entry[:address_type])
      return if status == BlueHydra::Mgmt::STATUS_SUCCESS

      BlueHydra.logger.warn(
        "mgmt remove device failed for #{address} " \
        "(status #{BlueHydra::Mgmt.status_label(status)}), retrying once"
      )

      status = mgmt.remove_device(address, entry[:address_type])
      return if status == BlueHydra::Mgmt::STATUS_SUCCESS

      BlueHydra.logger.error(
        "mgmt remove device retry failed for #{address} " \
        "(status #{BlueHydra::Mgmt.status_label(status)}); dropping it anyway - " \
        "the kernel auto-connect entry for this address may persist"
      )
    end

    # Remove the Add Device entries a shutdown inside a CONNECT phase leaves
    # behind. The shutdown reset does not clear them: hci_conn_params is host
    # state and survives a power cycle, and against emulated peers the kernel
    # reconnected such a device right after power-on, so the controller would go
    # on connecting our devices after we exit. Skipped while the discovery
    # thread, the list's owner, is still unwinding.
    def release_auto_connect
      return if discovery_thread&.alive?
      (auto_connect_list || {}).keys.each { |address| remove_from_auto_connect(address) }
    rescue => e
      BlueHydra.logger.error("auto-connect cleanup on shutdown failed: #{e.message}")
    end

    # Empty the controller's auto-connect list once, before the first CONNECT
    # phase. A crash, a SIGKILL or a shutdown whose discovery thread did not
    # unwind leaves our Add Device entries behind, and the power cycles do not
    # clear them, so the kernel would go on connecting the last run's devices.
    # Remove-all also drops bluetoothd's entries on a shared adapter (see
    # Mgmt#remove_all_devices). Best effort, like configure_no_pairing.
    def clear_stale_auto_connect
      status = mgmt.remove_all_devices
      if status == BlueHydra::Mgmt::STATUS_SUCCESS
        BlueHydra.logger.info("mgmt: cleared the controller's auto-connect list")
      else
        BlueHydra.logger.warn(
          "mgmt: clearing the auto-connect list failed (status #{BlueHydra::Mgmt.status_label(status)})"
        )
      end
    rescue => e
      BlueHydra.logger.error("mgmt: clearing the auto-connect list failed: #{e.message}")
    end

    # Was this auto-connect entry added to a controller that has since dropped
    # and been restored as a new kernel device? An entry that records no
    # generation is taken as current.
    def lost_with_controller?(entry)
      entry.key?(:generation) && entry[:generation] != mgmt.controller_generation
    end

    # Map the parsed le_address_type ("Public"/"Random") to the mgmt Add Device
    # LE address_type byte. Defaults to LE Random when the type is unknown.
    def mgmt_le_address_type(le_address_type)
      le_address_type.to_s =~ /public/i ? BlueHydra::Mgmt::LE_PUBLIC : BlueHydra::Mgmt::LE_RANDOM
    end

    # Drain the mgmt connection-event queue and use each event to manipulate the
    # auto-connect list. Runs only on the discovery thread (sole mutator of
    # auto_connect_list). Disconnect/failed remove the device immediately -
    # faster than any timer (Req 3.5); connected marks the entry connected and
    # keeps it pending; events for addresses we are not tracking, and events
    # applies_to_entry? rejects, are consumed and ignored, so the queue is never
    # cleared: an event at a phase boundary for a tracked device still counts.
    #
    # No GATT handoff happens here. The Mgmt reader thread already handed the
    # Link to the scanner as it dispatched the Device Connected (see
    # install_gatt_handoff), because this pass can run seconds later: the
    # discovery thread sits in synchronous mgmt commands between drains, and an
    # Add Device the kernel serialised behind an in-flight LE connect was
    # measured blocking it for 4.5 s on device - past the 2 s HCI_DISCONN_TIMEOUT
    # an unheld LE Link survives. Handing off here as well would walk the same
    # Link twice for one event. The counter and the success record stay here,
    # on this thread, where a scanner fault on the reader cannot reach them.
    def process_connection_events
      return unless mgmt
      loop do
        event =
          begin
            mgmt.connection_events.pop(true)
          rescue ThreadError
            break # queue empty
          end
        address = event[:address]
        @last_connect_result = Process.clock_gettime(Process::CLOCK_MONOTONIC) if %i[connected failed].include?(event[:type])
        entry   = self.auto_connect_list[address]
        next unless entry # not a device this cycle is tracking
        next unless applies_to_entry?(event, entry)
        case event[:type]
        when :connected
          entry[:connected] = true
          BlueHydra::CliUserInterfaceTracker.increment_auto_connect_connected_count
        when :disconnected
          # queries done for this device -> remove now, beating any timeout
          #
          # No counter moves here, which looks like it should leave `added` short
          # of connected + failed + timeout. It does not: the kernel only
          # disconnects a link that exists, so a Disconnected is always preceded
          # by the Connected that already counted it. Checked against a 17 hour
          # capture - 1073 adds, 930 disconnects of tracked devices, zero of them
          # for a device that had not connected first, and the three counters
          # summed to exactly 1073.
          BlueHydra::ConnectTracker.link_ended(address)
          remove_from_auto_connect(address)
        when :failed
          BlueHydra::CliUserInterfaceTracker.increment_auto_connect_failed_count
          BlueHydra::ConnectTracker.failed(address)
          remove_from_auto_connect(address)
        end
      end
    end

    # Is a connection event for a tracked address about this entry? Entries are
    # LE (Add Device takes LE only), and a dual-mode device's BR/EDR events
    # share its address: seen against emulated peers, the power cycle before a
    # classic info scan made the kernel send Connect Failed for the BR/EDR
    # link hcitool had used, and that struck and removed the device's fresh LE
    # entry. An event queued before the entry was added (seq at or below its
    # stamp) belongs to an earlier link. An entry with no stamp is taken as
    # fresh.
    def applies_to_entry?(event, entry)
      return false if event[:address_type] == BlueHydra::Mgmt::ADDR_TYPE_BREDR
      event[:seq] > (entry[:event_seq] || 0)
    end

    # Remove every remaining auto-connect entry (mgmt Remove Device) so the
    # in-memory list matches the kernel state at the end of a CONNECT phase.
    def clear_auto_connect
      self.auto_connect_list.each do |address, entry|
        # Anything still here that never connected got neither a Device Connected
        # nor a Connect Failed - the kernel simply never saw it advertise inside
        # the window. Counted so the CUI can account for every add: without this
        # those devices vanish from the arithmetic entirely.
        #
        # Also a strike: we asked the kernel to connect it and nothing came back,
        # which is the same "no answer" the direct path counts as unreachable.
        #
        # Unless the controller dropped since the add: the kernel's list went
        # with it, so the device was never given its chance. That is counted
        # apart as lost, and is no evidence about the device.
        if entry[:connected]
          BlueHydra::ConnectTracker.link_ended(address)
        elsif lost_with_controller?(entry)
          BlueHydra::CliUserInterfaceTracker.increment_auto_connect_lost_count
          BlueHydra::ConnectTracker.dropped(address)
        else
          BlueHydra::CliUserInterfaceTracker.increment_auto_connect_timeout_count
          if connects_went_quiet?
            BlueHydra::ConnectTracker.failed(address)
          else
            BlueHydra::ConnectTracker.missed_turn(address)
          end
        end
      end
      self.auto_connect_list.keys.each { |address| remove_from_auto_connect(address) }
      # Each removal above already took its mirror entry with it; this makes
      # "list empty => mirror empty" hold unconditionally at the phase boundary.
      @auto_connect_mirror_mutex.synchronize { @auto_connect_mirror.clear }
    end

    # Did the kernel have time to hear a silent device? It makes one LE
    # connection at a time, so while others keep coming up the rest of the list
    # is waiting for a turn, not failing to answer.
    def connects_went_quiet?
      @last_connect_result.nil? ||
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - @last_connect_result >= L2CAP_CONNECT_TIMEOUT
    end

    # The classic drain ends when its queues are empty, or once it has had
    # DISCOVERY_OFF_BUDGET and a whole discovery pass is owed. The rest waits for
    # the next cycle, so that twenty classic devices found by one inquiry do not
    # hold up scanning and every LE connect for half a minute.
    def classic_drain_over?(started)
      return true if info_scan_queue.empty? && l2ping_queue.empty?
      Time.now - started >= DISCOVERY_OFF_BUDGET && full_pass_owed?
    end

    # DIRECT-CONNECT phase: reach the LE devices mgmt Add Device cannot accept
    # (private addresses) by connecting to them ourselves.
    #
    # Runs with discovery suppressed, in batches of LE_DIRECT_CONNECT_PARALLEL.
    # Between batches it hands the radio back to scanning when the discovery-off
    # budget is spent, exactly as the classic drain does. resume_discovery_if_
    # over_budget re-arms discovery (which clears the suppression flag), so every
    # batch re-disables it first.
    #
    # Yielding between batches is not enough on its own, because a single batch
    # can outlast the budget by itself - so each batch also carries the deadline
    # and abandons whatever has not answered by it. That is what actually bounds
    # contiguous discovery-off time here (before the deadline, an on-device run
    # showed a 36s window against a 6s budget). It is a bound rather than a
    # routine event: a later 17 hour run abandoned none of 1103 attempts.
    def le_direct_connect_phase
      started   = Time.now
      batches   = 0
      devices   = 0
      off_since = Time.now

      # The rest of the backlog waits for the next cycle once a pass is owed.
      until self.le_direct_pending.empty? || (batches > 0 && full_pass_owed?)
        off_since = resume_discovery_if_over_budget(off_since)
        disable_scan_before_connect

        # Deadline from how long discovery has ACTUALLY been off, so a batch
        # inherits whatever the preceding phase already spent rather than getting
        # a fresh budget of its own.
        off_for  = mgmt ? mgmt.discovery_off_for : 0.0
        deadline = Time.now + [DISCOVERY_OFF_BUDGET - off_for, 0.5].max

        batches += 1
        devices += run_le_direct_batch(deadline)
      end

      # Instrumentation: the on-device capture showed windows far longer than this
      # phase should allow, with an 18s stretch of no radio activity that the
      # aggregate counters could not explain. Logging the phase's own duration
      # against the real off-time attributes that gap on the next run.
      BlueHydra.logger.info(
        "le_direct_connect_phase: %d batches, %d devices, took %.2fs, discovery off %.2fs at exit" %
        [batches, devices, Time.now - started, mgmt ? mgmt.discovery_off_for : 0.0]
      )
    ensure
      # A phase must never hand back a controller with discovery off. Without
      # this, the window simply continues into the classic drain, which is part of
      # how a single window reached 35s on device.
      resume_discovery_after_connects
    end

    # Put discovery back on unconditionally. Best effort: this runs in an ensure,
    # so a failure here must not mask whatever the phase was already raising.
    # ControllerAbsentError is no StandardError and passes through, replacing
    # whatever the phase was raising, which is right because the process is
    # exiting on it.
    def resume_discovery_after_connects
      return unless mgmt
      warn_resume_failed("after connect phase", mgmt.start_discovery)
    rescue => e
      BlueHydra.logger.error("failed to resume discovery after connect phase: #{e.message}")
    end

    # A mid-cycle resume that fails only warns. It cannot be the fatal case: the
    # cycle's own start_discovery already succeeded, so a refusal here is new and
    # most likely transient (the controller busy servicing a connect). If it is
    # not transient, the next cycle's start is where it becomes fatal.
    def warn_resume_failed(context, status)
      return if BlueHydra::Mgmt.discovery_on?(status)
      BlueHydra.logger.warn(
        "mgmt resume discovery #{context} failed (status #{BlueHydra::Mgmt.status_label(status)})"
      )
    end

    # Note the one non-SUCCESS Start Discovery status that is still a success.
    #
    # Worth a line rather than silence: it says a reader-thread re-arm turned
    # discovery on before this cycle's own request got there, which is the only
    # way discovery ends up running without the caller having started it.
    def note_discovery_already_on(status)
      return unless status == BlueHydra::Mgmt::STATUS_BUSY
      BlueHydra.logger.debug(
        "mgmt: start discovery answered #{BlueHydra::Mgmt.status_label(status)}, " \
        "discovery was already running (a re-arm got there first)"
      )
    end

    # Start Discovery came back unsuccessful. Decide between retrying and dying,
    # and return the status discovery actually ended up with.
    #
    # The first cycle gets NO retry. Nothing has ever worked at that point, so a
    # refusal is a standing problem - a disabled transport, the wrong device, a
    # controller that never came up - and waiting will not change it. That is the
    # DART case, where the unit ran for hours answering REJECTED to everything.
    #
    # Afterwards the controller has demonstrably started discovery at least once,
    # so a refusal is treated as transient and retried after a pause. Only when
    # every one of START_DISCOVERY_ATTEMPTS is refused is it taken as a standing
    # problem rather than a blip.
    #
    # A BUSY answer never gets here, and the retry loop is why that matters. BUSY
    # means discovery is ALREADY RUNNING, so no amount of retrying can clear it -
    # each pause just gives the reader thread longer to keep discovery alive, and
    # the next attempt is refused for the same reason. It killed a 48 hour run at
    # two attempts, then a nine minute run at three, both times while Device Found
    # events were still arriving: more attempts only moved the deadline.
    # Mgmt.discovery_on? settles it at the door instead.
    def retry_start_discovery(status)
      discovery_failed_fatal(status, attempts: 1) unless @discovery_ever_started

      attempts = 1
      while attempts < START_DISCOVERY_ATTEMPTS
        BlueHydra.logger.warn(
          "mgmt start discovery failed (status #{BlueHydra::Mgmt.status_label(status)}) " \
          "on attempt #{attempts} of #{START_DISCOVERY_ATTEMPTS}, " \
          "retrying in #{START_DISCOVERY_RETRY_DELAY}s"
        )
        sleep START_DISCOVERY_RETRY_DELAY

        attempts += 1
        status = mgmt.start_discovery
        if BlueHydra::Mgmt.discovery_on?(status)
          BlueHydra.logger.info("mgmt start discovery recovered on attempt #{attempts}")
          return status
        end
      end

      discovery_failed_fatal(status, attempts: attempts)
    end

    # Start Discovery failed for good, which means this process cannot do its job
    # at all. Say so at fatal, notify (Pulse and Stream Builder, each when
    # enabled), and exit non-zero so the supervisor restarts or flags the unit
    # rather than leaving it running and silently blind.
    #
    # exit from this thread does terminate the process - same as
    # bluez_not_ready_fatal.
    def discovery_failed_fatal(status, attempts: 1)
      label   = BlueHydra::Mgmt.status_label(status)
      # attempts == 1 is only reachable on the first cycle, which gets no retries
      context = attempts > 1 ? "#{attempts} times in a row" : "on the first discovery cycle"
      message = "mgmt start discovery failed #{context} on #{BlueHydra.config["bt_device"]} " \
                "(status #{label}), Blue Hydra cannot discover anything and is exiting"

      BlueHydra.logger.fatal(message)
      if mgmt && mgmt.enabled_transports
        BlueHydra.logger.fatal(
          "mgmt: enabled transports at the time of failure: " \
          "#{mgmt.enabled_transports.empty? ? 'none' : mgmt.enabled_transports.join('+')}"
        )
      end
      puts message unless BlueHydra.daemon_mode

      BlueHydra.send_event('blue_hydra',
        {key: 'blue_hydra_start_discovery_failed',
        title: 'Blue Hydra Could Not Start Discovery',
        message: message,
        severity: 'FATAL'
        })
      exit 1
    end

    # Seconds one hcitool info may run.
    HCITOOL_INFO_TIMEOUT = 4

    # One classic info scan: hcitool info against the queued address. Errors
    # are captured, stdout is not (what matters reaches btmon). Tried once
    # without a reset, and reset and retried only if the connection itself
    # failed (stage B).
    #
    # A first failure is tried once more by itself (queue_classic_retries): a
    # discoverable device may not turn up in the next inquiries.
    def run_classic_info_scan(command)
      address  = command[:address]
      reported = false
      answered = nil
      return if BlueHydra::ConnectTracker.held?(address, :classic)

      # stop scanning before the classic connection (stage C will revisit
      # whether classic connects actually need this).
      disable_scan_before_connect

      info_errors = scan_with_reset_retry do
        result = BlueHydra::Command.execute3("hcitool -i #{BlueHydra.config["bt_device"]} info #{command[:address]}", HCITOOL_INFO_TIMEOUT)
        # Present at start (start_discovery_thread checks), so removed or made
        # unexecutable since.
        hcitool_missing_fatal(result[:stderr]) if BlueHydra::Command.not_run?(result)
        answered = result[:exit_code] == 0
        result[:stderr]
      end

      reported = true
      if answered
        BlueHydra::ConnectTracker.succeeded(address, :info)
      else
        first = BlueHydra::ConnectTracker.strikes(address, :info).zero?
        BlueHydra::ConnectTracker.failed(address, :classic, retrying: first)
        @classic_retries[address] = Time.now + BlueHydra::ConnectTracker::FAILED_RETRY_INTERVAL if first
      end

      return unless info_errors
      if info_errors.chomp =~ /connect: No route to host/i
        # We could handle this as negative feedback if we want
      elsif info_errors.chomp =~ /create connection: Input\/output error/i
        # We failed to connect, not sure why, not sure we care
      else
        BlueHydra.logger.error("Error with info command... #{command.inspect}")
        info_errors.split("\n").each do |ln|
          BlueHydra.logger.error(ln)
        end
      end
    ensure
      BlueHydra::ConnectTracker.dropped(address, :classic) unless reported
    end

    # Put classic devices whose one retry is due back on info_scan_queue.
    def queue_classic_retries
      due = @classic_retries.select { |_, at| at <= Time.now }.keys
      due.each do |address|
        @classic_retries.delete(address)
        info_scan_queue.push({command: :info, address: address})
      end
    end

    # Classic info scans run hcitool, which BlueZ ships only among its
    # deprecated tools, so a host can lack it. Without it this process cannot
    # do the classic half of its job, so it is fatal for as long as info scans
    # depend on hcitool (TODO item 4 replaces it). --no-info turns info scans
    # off and needs no hcitool. Called on the main thread at start, or on the
    # discovery thread if hcitool goes away mid-run; exit from either ends the
    # process.
    def hcitool_missing_fatal(detail)
      message = "hcitool could not be found or run (#{detail}). Blue Hydra needs it for classic info " \
                "scans: install BlueZ's deprecated tools (Gentoo net-wireless/bluez[deprecated], " \
                "Alpine bluez-deprecated, Debian/Ubuntu bluez) or run with --no-info to disable info scans"
      BlueHydra.logger.fatal(message)
      puts message unless BlueHydra.daemon_mode
      BlueHydra.send_event('blue_hydra',
        {key: 'blue_hydra_hcitool_missing',
        title: 'Blue Hydra Cannot Run hcitool',
        message: message,
        severity: 'FATAL'
        })
      exit 1
    end

    # BlueHydra::Mgmt has already tried to recover and could not: an absent
    # controller did not come back, or rfkill failed on a present one. Either
    # way this process cannot do its job, so log fatal, notify and exit 1.
    # exit 1 from a thread other than the main one (the discovery thread, or
    # for an absent controller the Mgmt presence watcher through
    # on_controller_gone) raises SystemExit in the main thread, whose ensure
    # in bin/blue_hydra runs Runner#stop.
    def bluez_not_ready_fatal(error)
      device = BlueHydra.config["bt_device"]
      if error.is_a?(ControllerAbsentError)
        message = format(
          "%s has been absent for %ds and did not come back. Check the kernel log (dmesg) " \
          "for a controller reset or USB re-enumeration, then replug the adapter or reboot",
          device, error.absent_seconds.round
        )
        console = [message]
      else
        message = "Bluez reported #{device} not ready and failed to power it back on"
        console = ["Bluez reported #{device} not ready and failed to power it back on",
                   "Try removing and replugging the card, or toggling rfkill on and off"]
      end
      unless BlueHydra.daemon_mode
        self.cui_thread.kill if self.cui_thread
        console.each { |line| puts line }
      end
      BlueHydra.logger.fatal(message)
      BlueHydra.send_event('blue_hydra',
        {key: 'blue_hydra_bluez_error',
        title: 'Blue Hydra Encountered Bluez Error',
        message: message,
        severity: 'FATAL'
        })
      exit 1
    end

    # Connect to one batch from the backlog, refilled from it as connects end, and
    # return how many devices that was. Whatever ends it, no device that was taken
    # off the backlog may stay behind as waiting.
    def run_le_direct_batch(deadline)
      taken   = next_le_direct_batch
      results = {}
      return 0 if taken.empty?
      results = le_connect.connect_batch(taken.dup, deadline) do
        take_waiting(self.le_direct_pending)&.tap { |address, type| taken[address] = type }
      end
      record_le_direct_results(results)
      results.size
    ensure
      (taken.keys - results.keys).each { |address| BlueHydra::ConnectTracker.dropped(address) }
    end

    # Take up to LE_DIRECT_CONNECT_PARALLEL entries off the backlog. A device
    # that is still around is asked for again when it is next seen, rather than
    # being retried from the queue.
    def next_le_direct_batch
      batch = {}
      while batch.size < LE_DIRECT_CONNECT_PARALLEL && (waiting = take_waiting(self.le_direct_pending))
        batch.store(*waiting)
      end
      batch
    end

    # Fold one batch's outcomes into the counters. A raised link is the win
    # condition (HciCommand reads the version off it); unreachable, error,
    # conn_limit and abandoned-at-the-deadline are all just "no version this
    # time". Abandoned is counted separately because a rising abandoned count
    # means the budget is the binding constraint, which is a different problem
    # from devices not answering. Conn_limit is counted separately because it
    # means the local controller is out of LE connection slots - the GATT Walks
    # hold Links open past our own hold - which is a tuning problem
    # (gatt_walk_parallel), not a device problem.
    def record_le_direct_results(results)
      results.each do |address, outcome|
        case outcome
        when :connected
          BlueHydra::CliUserInterfaceTracker.increment_le_direct_connected_count
          BlueHydra::ConnectTracker.link_ended(address)
        when :abandoned
          BlueHydra::CliUserInterfaceTracker.increment_le_direct_abandoned_count
          # deliberately NOT a strike: we ran out of budget and stopped waiting,
          # which is no evidence about the device. Striking here would write off
          # devices for being unlucky about batch ordering.
          BlueHydra::ConnectTracker.missed_turn(address)
          BlueHydra.logger.debug("le_connect: #{address} -> abandoned at deadline")
        when :passed_over
          BlueHydra::CliUserInterfaceTracker.increment_le_direct_passed_over_count
          BlueHydra::ConnectTracker.missed_turn(address)
          BlueHydra.logger.debug("le_connect: #{address} -> passed over for other devices")
        when :conn_limit
          BlueHydra::CliUserInterfaceTracker.increment_le_direct_conn_limit_count
          # deliberately NOT a strike: EMLINK is the kernel's translation of HCI
          # 0x09 Connection Limit Exceeded (see LeConnect::CONN_LIMIT_ERRORS),
          # which is the LOCAL controller refusing because it has no slot left.
          # We never got as far as asking the device, so this is no evidence
          # about it; striking would write off devices for the Walks' held Links.
          BlueHydra::ConnectTracker.refused(address)
          BlueHydra.logger.debug("le_connect: #{address} -> conn_limit (controller connection limit)")
        when :error
          # Kept apart from unreachable deliberately. An error is a local socket
          # problem - we never got to ask the device - whereas unreachable means
          # we asked and it did not answer. Lumping them together hid a socket
          # bug for a whole device run: every connect was reported "failed" while
          # the links were actually coming up fine.
          BlueHydra::CliUserInterfaceTracker.increment_le_direct_error_count
          BlueHydra::ConnectTracker.failed(address)
          BlueHydra.logger.debug("le_connect: #{address} -> error")
        else
          BlueHydra::CliUserInterfaceTracker.increment_le_direct_failed_count
          BlueHydra::ConnectTracker.failed(address)
          BlueHydra.logger.debug("le_connect: #{address} -> #{outcome}")
        end
      end
    end

    # Stop device discovery/scanning via the mgmt API before an info-scan
    # connection attempt. See the call site in start_discovery_thread for the
    # full rationale (in short: hcitool's LE Create Connection is rejected with
    # "Command Disallowed" while the controller is still scanning). Best effort:
    # any failure is logged and swallowed so a flaky mgmt socket never blocks
    # the info scan. ControllerAbsentError is no StandardError and passes
    # through.
    #
    # TODO: remove this in a future release to improve speed. Once the info-scan
    # connection is itself driven through the mgmt API (cooperatively with
    # bluetoothd) this explicit per-connect stop is redundant, and its extra
    # socket round-trip is pure added latency in the scan/info-scan cycle.
    def disable_scan_before_connect
      mgmt.stop_discovery
    rescue => e
      BlueHydra.logger.error("mgmt stop discovery before connect failed: #{e.message}")
    end

    # helper method to reset the interface as needed
    #
    # Uses the kernel Bluetooth mgmt API (Set Powered off then on) instead of
    # shelling out to `hciconfig reset` + `bluetoothctl power on`. Powering the
    # controller off clears its state (open connections, scanning) and powering
    # it back on readies it - the cooperative, kernel-level equivalent of the
    # old reset that no longer needs bluetoothd on the dbus. If the controller
    # is not ready, BlueHydra::Mgmt recovers internally (power on, rfkill, or holding the
    # command while an absent controller comes back and is restored) and, if
    # that fails, raises BluezNotReadyError for start_discovery_thread to
    # escalate.
    #
    # Powering off drops every Link, and with it every GATT Walk in flight, so
    # with defer_for_walks (the default) the reset first waits for the walks to
    # end - the Reset_Deferral, bounded by gatt_walk_timeout (Requirement 3.9).
    # The wait lives here rather than at the call sites so the cycle-start
    # reset in run_mgmt_discovery, the pre-classic-drain reset and
    # scan_with_reset_retry are all covered by one edit and a future caller
    # cannot forget it. Only the shutdown reset in #stop passes false: by then
    # gatt_scanner.shutdown has closed every bearer and there is nothing left
    # to wait for (Requirement 14.2). Nothing about the mgmt sequence changes:
    # the wait issues no command, so Set Powered off is still the first thing
    # on the wire, and with gatt_scan off gatt_scanner is nil and this is the
    # pre-feature sequence byte for byte (Requirement 1.9).
    def hci_reset(defer_for_walks: true)
      defer_reset_for_walks if defer_for_walks && gatt_scanner

      status = mgmt.set_powered(false)
      BlueHydra.logger.error("mgmt power off failed (status #{BlueHydra::Mgmt.status_label(status)})") unless status == BlueHydra::Mgmt::STATUS_SUCCESS

      # No pause is needed on either side of the power on. The power-off reply
      # comes from inside hci_dev_close_sync, after HCI_UP is cleared, and the
      # power on is queued behind the rest of that close (hci_cmd_sync_submit);
      # its own reply comes once the controller is up (see Mgmt#power_on for
      # the exception).
      status = mgmt.set_powered(true)
      BlueHydra.logger.error("mgmt power on failed (status #{BlueHydra::Mgmt.status_label(status)})") unless status == BlueHydra::Mgmt::STATUS_SUCCESS
    end

    # thread responsible for sending interesting commands to the hci device so
    # that interesting things show up in the btmon ouput
    def start_discovery_thread
      # Checked here, on the thread that called start, so a host without
      # hcitool stops before any discovery thread exists rather than crashing
      # its loop on every cycle that has a classic device to scan.
      if BlueHydra.info_scan && BlueHydra::Command.which("hcitool").nil?
        hcitool_missing_fatal("not on PATH")
      end

      BlueHydra.logger.info("Discovery thread starting")
      self.discovery_thread = Thread.new do
        begin

          # Open a single mgmt control socket for the life of the discovery
          # thread and reuse it for every command (reset, discovery, disable
          # scan). BlueHydra::Mgmt opens lazily on first use and transparently
          # reopens if the socket is ever closed unexpectedly, so we just hold
          # the instance here and close it in #stop. A controller that resets
          # and drops off the bus is waited for (Mgmt::CONTROLLER_RETURN_TIMEOUT)
          # and restored by Mgmt's presence watcher, while this thread's
          # commands are held. A wait that times out comes back here as the one
          # FATAL, from the watcher thread, wherever this thread is.
          self.mgmt = BlueHydra::Mgmt.new(mgmt_index, wait_for_controller: true,
                                          address: BlueHydra::LOCAL_ADAPTER_ADDRESS,
                                          identify: ->(index) { BlueHydra::ControllerKey.read(index) })
          self.mgmt.on_controller_gone = ->(error) { bluez_not_ready_fatal(error) }
          self.mgmt.on_controller_restored = lambda do |index|
            follow_controller(index)
            self.hci&.controller_restored
            @discovery_wake.ring
          end
          self.mgmt.on_connection_event = -> { @discovery_wake.ring }

          # Dedicated raw-HCI reader that issues Read Remote Version Information
          # for each LE connection the kernel opens (the kernel auto-reads LE
          # features but never the version). Its own thread keeps this as close
          # to real time as possible so the command lands inside the brief
          # connected window. Closed in #stop alongside mgmt.
          self.hci = BlueHydra::HciCommand.new(-> { self.mgmt.index })
          self.hci.start

          # Native L2CAP reachability probe (replaces the external l2ping
          # subprocess). Reused for every l2ping-queue entry this thread drains.
          l2ping_probe = BlueHydra::L2Ping.new(mgmt_index, connect_timeout: L2CAP_CONNECT_TIMEOUT)

          # GATT walks over the LE links the two connect paths raise. Built
          # only when gatt_scan is on; left nil otherwise so the handoffs here
          # and in LeConnect are no-ops, the CUI renders zero counters and
          # hci_reset adds no wait. The walkers ask link_up? before every
          # bearer connect, because an L2CAP connect with no Link up CREATES one
          # (l2cap_chan_connect -> hci_connect_le_scan) - radio activity this
          # feature must not add. Routed through the accessor rather than
          # capturing the Mgmt instance so it follows whatever mgmt the runner
          # holds (Mgmt reopens its socket in place; self.mgmt is assigned once).
          #
          # cui_name_queue is handed over only while the operator CUI is active
          # - the guard the parser thread's update_cui_status sits behind - and
          # is nil otherwise, so with the CUI off the scanner queues no Device
          # Name and the parser thread's drain_cui_names has nothing to find.
          if BlueHydra.config["gatt_scan"]
            self.gatt_scanner = BlueHydra::GattScanner.new(
              hci_index:      mgmt_index,
              result_queue:   self.result_queue,
              cui_name_queue: (BlueHydra.daemon_mode && !BlueHydra.file_api) ? nil : self.cui_name_queue,
              link_up:        ->(address) { self.mgmt.link_up?(address) },
              local_identity: -> { le_identity }
            )
          end

          # The Auto_Connect_Path handoff, off the Mgmt reader thread. Installed
          # here, where both mgmt and the scanner exist; a no-op (nothing set on
          # mgmt) when the scanner was not built, so with gatt_scan off the
          # reader's connection-event handling is the pre-feature one.
          install_gatt_handoff

          # Direct LE connects for private-address devices, which mgmt Add Device
          # rejects outright. Held on the runner because the DIRECT-CONNECT phase
          # runs out of run_mgmt_discovery rather than inline here. Given the
          # scanner so its own :connected outcomes are walked too (nil when
          # gatt_scan is off).
          self.le_connect = BlueHydra::LeConnect.new(
            mgmt_index, connect_timeout: L2CAP_CONNECT_TIMEOUT,
            version_read: ->(address, timeout) { self.hci.await_version(address, timeout) },
            gatt_scanner: self.gatt_scanner,
            local_identity: -> { le_identity }
          )

          # Turn on every transport the controller supports but has switched off,
          # and settle on a discovery type covering only what ends up enabled.
          # Start Discovery validates its type against the ENABLED transports, so
          # a controller with LE supported-but-disabled answers REJECTED to the
          # interleaved request and no discovery runs at all. Logs the
          # controller's supported/current settings, which is the first thing to
          # look at when a device scans nothing. Best effort.
          mgmt.ensure_transports_enabled

          # We only read device info, never bond. Configure the controller
          # non-bondable + NoInputNoOutput once so info/reachability connects
          # don't create bonds or trigger PIN/passkey prompts (the mgmt reader
          # also auto-rejects any pairing-request events). Best effort.
          mgmt.configure_no_pairing
          power_on_for_identity
          refresh_le_identity

          clear_stale_auto_connect

          if BlueHydra.info_scan
            discovery_time = 30
          else
            discovery_time = 60
          end

          loop do
            generation = mgmt.controller_generation
            begin

              # Reset before the classic connect phase, when there is classic
              # info / l2ping work to do. SAFE here: the previous CONNECT phase
              # removed its auto-connect entries, so no auto-connect is in
              # progress for the power cycle to interrupt. Restores the clean
              # controller state classic connects benefit from (same rationale
              # as the pre-discovery reset).
              queue_classic_retries
              unless info_scan_queue.empty? && l2ping_queue.empty?
                hci_reset
              end

              # clear the queues. Track when discovery went off so we can yield
              # back to scanning between operations if the drain runs long
              # (bounds contiguous discovery-off time to DISCOVERY_OFF_BUDGET).
              off_since = drain_started = Time.now
              until classic_drain_over?(drain_started)
                # clear out entire info scan queue first
                until info_scan_queue.empty? || classic_drain_over?(drain_started)
                  # yield to discovery between ops if we have been off too long
                  off_since = resume_discovery_if_over_budget(off_since)
                  BlueHydra.logger.debug("Popping off info scan queue. Depth: #{ info_scan_queue.length}")

                  # grab a command out of the queue to run
                  command = info_scan_queue.pop
                  case command[:command]
                  when :info # classic mode devices
                    run_classic_info_scan(command)

                  else
                    # LE info scans no longer come through this queue; they are
                    # serviced during the SCAN phase (see scan_phase /
                    # service_le_info_scans). Anything else is unexpected.
                    BlueHydra.logger.error("Invalid command detected... #{command.inspect}")
                  end

                end

                # run 1 l2ping a time while still checking if info scan queue
                # is empty
                unless l2ping_queue.empty?
                  # yield to discovery between ops if we have been off too long
                  off_since = resume_discovery_if_over_budget(off_since)
                  # Disable scanning before the l2ping connection, same as the
                  # info-scan connect above (stage C will revisit this).
                  disable_scan_before_connect

                  BlueHydra.logger.debug("Popping off l2ping queue. Depth: #{ l2ping_queue.length}")
                  command = l2ping_queue.pop
                  # Native L2CAP reachability probe replaces shelling out to
                  # l2ping: it pages the device (raising the ACL link that btmon
                  # captures for parsing) and returns as soon as reachability is
                  # known, with no echo exchange. A socket-level :error is
                  # treated as reset-worthy so scan_with_reset_retry hci_resets
                  # and retries once, mirroring the old connect-failure retry;
                  # :reachable / :unreachable need no retry.
                  probe_error = scan_with_reset_retry do
                    l2ping_probe.reach?(command[:address]) == :error ? "create connection: I/O error" : nil
                  end
                  if probe_error
                    BlueHydra.logger.error("Error with l2ping probe... #{command.inspect}")
                  end
                end
              end

              # NOTE: we used to hci_reset (power-cycle) here before every
              # discovery cycle. That is unnecessary now that discovery is
              # continuous (the mgmt reader thread re-arms it) - power-cycling
              # just tore the adapter down and re-initialized it each loop and
              # fought the continuous scan. Removed (item 9, stage A). Resets now
              # only happen on actual error/recovery paths.

              # hot loop avoidance, but run right before discovery to avoid any delay between discovery and info scan
              sleep HOT_LOOP_PAUSE

              refresh_le_identity_if_restored

              # run a discovery cycle via the kernel mgmt API (replaces the
              # external dbus test-discovery helper)
              run_mgmt_discovery(discovery_time)

            rescue BluezNotReadyError => e
              bluez_not_ready_fatal(e)
            rescue MgmtSocketError => e
              # BlueHydra::Mgmt already emitted a specific socket-error event
              # before giving up, so don't send a duplicate generic one here.
              # Back off and let the loop retry - the adapter may re-enumerate.
              BlueHydra.logger.error("mgmt control socket unrecoverable, #{retry_pause_text} (#{e.message})")
              pause_until_restored(generation)
            rescue => e
              BlueHydra.logger.error("Discovery loop crashed: #{e.message}")
              e.backtrace.each do |x|
                BlueHydra.logger.error("#{x}")
              end
              BlueHydra.send_event('blue_hydra',
              {key: 'blue_hydra_discovery_loop_error',
              title: 'Blue Hydras Discovery Loop Encountered An Error',
              message: "Discovery loop crashed: #{e.message}",
              severity: 'ERROR'
              })
              BlueHydra.logger.error("Discovery loop #{retry_pause_text}")
              pause_until_restored(generation)
            end
          end

        rescue ControllerAbsentError => e
          # The presence watcher has already handed this to
          # bluez_not_ready_fatal through on_controller_gone, and the process
          # is exiting. Ending here keeps it to one FATAL.
          BlueHydra.logger.debug("Discovery thread ending: #{e.message}")
        rescue BluezNotReadyError => e
          # Transport and pairing setup run before the loop and outside its
          # rescue. Without this, rfkill failing there would end the thread
          # with blue_hydra_discovery_thread_error and no exit.
          bluez_not_ready_fatal(e)
        rescue => e
          BlueHydra.logger.error("Discovery thread #{e.message}")
          e.backtrace.each do |x|
            BlueHydra.logger.error("#{x}")
          end
          BlueHydra.send_event('blue_hydra',
          {key: 'blue_hydra_discovery_thread_error',
          title: 'Blue Hydras Discovery Thread Encountered An Error',
          message: "Discovery thread error: #{e.message}",
          severity: 'ERROR'
          })
        end
      end
      watch_thread(:discovery_thread)
    end

    # One ubertooth scan, reporting each address as soon as it is known. The
    # tool's closing list repeats them all, which refreshes last_seen.
    def ubertooth_scan
      survey = BlueHydra::UbertoothSurvey.new
      output = BlueHydra::Command.execute3(@ubertooth_command, 60) do |line|
        address = survey.address(line)
        next unless address

        # note that things here are being manually [array] wrapped
        # so that they follow the data patterns set by the parser
        result_queue.push({
          address:      [address],
          last_seen:    [Time.now.to_i],
          classic_mode: [true]
        })

        push_to_queue(:classic, address)
      end
      return unless output[:stderr]

      BlueHydra.logger.error("Error with ubertooth-{scan,rx}..")
      output[:stderr].split("\n").each do |ln|
        BlueHydra.logger.error(ln)
      end
    end

    # thread to manage the ubertooth device where available
    def start_ubertooth_thread
      BlueHydra.logger.info("Ubertooth thread starting")
      self.ubertooth_thread = Thread.new do
        begin
          loop do
            begin
              # Do a scan with ubertooth
              ubertooth_reset = BlueHydra::Command.execute3("ubertooth-util -U #{BlueHydra.config["ubertooth_index"]} -r")
              if ubertooth_reset[:stderr]
                BlueHydra.logger.error("Error with ubertooth-util -r...")
                ubertooth_reset[:stderr].split("\n").each do |ln|
                  BlueHydra.logger.error(ln)
                end
              end

              self.scanner_status[:ubertooth] = Time.now.to_i unless BlueHydra.daemon_mode
              ubertooth_scan

              # scan with ubertooth for 40 seconds, sleep for 1, reset, repeat
              sleep 1
            end
          end
        end
      end
    end

    # thread to manage the CUI output where availalbe
    def start_cui_thread
      BlueHydra.logger.info("Command Line UI thread starting")
      self.cui_thread = Thread.new do
        cui  = BlueHydra::CliUserInterface.new(self)
        cui.help_message
        cui.cui_loop
      end
    end

    # thread to manage the CUI output where availalbe
    def start_api_thread
      BlueHydra.logger.info("API thread starting")
      self.api_thread = Thread.new do
        api  = BlueHydra::CliUserInterface.new(self)
        api.api_loop
      end
    end

    # helper method to push addresses intothe scan queues with a little
    # Whether a device may be scanned over the classic (BR/EDR) info path.
    #
    # Guards the classic info_scan_queue against devices whose classic_mode is
    # spurious/stale, so a futile classic connect (page timeout + hci_reset +
    # retry, which starves discovery) is never enqueued for a device that does
    # not actually speak BR/EDR:
    #
    #   1. A random/static LE address is not a BR/EDR public identity and can
    #      never be reached by classic paging - reject outright.
    #   2. An LE device flagged classic_mode but carrying NO positive classic
    #      evidence (no class-of-device from a BR/EDR inquiry, no classic
    #      features) has a stray/stale classic_mode - e.g. persisted from an
    #      older buggy run, or set by a transport-agnostic event. classic_mode
    #      only legitimately becomes true via a BR/EDR inquiry, which always
    #      carries class-of-device, so genuine classic and dual-mode devices
    #      still pass; only LE-only devices with a bogus flag are rejected.
    def classic_scannable?(device)
      return false if device.le_address_type.to_s =~ /Random/i
      return false if device.le_mode && !classic_evidence?(device)
      true
    end

    # True when a device carries positive evidence of a real BR/EDR presence:
    # class-of-device (only ever set from a classic inquiry result) or classic
    # features (only ever read over a classic connection). Used by
    # classic_scannable? to tell a genuine dual-mode device from an LE-only
    # device that was wrongly tagged classic_mode.
    def classic_evidence?(device)
      [device.classic_class,
       device.classic_major_class,
       device.classic_features_bitmap].any? do |v|
        v && (v.respond_to?(:empty?) ? !v.empty? : !v.to_s.empty?)
      end
    end

    # A device was seen: queue it for a connection if there is anything to ask
    # it that has not succeeded within info_scan_rate, failed a moment ago or
    # failed too often. BlueHydra::ConnectTracker holds those rules, and from
    # here on the device as waiting, until the discovery thread reports how the
    # connection ended.
    def push_to_queue(mode, address, le_address_type = nil)
      return unless BlueHydra.info_scan && BlueHydra.config["info_scan_rate"].to_i > 0

      case mode
      when :classic
        # use uap_lap for tracking classic devices
        track_addr = address.split(":")[2,4]

        # do not send local adapter to be scanned y(>_<)y
        return if track_addr == BlueHydra::LOCAL_ADAPTER_ADDRESS.split(":")[2,4]
        return unless BlueHydra::ConnectTracker.ask_info(address)
        info_scan_queue.push({command: :info, address: address, le_address_type: le_address_type})
      when :le
        # do not send local adapter to be scanned y(>_<)y
        return if address == BlueHydra::LOCAL_ADAPTER_ADDRESS
        reason = BlueHydra::ConnectTracker.ask_le(address, gatt: !gatt_scanner.nil?,
                                                  hash_retry: BlueHydra::GattTracker.hash_retry_connect_due?(address))
        return unless reason
        # The flag is spent here, so a retry connection that never yields a Walk
        # is not asked for again.
        BlueHydra::GattTracker.hash_retry_connect_issued(address)
        # LE goes on its own queue, serviced during discovery (auto-connect
        # wants scanning on), separate from the classic queue which is drained
        # in a discovery-off phase.
        le_info_scan_queue.push({command: :leinfo, address: address, le_address_type: le_address_type, reason: reason})
        @discovery_wake.ring
      end
    end

    # thread responsible for chunking up btmon output to be parsed
    def start_chunker_thread
      BlueHydra.logger.info("Chunker thread starting")
      self.chunker_thread = Thread.new do
        loop do
          begin
            # handler, pass in chunk queue for data to be fed back out
            chunker = BlueHydra::Chunker.new(
              self.raw_queue,
              self.chunk_queue
            )
            chunker.chunk_it_up
            break if self.raw_queue.closed? # stop has ended the pipeline
          rescue => e
            BlueHydra.logger.error("Chunker thread #{e.message}")
            e.backtrace.each do |x|
              BlueHydra.logger.error("#{x}")
            end
            BlueHydra.logger.warn("Restarting Chunker...")
            BlueHydra.send_event('blue_hydra',
            {key: 'blue_hydra_chunker_error',
            title: 'Blue Hydras Chunker Thread Encountered An Error',
            message: "Chunker thread error: #{e.message}",
            severity: 'ERROR'
            })
          end
          sleep 1
        end
      end
      watch_thread(:chunker_thread)
    end

    # thread responsible for parsed chunked up btmon output
    def start_parser_thread
      BlueHydra.logger.info("Parser thread starting")
      self.parser_thread = Thread.new do
        begin

          scan_results = {}

          # get the chunks and parse them, track history, update CUI and push
          # to data processing thread. The pop blocks; the loop ends when stop
          # closes chunk_queue (drain_pipeline). Per chunk, after the parse and the
          # result push: GATT Device Names waiting on cui_name_queue are
          # applied to the CUI table (drain_cui_names), then expired table rows
          # are deleted (prune_cui_status, at most once per 60 s). Both run
          # here because this thread is the only writer of cui_status - rows,
          # names and deletions alike (Requirement 13.15). There is
          # deliberately no pop timeout or poll to run either while btmon is
          # quiet - see drain_cui_names for why.
          while chunk = chunk_queue.pop do
            p = BlueHydra::Parser.new(chunk.dup)
            p.parse
            @chunks_parsed += 1

            attrs = p.attributes.dup

            address = (attrs[:address]||[]).uniq.first

            if address

              update_cui_status(chunk, attrs, address) if !BlueHydra.daemon_mode || BlueHydra.file_api

              if scan_results[address]
                needs_push = false

                attrs.each do |k,v|

                  unless [:last_seen, :le_rssi, :classic_rssi].include? k
                    unless attrs[k] == scan_results[address][k]
                      scan_results[address][k] = v
                      needs_push = true
                    end
                  else
                    case
                    when k == :last_seen
                      current_time = attrs[k].sort.last
                      last_seen = scan_results[address][k].sort.last

                      # update this value no more than 1 x / minute to avoid
                      # flooding pulse with too much noise.
                      if (current_time - last_seen) > 60
                        attrs[k] = [current_time]
                        scan_results[address][k] = attrs[k]
                        needs_push = true
                      else
                        attrs[k] = [last_seen]
                      end

                    when [:le_rssi, :classic_rssi].include?(k)
                      current_time = attrs[k][0][:t]
                      last_seen_time = (scan_results[address][k][0][:t] rescue 0)

                      # if log_rssi is set log all values
                      if BlueHydra.config["rssi_log"] || BlueHydra.signal_spitter
                        attrs[k].each do |x|
                          # unix timestamp from btmon
                          ts = x[:t]

                          # '-90 dBm' ->  -90
                          rssi = x[:rssi].split(' ')[0].to_i

                          if BlueHydra.config["rssi_log"]
                            # LE / CL for classic mode
                            type = k.to_s.gsub('_rssi', '').upcase[0,2]

                            msg = [ts, type, address, rssi].join(' ')
                            BlueHydra.rssi_logger.info(msg)
                          end
                          if BlueHydra.signal_spitter
                            record_rssi(address, ts, rssi)
                          end
                        end
                      end

                      # if aggressive_rssi is set send all rssis to pulse
                      # this should not be set where avoidable
                      # signal_spitter *should* make this irrelevant, remove?
                      if BlueHydra.config["aggressive_rssi"] && ( BlueHydra.pulse || BlueHydra.pulse_debug )
                        attrs[k].each do |x|
                          send_data = {
                            type:   "bluetooth-aggressive-rssi",
                            source: "blue-hydra",
                            version: BlueHydra::VERSION,
                            data: {}
                          }
                          send_data[:data][:status] = "online"
                          send_data[:data][:address] = address
                          send_data[:data][:sync_version] = BlueHydra::SYNC_VERSION
                          send_data[:data][k] = [x]

                          # create the json
                          json_msg = JSON.generate(send_data)
                          #send the json
                          BlueHydra::Pulse.do_send(json_msg)
                        end
                      end

                      # if aggressive_rssi is set send all rssis to stream builder too
                      if BlueHydra.config["aggressive_rssi"] && ( BlueHydra.stream_builder || BlueHydra.stream_builder_debug )
                        attrs[k].each do |x|
                          data = {
                            status:       "online",
                            address:      address,
                            sync_version: BlueHydra::SYNC_VERSION
                          }
                          data[k] = [x]
                          BlueHydra::StreamBuilder.sync_aggressive_rssi(data)
                        end
                      end

                      # update this value no more than 1 x / minute to avoid
                      # flooding pulse with too much noise.
                      if (current_time - last_seen_time) > 60
                        scan_results[address][k] = attrs[k]
                        needs_push = true
                      else
                        attrs.delete(k)
                      end
                    end
                  end
                end

                if needs_push
                  result_queue.push(attrs) unless self.stunned
                end
              else
                scan_results[address] = attrs.dup # result_queue still holds attrs
                result_queue.push(attrs) unless self.stunned
              end

            end

            drain_cui_names
            prune_cui_status
          end
        rescue => e
          BlueHydra.logger.error("Parser thread #{e.message}")
          e.backtrace.each do |x|
            BlueHydra.logger.error("#{x}")
          end
          BlueHydra.send_event('blue_hydra',
          {key: 'blue_hydra_parser_thread_error',
          title: 'Blue Hydras Parser Thread Encountered An Error',
          message: "Parser thread error: #{e.message}",
          severity: 'ERROR'
          })
        end
      end
      watch_thread(:parser_thread)
    end

    def start_signal_spitter_thread
      BlueHydra.logger.debug("RSSI API starting")
      self.signal_spitter_thread = Thread.new do
        begin
          loop do
            server = TCPServer.new("127.0.0.1", 1124)
            loop do
              Thread.start(server.accept) do |client|
                begin
                  magic_word = Timeout::timeout(1) do
                    client.gets.chomp
                  end
                rescue Timeout::Error
                  client.puts "ah ah ah, you didn't say the magic word"
                  client.close
                  next
                end
                if magic_word == 'bluetooth'
                  client.puts JSON.generate(recent_rssi)
                end
                client.close
              end
            end
          end
        rescue => e
          BlueHydra.logger.error("RSSI API thread #{e.message}")
          e.backtrace.each do |x|
            BlueHydra.logger.error("#{x}")
          end
          BlueHydra.send_event('blue_hydra',
          {key: 'blue_hydra_rssi_api_thread_error',
          title: 'Blue Hydras RSSI API Thread Encountered An Error',
          message: "RSSI API thread error: #{e.message}",
          severity: 'ERROR'
          })
        end
      end
      watch_thread(:signal_spitter_thread)
    end

    # Seconds of RSSI history kept for the RSSI API.
    RSSI_HISTORY = 120

    # Add one RSSI reading and drop the expired ones. An address moves to the
    # end of the Hash with each reading, so expired addresses are always at the
    # front and only those are looked at.
    def record_rssi(address, ts, dbm)
      @rssi_data_mutex.synchronize do
        cutoff   = Time.now.to_i - RSSI_HISTORY
        readings = @rssi_data.delete(address) || []
        readings.shift while readings.any? && readings.first[:ts] <= cutoff
        readings << {ts: ts, dbm: dbm}
        @rssi_data[address] = readings
        @rssi_data.shift while @rssi_data.first.last.last[:ts] <= cutoff && @rssi_data.size > 1
      end
    end

    # Every address's readings from the last RSSI_HISTORY seconds.
    def recent_rssi
      @rssi_data_mutex.synchronize do
        cutoff = Time.now.to_i - RSSI_HISTORY
        @rssi_data.each_value { |readings| readings.reject! { |reading| reading[:ts] <= cutoff } }
        @rssi_data.reject! { |_address, readings| readings.empty? }
        @rssi_data.transform_values(&:dup)
      end
    end

    # Recompute the processing speed (results/sec) once the sampling window has
    # elapsed. Dividing by the actual elapsed time (rather than a fixed value)
    # keeps the figure accurate no matter how long the window really was.
    #
    # This is called both from the busy inner loop, so it refreshes mid-burst,
    # and from the outer loop, which result_wait wakes when a window ends, so
    # the rate falls to 0 during silence. It is a no-op until the window
    # elapses, so calling it from both places is safe and never double counts.
    def update_processing_speed
      now = Time.now.to_i
      return if (now - @processing_timer) < PROCESSING_SPEED_WINDOW
      self.processing_speed = @processing_tracker.to_f / (now - @processing_timer)
      @processing_tracker   = 0
      @processing_timer     = now
    end

    # Processing speed sampling window in seconds.
    PROCESSING_SPEED_WINDOW = 10

    # Seconds between sweeps for devices to l2ping or mark offline. Both go by
    # last_seen ages measured in minutes.
    DEVICE_SWEEP_INTERVAL = 30

    # How long the result thread may wait for a result before something else it
    # does is due. Never below HOT_LOOP_PAUSE, so an overdue job cannot spin it.
    def result_wait(last_sweep)
      now = Time.now.to_i
      due = [@processing_timer + PROCESSING_SPEED_WINDOW, last_sweep.to_i + DEVICE_SWEEP_INTERVAL].min
      [due - now, HOT_LOOP_PAUSE].max
    end

    # Queue an l2ping for online classic devices last seen more than 7 and
    # less than 15 minutes ago. The window is in the query so that only those
    # are loaded.
    def queue_l2pings
      now = Time.now.to_i
      BlueHydra::Device.where(classic_mode: true, status: "online")
                       .where(Sequel[:last_seen] < now - (60 * 7))
                       .where(Sequel[:last_seen] > now - (60 * 15)).all.each do |device|
        self.query_history[device.address] ||= {}
        if (Time.now.to_i - (60 * 7)) >= self.query_history[device.address][:l2ping].to_i

          l2ping_queue.push({
            command: :l2ping,
            address: device.address
          })

          self.query_history[device.address][:l2ping] = Time.now.to_i
        end
      end
    end

    def start_result_thread
      BlueHydra.logger.info("Result thread starting")
      self.result_thread = Thread.new do
        begin

          #debugging
          maxdepth              = 0
          self.processing_speed = 0
          @processing_tracker   = 0
          @processing_timer     = Time.now.to_i

          last_sync = Time.now

          last_device_sweep = Time.now
          ending            = false
          recent            = BlueHydra::DeviceCache.new

          until ending
            result = result_queue.pop(timeout: result_wait(last_device_sweep))

            # 1 day in seconds == 24 * 60 * 60 == 86400
            # daily sync
            if Time.now.to_i - 86400 >=  last_sync.to_i
              BlueHydra::Device.sync_all_to_pulse(last_sync)
              last_sync = Time.now
            end

            while result
              if result.equal?(RESULTS_END)
                ending = true
                break
              end

              if BlueHydra.daemon_mode
                queue_depth = result_queue.length
                if queue_depth > 250
                  if (maxdepth < queue_depth)
                    maxdepth = result_queue.length
                    BlueHydra.logger.warn("Popping off result queue. Max Depth: #{maxdepth} and rising")
                  else
                    BlueHydra.logger.warn("Popping off result queue. Max Depth: #{maxdepth} Currently: #{queue_depth}")
                  end
                end
              end

              # refresh the speed mid-burst so the figure stays accurate while
              # results are actively flowing
              update_processing_speed
              @processing_tracker += 1

              unless BlueHydra.config["file"]
                # arbitrary low end cut off on slow processing to avoid stunning too often
                if self.processing_speed > 3 && result_queue.length >= self.processing_speed * 10
                  self.stunned = true
                elsif result_queue.length > 200
                  self.stunned = true
                end
              end

              # Two shapes travel on this queue. A GATT Walk result (the hash
              # GattScanner#walk_result pushes, tagged gatt_walk: true) is
              # checked for first because it also carries :address and would
              # otherwise fall into the advertisement branch: its address is a
              # String not an Array, Device may return nil for it (no record to
              # update, Requirement 11.14), and nothing below applies to it -
              # it says nothing about connectability and a Walk ran over a Link
              # this device already had, so queueing it for another info scan
              # would be circular. Stunning does not apply either: the scanner
              # pushes regardless of the flag (11.1) and this loop pops every
              # entry, so a Walk result is never shed here.
              if result[:gatt_walk]
                apply_gatt_walk_result(result, recent)

              elsif result[:address]
                device = BlueHydra::Device.update_or_create_from_result(result, recent)

                # Record what this advertisement said about connectability for the
                # discovery thread's connect gate (BlueHydra::ConnectTracker).
                #
                # Done for every result rather than only the ones we are about to
                # scan, so the observation still accumulates while a device sits
                # inside its info_scan_rate wait.
                #
                # This reads the raw per-chunk values, which is why it is not
                # replaced by device.le_connectable: the column holds the
                # OR-reduction of the batch, while ConnectTracker wants each
                # observation as it came.
                #
                # Safe to read after the update because update_or_create_from_result
                # dups the hash before consuming keys out of it.
                if result[:le_connectable]
                  result[:le_connectable].uniq.each do |connectable|
                    BlueHydra::ConnectTracker.record_connectable(device.address, connectable)
                  end
                end

                unless BlueHydra.config["file"]
                  if device.le_mode
                    #do not info scan beacon type devices, they do not respond while in advertising mode
                    if device.company_type !~ /iBeacon/i && device.company !~ /Gimbal/i
                      # pass the parsed LE peer address type through so the
                      # discovery thread's auto-connect uses it (no DB read; the
                      # device object is already in memory here in the result
                      # thread)
                      push_to_queue(:le, device.address, device.le_address_type)
                    end
                  end

                  if device.classic_mode && classic_scannable?(device)
                    push_to_queue(:classic, device.address)
                  end
                end

              else
                BlueHydra.logger.warn("Device without address #{JSON.generate(result)}")
              end

              result = result_queue.pop(timeout: 0)
            end

            if !ending && Time.now.to_i - DEVICE_SWEEP_INTERVAL >= last_device_sweep.to_i
              queue_l2pings unless BlueHydra.config["file"]
              BlueHydra::Device.mark_old_devices_offline
              recent.clear # the sweep saved and deleted records of its own
              last_device_sweep = Time.now
            end

            self.stunned = false

            # also refresh during fully idle stretches (the inner loop is
            # skipped when the queue is empty) so the speed falls to 0 instead
            # of freezing at the last busy value
            update_processing_speed
          end

        rescue => e
          BlueHydra.logger.error("Result thread #{e.message}")
          e.backtrace.each do |x|
            BlueHydra.logger.error("#{x}")
          end
          BlueHydra.send_event('blue_hydra',
          {key: 'blue_hydra_result_thread_error',
          title: 'Blue Hydras Result Thread Encountered An Error',
          message: "Result thread #{e.message}",
          severity: 'ERROR'
          })
        end
      end
      watch_thread(:result_thread)
    end

    # Add the GATT counters to the Stream Builder add-on's timed metrics
    # flush. The add-on ships separately, and one that predates
    # register_timed_metrics gets nothing registered. The source reads
    # gatt_scanner through the accessor at every flush because the discovery
    # thread builds the scanner after start has registered it, and never
    # builds it with gatt_scan off.
    def register_gatt_metrics
      return unless BlueHydra::StreamBuilder.respond_to?(:register_timed_metrics)

      BlueHydra::StreamBuilder.register_timed_metrics("gatt", BlueHydra::GattMetrics.new(scanner: -> { gatt_scanner }))
    end

    private

    # Install the Auto_Connect_Path handoff on the Mgmt reader. Only when a
    # scanner was built: with gatt_scan off nothing is set and mgmt keeps its
    # nil default, so the reader's Device Connected handling is byte for byte
    # what it was before the feature (Requirement 2.13).
    #
    # The callback runs ON THE READER THREAD, as the Device Connected is
    # dispatched - before the discovery thread can have drained it from
    # connection_events, and whatever that thread is blocked in at the time.
    # That is the point: an unheld auto-connected LE Link lives 2 s
    # (HCI_DISCONN_TIMEOUT) and the discovery thread's next drain can be
    # further away than that (an Add Device measured at 4.5 s on device). The
    # reader must not block and must not issue a mgmt command (it is what
    # delivers command replies), so this does one mutex-guarded hash lookup
    # and, for a tracked address, handoff_to_gatt, which only does bookkeeping
    # and a Thread.new. An address not in the mirror - a BR/EDR connection, a
    # Link the direct-connect path raised itself, anything we did not Add
    # Device - returns with no handoff (Requirements 2.6, 2.7). The lookup
    # also fetches the mgmt LE address type recorded at Add Device, which the
    # scanner needs and the event does not carry in the form it wants.
    def install_gatt_handoff
      return unless gatt_scanner

      mgmt.on_device_connected = lambda do |address|
        address_type = @auto_connect_mirror_mutex.synchronize { @auto_connect_mirror[address] }
        handoff_to_gatt(address, address_type, :auto) if address_type
      end
    end

    # Hand a raised auto-connect Link to the GATT scanner. Called on the Mgmt
    # reader thread from the on_device_connected callback above. Best effort,
    # same shape as LeConnect#handoff_to_gatt: a nil scanner (gatt_scan off)
    # is a no-op and a scanner that raises is logged here and swallowed, so a
    # scanner fault costs one error line and the reader goes on dispatching
    # (Mgmt#notify_device_connected has its own rescue behind this one, but
    # catching it here keeps the log line the same as the direct path's). The
    # scanner itself only does bookkeeping and a Thread.new, so this returns in
    # microseconds and never holds the reader on a Walk.
    def handoff_to_gatt(address, address_type, source)
      scanner = gatt_scanner
      return unless scanner
      scanner.handoff(address, address_type, source: source)
    rescue => e
      BlueHydra.logger.error("gatt: handoff for #{address} raised #{e.class}: #{e.message}")
    end

    # Write one GATT Walk result to the Device record, on the result thread,
    # which stays the only writer of the Gatt_Columns (Requirement 11.2).
    # Device.update_or_create_from_result sees the gatt_walk tag and routes to
    # Device.apply_gatt_result, which returns the record or nil when no record
    # has the address; neither is acted on here.
    #
    # Rescued so a single bad result cannot end the thread. apply_gatt_result
    # raises ArgumentError for a result outside its contract - an outcome not
    # in GattScanner::OUTCOMES_WITH_RESULT, or a characteristic entry outside
    # GattCharacteristics' schema - which is a fault in the walker or scanner
    # that built the hash, not in this device's data or anyone else's. Letting
    # it reach the loop's outer rescue would stop every device's processing for
    # the rest of the run over one Walk, so it is logged here at error with the
    # address and backtrace and the loop moves on to the next result. The
    # requirements say nothing about this case; the steering rule that
    # best-effort paths degrade rather than raise decides it, the same way
    # Device.stored_gatt_list treats an unreadable stored column.
    def apply_gatt_walk_result(result, recent = nil)
      BlueHydra::Device.update_or_create_from_result(result, recent)
    rescue => e
      BlueHydra.logger.error("gatt: #{result[:address]} Walk result not applied, #{e.class}: #{e.message}")
      e.backtrace.each { |line| BlueHydra.logger.error(line) }
    end

    def update_cui_status(chunk, attrs, address)
      CliUserInterfaceTracker.new(self, chunk, attrs, address, @cui_row_ids).update_cui_status
    end

    # Move the GATT Device Names waiting on cui_name_queue into the NAME cell
    # of the CUI's device table (Requirements 13.13, 13.14). Called on the
    # parser thread once at the end of each chunk it parses, after
    # update_cui_status, so a Walk's name lands in the table on the parser
    # thread's next chunk.
    #
    # There is no timer and no poll behind this, on purpose. The table's rows
    # already update only on chunks (update_cui_status, once per chunk), so a
    # name arriving on the next chunk has the same latency as every other
    # cell. A walked device is an advertising device: its chunks keep coming
    # while its name matters, and if btmon goes silent the row's last_seen
    # stops advancing and the CUI expires the row anyway, name or no name. So
    # a bounded chunk_queue.pop would show an operator nothing extra and would
    # give the parser loop a second wake-up path to reason about. Putting the
    # name on chunk_queue as a tagged entry is out as well: Requirement 15.6
    # keeps everything GATT-related off raw_queue and chunk_queue, which is
    # what lets the chunker and parser be verified against btmon captures
    # alone.
    #
    # Why the parser thread and not the result thread, which already handles
    # the Walk result: cui_status is the live operator table, and the result
    # thread sits behind database writes that would delay it. The parser
    # thread already builds every row (update_cui_status, once per chunk) and
    # deletes the expired ones (prune_cui_status, right after this), so
    # applying the names here keeps the table at one writer - rows, names and
    # deletions alike (Requirement 13.15). The other parties, the CUI thread
    # and the file-API thread, read a whole-Hash, whole-row dup snapshot
    # (CliUserInterface#cui_status) and write nothing, which is why no mutex
    # is needed. The result thread never writes cui_status.
    #
    # The scanner pushes [address, name] from its Walk threads in the same
    # critical section as the result push, so no pair arrives after shutdown
    # begins (Requirement 14.3). It holds the queue only while the CUI is
    # active, nil otherwise, so with the CUI off nothing is ever queued; the
    # guard here is the same one update_cui_status sits behind and covers the
    # case of a CUI flag changing under a running process, and the nil check
    # covers a drain before start or after stop has nilled the queue. The pop
    # is non-blocking (ThreadError on empty) so the parser thread is never
    # held here. apply_gatt_device_name writes only :name and :name_source of
    # a row that already exists, never creates a row and yields to a complete
    # advertised name; the Device `name` column is not written on this path
    # (Requirement 12.9) - the Walk's name reached gatt_device_name through
    # apply_gatt_walk_result. Each pair is rescued on its own so one bad entry
    # costs one error line and neither the remaining pairs nor the thread.
    def drain_cui_names
      queue = cui_name_queue
      return if queue.nil?

      cui_active = !BlueHydra.daemon_mode || BlueHydra.file_api
      loop do
        address, name = queue.pop(true)
        next unless cui_active

        begin
          BlueHydra::CliUserInterfaceTracker.apply_gatt_device_name(cui_status, address, name)
        rescue => e
          BlueHydra.logger.error("gatt: #{address} CUI name not applied, #{e.class}: #{e.message}")
        end
      end
    rescue ThreadError
      # queue empty: every pending name has been applied
    end

    # Delete the CUI table rows whose device has not been seen for
    # CliUserInterface::CUI_TIMEOUT seconds (Requirement 13.15). Called on the
    # parser thread at the end of each chunk's body, after drain_cui_names,
    # and does its work at most once per 60 s (@cui_last_prune); the rest of
    # the calls return at the clock check.
    #
    # This moved here from CliUserInterface#cui_status, which ran it on the
    # CUI thread at render time. That put a second writer on cui_status, and
    # the two collided: the render-time prune could delete a row that
    # update_cui_status was midway through its statements on, the parser
    # thread raised on the vanished row, the rescue swallowed it, and that
    # chunk's table update was lost. With the deletion here, the parser thread
    # is the only writer of cui_status - rows (update_cui_status), names
    # (drain_cui_names) and deletions - and the readers, the CUI thread and the
    # file-API thread, take a whole-Hash, whole-row dup snapshot and write
    # nothing, so no mutex is needed. delete_if over the live Hash is safe for
    # the same reason: nothing else iterates or mutates it.
    #
    # The display filters expired rows out of its own snapshot (the same
    # cutoff), so what the operator sees does not depend on when this last
    # ran: a row leaves the display on the renderer's cadence and leaves the
    # structure on this one, and the two are independent. The :created
    # fallback covers a row update_cui_status has created ({created: ...})
    # but not yet stamped with :last_seen; it is brand new, so it is kept. In
    # file mode (BlueHydra.config["file"]) every row is kept, as the old
    # CUI-thread prune did, and the display keeps showing them too.
    def prune_cui_status
      return if BlueHydra.config["file"]

      now = Time.now.to_i
      return unless @cui_last_prune.nil? || now - @cui_last_prune >= 60

      @cui_last_prune = now
      cutoff = now - BlueHydra::CliUserInterface::CUI_TIMEOUT
      cui_status.delete_if do |_uuid, row|
        seen = row[:last_seen] || row[:created]
        seen.is_a?(Numeric) && seen < cutoff
      end
      @cui_row_ids.keep_if { |address, id| cui_status[id]&.[](:address) == address }
    end

    # The Reset_Deferral (Requirements 3.9 to 3.12): block the discovery thread
    # until no GATT Walk is in flight or gatt_walk_timeout has passed, whichever
    # comes first, so a controller power cycle does not cut walks short when a
    # short wait would have let them finish. Called by hci_reset before Set
    # Powered off; never on the shutdown path.
    #
    # Issues no mgmt command. Discovery stays exactly as the preceding phase
    # left it - there is no Stop Discovery here or anywhere in hci_reset - so
    # the wait is scanning time, not a scan gap (3.10). The scanner's
    # wait_for_idle returns [0, 0.0] at once when nothing is in flight, moving
    # no counter and logging nothing, which is the no-added-wait case (3.12);
    # otherwise it increments reset-deferred and logs its own waited_ms line
    # (3.13). When the cap hits with walks still running this adds the Runner's
    # line naming the count and the wait (3.11); those walks end disconnected
    # when the power cycle drops their Links and keep their Resume_State.
    def defer_reset_for_walks
      in_flight, waited = gatt_scanner.wait_for_idle(BlueHydra.config["gatt_walk_timeout"])
      return if waited.zero?

      if in_flight > 0
        BlueHydra.logger.debug(
          format("gatt: reset after %.2fs wait with %d walk(s) still in flight", waited, in_flight)
        )
      end
    end
  end
end
