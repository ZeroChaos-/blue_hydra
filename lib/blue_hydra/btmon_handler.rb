module BlueHydra

  # This class is responsible for running the Bluetooth monitor. It can also be
  # passed other commands such as "cat btmonoutput.txt" to allow replaying of
  # recorded bluetooth scans.
  class BtmonHandler

    # optional "toolname[pid]: " prefix that newer bluez prepends ahead of the
    # line marker (e.g. "hcitool[123]: < HCI Command..."). Stripped so prefixed
    # and unprefixed lines dispatch the same way. The name is the process', which
    # may have dots, dashes and spaces in it (ruby3.3).
    TOOL_PREFIX_RE = /\A[^<>@=\[]*\[\d*\]: /.freeze

    # pulls the "(0xNN)" event code out of a "> HCI Event:" header, once,
    # instead of scanning the line with a regex per drop code
    HCI_EVENT_CODE_RE = /\(0x([0-9a-f]+)\)/.freeze

    # the colours btmon prints when it is not given --color=never
    COLOR_RE = /\e\[(?:0m|[01];3[0-7]m)/.freeze

    # HCI event codes dropped unconditionally (no second-line condition):
    #   0f Command Status, 13 Number of Completed Packets
    # bluez monitor/packet.c static const struct event_data event_table
    HCI_DROP_CODES = ["0f", "13"].to_set.freeze

    # MGMT "Device Found" (0x0012) is the only "@" line we keep; it carries an
    # address the chunker needs. Every other local/MGMT event is noise. So is one
    # for an LE device: it repeats the advertising report btmon printed too, once
    # for every program with a mgmt socket.
    MGMT_DEVICE_FOUND_RE = /^@ MGMT Event: .* \(0x0012\)/.freeze
    LE_ADDRESS_RE        = /^\s+LE Address: /.freeze

    # bluez monitor "= ..." notes / index bookkeeping we drop
    NOTE_DROP_RE = /^= (bluetoothd: Unable to|New Index:|Delete Index:|Open Index:|Close Index:|Index Info:|Note:)/.freeze

    # Payload of an established connection. btmon DECODES these (L2CAP / ATT /
    # SMP) rather than hex-dumping them, and the decoded field names collide with
    # the parser's device attributes. An L2CAP Information Response carries:
    #
    #   > BR-ACL: Handle 256 [02:00:13:00:00:39 (OUI 02-00-13)] flags 0x02 dlen 16
    #         L2CAP: Information Response (0x0b) ident 1 len 8
    #           Features: 0x000000b8
    #             Enhanced Retransmission Mode
    #             Streaming Mode
    #
    # and the parser's "Features:" branch stores that as the DEVICE's LMP feature
    # set; a Fixed Channels list lands in its channel map the same way. Running
    # the 876 ACL messages of a 17 hour capture through the real parser set
    # exactly three device attributes - classic_features,
    # classic_features_bitmap, classic_channels - and all three were L2CAP
    # protocol capabilities, nothing about the device.
    #
    # They are also not chunk starts, so they merge into whichever chunk is open,
    # and the address in the header is bracketed so it never counts toward the
    # chunk's address total: 55 of the 709 chunks carrying one named a different
    # device than the chunk they joined. So the corruption was not even confined
    # to the right record.
    #
    # Nothing is lost by dropping them. Isolated, they yield those three bogus
    # attributes and nothing else - no name, no company, no UUIDs. The parser has
    # no deliberate ATT/L2CAP handling; its /^\s+(LE|ATT|L2CAP)/ branch only
    # re-groups and falls through to single-line matching.
    # Covers both spellings bluez monitor uses: the current link-type form
    # (BR-ACL / LE-ACL) and the older directional form still used for SCO and ISO
    # ("ACL Data RX", "SCO Data TX", ...).
    ACL_DATA_RE = /^[<>] (?:BR-ACL|LE-ACL|(?:ACL|SCO|ISO) Data(?: [RT]X)?):/.freeze

    # btmon truncates a message name with ".." (and wraps the timestamp onto the
    # next line) when its column width is too small, e.g. run with --columns 80:
    #   < HCI Command: Write Scan.. (0x03|0x001a) plen 1
    #   < HCI Command: LE Set Ext.. (0x08|0x0039) plen 2
    # The ".." immediately before the " (0xNN|0xNNNN)" opcode is a reliable
    # marker of truncated/wrapped output that would otherwise break parsing. It
    # never appears in full-width output.
    TRUNCATION_RE = /\.\.\s+\(0x[0-9a-f]/i.freeze

    STATUS_RE         = /^\s+Status: /.freeze
    # LE Connection Complete and LE Enhanced Connection Complete, second line
    LE_CONNECT_COMPLETE_RE = /^\s+LE (?:Enhanced )?Connection Complete \(0x(?:01|0a)\)/.freeze
    LE_ADVERTISEMENT_RE    = /^\s+LE .*Advertising Report \(0x(?:02|0b|0d)\)/.freeze
    ADVERTISER_RE          = /^\s+Address: (\h\h(?::\h\h){5})/.freeze
    RSSI_RE                = /^\s+RSSI: (-\d+) dBm/.freeze
    # Seconds between two readings of a device, and how many devices to know.
    COMPARE_INTERVAL = 3
    COMPARE_LIMIT    = 2048
    STATUS_CANCELLED_RE    = /^\s+Status: Unknown Connection Identifier \(0x02\)/.freeze

    STATUS_SUCCESS_RE = /^\s+Status: Success \(0x00\)/.freeze

    # Flush the gzip log(s) to disk once at least this many seconds have elapsed
    # since the previous flush completed. Zlib::GzipWriter buffers, and its
    # trailer is only written on close, so an ungraceful stop can truncate the
    # file; periodic SYNC_FLUSH keeps everything written so far recoverable.
    LOG_FLUSH_INTERVAL = 60

    # Bytes of messages btmon's socket may hold while we are behind. btmon blocks
    # on its terminal until we read it, so its backlog waits there, and the
    # default (212,992) held less than a second of a crowd's advertisements.
    SOCKET_QUEUE = 4 * 1024 * 1024

    # Monitor message types (include/net/bluetooth/hci_mon.h)
    MON_EVENT        = 3
    MON_CTRL_COMMAND = 16
    MON_CTRL_EVENT   = 17
    # sent and received ACL, SCO and ISO data
    MON_DATA         = [4, 5, 6, 7, 18, 19].freeze

    # What the kernel is not to give btmon: messages #enqueue would drop, if they
    # are frequent and btmon needs nothing from them to print the others (it takes
    # the manufacturer from a Command Complete, and connections from their
    # events). A socket has one filter, so this has to refuse other controllers
    # too, as the one btmon attaches for -i does.
    #
    # A message is u16 type, u16 index and u16 length, little-endian, then an HCI
    # event, or for MON_CTRL_EVENT a u32 cookie, the u16 mgmt event code and its
    # parameters. Device Found has the address type after the 6-byte address.
    def self.monitor_filter(index)
      le16    = ->(value) { [value].pack("v").unpack1("n") }
      refused = [*MON_DATA, MON_CTRL_COMMAND]
      [
        [SocketQueue::LOAD_HALF, 0, 0, 2],
        [SocketQueue::JUMP_EQ,   1, 0, le16.(index)],
        SocketQueue::REFUSE,
        [SocketQueue::LOAD_HALF, 0, 0, 0],
        [SocketQueue::JUMP_EQ,   refused.size + 2, 0, le16.(MON_EVENT)],
        [SocketQueue::JUMP_EQ,   refused.size + 3, 0, le16.(MON_CTRL_EVENT)],
        *refused.each_with_index.map { |type, n| [SocketQueue::JUMP_EQ, refused.size - n + 6, 0, le16.(type)] },
        SocketQueue::ACCEPT,
        [SocketQueue::LOAD_BYTE, 0, 0, 6],
        [SocketQueue::JUMP_EQ,   4, 5, 0x13], # Number of Completed Packets
        [SocketQueue::LOAD_HALF, 0, 0, 10],
        [SocketQueue::JUMP_EQ,   0, 2, le16.(Mgmt::EV_DEVICE_FOUND)],
        [SocketQueue::LOAD_BYTE, 0, 0, 18],
        [SocketQueue::JUMP_EQ,   1, 0, Mgmt::ADDR_TYPE_BREDR],
        SocketQueue::REFUSE,
        SocketQueue::ACCEPT
      ]
    end

    # A terminal hands over at most a page at a time
    READ_SIZE = 4096

    # Seconds without a line after which the message being read is taken as
    # complete. btmon prints nothing to end one, so only the next message, which
    # may be long in coming, would say so.
    QUIET = 0.1

    # initialize an instance of the class to run a command and push filtered
    # output into the parsing and processing pipeline
    #
    # == Parameters:
    #   command ::
    #     the command to get data from, in most cases this is `btmon -T`
    #   parse_queue ::
    #     Queue object to push results into
    #   connector ::
    #     btmon listens to an adapter that connects while another one listens.
    #     Advertisements are dropped, and logs are named after the adapter.
    def initialize(command, parse_queue, connector: false)
      @command = command
      @connector = connector
      @parse_queue = parse_queue

      # decide whether btmon will emit color codes (and thus whether we need to
      # strip them per line) before we spawn
      configure_color_handling

      # # log used btmon output for review if requested
      if BlueHydra.config["btmon_log"]
        @log_file = if Dir.exist? ('/var/log/blue_hydra')
                        File.open("/var/log/blue_hydra/btmon_#{log_name}.log.gz",'wb')
                      else
                        File.open("btmon_#{log_name}.log.gz",'wb')
                      end
        @log_writer = Zlib::GzipWriter.wrap(@log_file)
      end
      # # log raw btmon output for review if requested
      if BlueHydra.config["btmon_rawlog"]
        @rawlog_file = if Dir.exist?('/var/log/blue_hydra')
                         File.open("/var/log/blue_hydra/btmon_raw_#{log_name}.log.gz",'wb')
                       else
                         File.open("btmon_raw_#{log_name}.log.gz",'wb')
                       end
        @rawlog_writer = Zlib::GzipWriter.wrap(@rawlog_file)
      end

      # initialize itself calls the method that spanws the PTY which runs the
      # command
      begin
        spawn
      ensure
        @log_writer.close if @log_writer
        @rawlog_writer.close if @rawlog_writer
      end
    end

    # Flush the active gzip log writer(s) to disk if at least LOG_FLUSH_INTERVAL
    # seconds have elapsed since the previous flush *completed*. Using
    # Zlib::SYNC_FLUSH pushes a decompressable boundary to disk so the file
    # stays recoverable even if the process is killed before the writer is
    # closed. The interval is measured from completion so a slow flush can't
    # cause back-to-back flushing.
    def flush_logs_if_due
      return unless @log_writer || @rawlog_writer

      now = Time.now.to_i
      @last_log_flush ||= now
      return if (now - @last_log_flush) < LOG_FLUSH_INTERVAL

      flush_writer(@log_writer)
      flush_writer(@rawlog_writer)

      # stamp *after* flushing so the next flush is at least LOG_FLUSH_INTERVAL
      # seconds from when this one completed (and so a no-op flush doesn't retry
      # on every subsequent line)
      @last_log_flush = Time.now.to_i
    end

    # SYNC_FLUSH raises Zlib::BufError ("buffer error") when there is nothing
    # new to flush -- e.g. a whole interval where every line was filtered out so
    # nothing reached this writer. That is harmless, so swallow it rather than
    # letting it kill the btmon thread.
    def flush_writer(writer)
      return unless writer
      writer.flush(Zlib::SYNC_FLUSH)
    rescue Zlib::BufError
      nil
    end

    # A thread interrupted while it writes, as PTY does to ours when btmon ends,
    # can get a BufError. The line may be lost, but not the reason we stop.
    def log_line(writer, line)
      writer.puts(line.chomp)
    rescue Zlib::BufError
      nil
    end

    # Decide how to handle btmon color codes. If we are actually running btmon
    # and it supports "--color=never", ask it to emit no ANSI color codes and
    # skip the per-line color-stripping gsub. For file replay (cat/xzcat/zcat)
    # or an older btmon without the flag we keep stripping, since the input may
    # still contain color codes.
    def configure_color_handling
      if @command.start_with?("btmon") && color_never_supported?
        @command = "#{@command} --color=never" unless @command.include?("--color=never")
        @strip_colors = false
      else
        @strip_colors = true
      end
    end

    # true when the installed btmon can disable colored output. btmon advertises
    # this as an option that takes a mode, e.g. BlueZ 5.86 prints:
    #   -c, --color [mode]     Output color: auto/always/never
    # so the literal "--color=never" never appears in the help. We instead look
    # for a --color option line that lists a "never" mode. The argument is
    # optional ([mode]), so it must be passed attached as "--color=never" (see
    # configure_color_handling), which is what we do. Any failure or an older
    # btmon without the flag returns false so we keep stripping colors ourselves.
    def color_never_supported?
      !!(btmon_help =~ /--color\b.*\bnever\b/)
    end

    # capture `btmon --help` output (stderr merged, since btmon prints usage
    # there). Returns "" on failure.
    def btmon_help
      `btmon --help 2>&1`
    rescue
      ""
    end

    # Count btmon output lines that have been truncated/wrapped because the
    # column width is too small (see TRUNCATION_RE). Such output silently drops
    # the tail of message names and pushes the timestamp onto a wrapped line,
    # which breaks the chunker/parser. Every occurrence bumps the shared
    # truncation counter (surfaced on the debug CUI chunker line). The warn log
    # and event fire only once per run (gated by @truncation_warned) since the
    # condition is constant for a given btmon invocation and would otherwise
    # spam. The fix is a wider btmon --columns / PTY width.
    def check_for_truncation(line)
      return unless line =~ TRUNCATION_RE

      # count every truncated line (ungated)
      BlueHydra::CliUserInterfaceTracker.increment_truncation_detected_count

      # alert once
      return if @truncation_warned
      @truncation_warned = true
      msg = "btmon output appears truncated/wrapped - its column width is too " \
            "small and message names/timestamps are being cut, which breaks " \
            "parsing. Increase btmon --columns. Example line: #{line.strip}"
      BlueHydra.logger.warn(msg)
      BlueHydra.send_event('blue_hydra',
        {key: 'blue_hydra_btmon_truncated_output',
        title: 'Blue Hydra btmon Output Truncated',
        message: msg,
        severity: 'WARN'
        })
    end

    # spawn a PTY to run @command
    def spawn
      PTY.spawn(@command) do |stdout, stdin, pid|

        # lines of output will be stacked up here until a message is complete
        # and pushed into @parse_queue
        buffer = []
        sockets = nil
        rawlog = BlueHydra.config["btmon_rawlog"] && !BlueHydra.config["file"]

        begin
          released = nil

          # handle the streaming output line by line
          each_line(stdout, pid) do |line|
            if line.nil?
              released = buffer.dup
              enqueue(buffer) unless buffer.empty?
              buffer = []
              next
            end

            # log used btmon output for review if we are in debug mode
            if rawlog
              log_line(@rawlog_writer, line)
            end

            # btmon prints a device's advertised or remote name byte for byte
            # (BlueZ monitor/packet.c copies it into a "%s" field), so a name
            # cut inside a multibyte character, or sent in another charset,
            # arrives as invalid UTF-8, and any regex match on such a line
            # raises ArgumentError. Replace the bad bytes with U+FFFD; the raw
            # log above keeps them as received.
            line = line.scrub unless line.valid_encoding?

            # strip out color codes, unless we asked btmon not to emit them
            # (--color=never), in which case there is nothing to strip
            if @strip_colors
              line = line.gsub(COLOR_RE, "") if line.include?("\e")
            end

            # A new message starts on a non-whitespace line. Compute once and
            # reuse it for both the truncation check and the buffer flush below.
            new_message = line.match?(/\A\S/)

            # Count btmon lines that look truncated/wrapped from too small a
            # column width (which silently breaks parsing). Only message header
            # lines carry the ".. (0x..)" marker, so gating on new_message keeps
            # the regex off the (far more numerous) nested data lines.
            check_for_truncation(line) if new_message

            # Messages are indented under a header as follows
            #
            #   Message A
            #     Data A1
            #     Data A2
            #   Message B
            #     Data B1
            #       Data B1a
            #     Data B2
            #
            # If the line starts with whitespace we are still in a nested
            # message otherwise we hit a new message and should empy the buffer
            #
            # \s == whitespace
            # \S == non whitespace
            #
            # When we get a line that starts with non-whitespace we are dealing
            # with a new message starting
            if new_message
              # periodically flush the gzip log(s) so an ungraceful stop leaves a
              # recoverable file rather than a trailer-less, truncated one
              flush_logs_if_due

              # if we have nothing in the buffer its our first message of the
              # run so we dont need to do anything but if we have a non-zero
              # sized buffer we push the contents of the buffer into the
              # @parse_queue
              if buffer.size > 0
                enqueue(buffer)
                # btmon prints its version before it opens its socket, and the
                # next message came through it
                sockets ||= adopt_sockets(pid)
              end

              # reset the buffer
              buffer = []
            elsif buffer.empty? && released
              # btmon was held up in the middle of the message: send it again,
              # whole
              buffer = released
            end
            released = nil

            buffer << line
          end
        rescue Errno::EIO
          # File has completed or command has crashed, either way flush last
          # chunks to buffer
          enqueue(buffer) unless buffer.empty?

          raise BtmonExitedError
        ensure
          sockets&.each do |sock|
            BlueHydra::SocketQueue.unwatch(:btmon, sock)
            sock.close
          end
          reap(pid)
        end
      end
    end

    # Yields each line of +io+, and nil once when QUIET has passed without more
    # and process +pid+, which writes them, is waiting for something. On a busy
    # machine it may be stopped in the middle of a message for that long.
    def each_line(io, pid = nil)
      encoding = io.external_encoding || Encoding.default_external
      partial  = "".b
      told     = true
      loop do
        data = io.read_nonblock(READ_SIZE, exception: false)
        if data == :wait_readable
          next if IO.select([io], nil, nil, told || !partial.empty? ? nil : QUIET)
          next if running?(pid) || IO.select([io], nil, nil, 0)
          told = true
          yield nil
          next
        end
        break if data.nil?
        told = false
        lines   = (partial << data).lines
        partial = lines.last.end_with?("\n") ? "".b : lines.pop
        lines.each { |line| yield line.force_encoding(encoding) }
      end
    end

    def running?(pid)
      pid && File.read("/proc/#{pid}/stat")[/.*\) (\S)/, 1] != "S"
    rescue SystemCallError
      false
    end

    def log_name
      [(@command[/ -i (hci\d+)/, 1] if @connector), Time.now.to_i].compact.join("_")
    end

    # Give btmon's socket a longer queue and a filter and have its drops counted,
    # best effort. Returns our descriptors for it. A raw log gets every message.
    def adopt_sockets(pid)
      return [] unless @command.start_with?("btmon")
      index  = @command[/ -i hci(\d+)/, 1]
      filter = self.class.monitor_filter(index.to_i) if index && !BlueHydra.config["btmon_rawlog"]
      BlueHydra::SocketQueue.of_process(pid, BlueHydra::Mgmt::AF_BLUETOOTH).each do |sock|
        BlueHydra::SocketQueue.enlarge(sock, SOCKET_QUEUE)
        BlueHydra::SocketQueue.filter(sock, filter) if filter
        BlueHydra::SocketQueue.watch(:btmon, sock)
      end
    rescue SystemCallError, NotImplementedError, NoMethodError => e # Kernel#syscall is deprecated
      BlueHydra.logger.info("btmon's socket cannot be reached (#{e.message}), so it keeps the default queue, " \
                            "gets messages we do not need and what it drops is not counted")
      []
    end

    # Stop the child if it is still running and reap it, so an exiting handler
    # cannot leave a stray btmon holding the controller or a zombie behind.
    #
    # PTY.spawn does not wait on the child it forks, so without this every btmon
    # restart left a zombie for the life of the process (child state Zs). The
    # TERM comes first because the reader loop can exit while the child is still
    # running, and a bare wait would then block forever.
    def reap(pid)
      begin
        ::Process.kill("TERM", pid)
      rescue Errno::ESRCH, Errno::EPERM
        # already exited, or not ours to signal
      end

      begin
        ::Process.wait(pid)
      rescue Errno::ECHILD
        # already reaped
      end
    end

    # filter and then push an array of lines into the @parse_queue
    #
    # Most drop rules key off the leading marker of the first line (<, @, >, =)
    # once the optional "toolname[pid]: " prefix newer bluez adds is stripped.
    # We dispatch on that marker so a message only runs the handful of rules for
    # its group instead of the whole list. Stripping the prefix also unifies the
    # bare and "bluetoothd[pid]:"-prefixed variants: e.g. every "@" line except
    # a classic MGMT Device Found is dropped whether or not it carries a tool prefix.
    #
    # numbers from bluez monitor/packet.c static const struct event_data event_table
    def status_success?(buffer)
      status = buffer.find { |line| line.match?(STATUS_RE) }
      !status.nil? && status.match?(STATUS_SUCCESS_RE)
    end

    # The end of an LE connect the kernel cancelled. The controller reports it
    # with an all-zero address, so it is about no device.
    def cancelled_le_connect?(buffer)
      buffer[1].to_s.match?(LE_CONNECT_COMPLETE_RE) &&
        buffer.any? { |line| line.match?(STATUS_CANCELLED_RE) } &&
        BlueHydra::Chunker.addresses(buffer).empty?
    end

    # What an adapter that only connects hears is no use but to compare it with
    # the other. A device can advertise 50 times a second.
    def compare_signal(buffer)
      now     = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      address = nil
      @compared ||= {}
      buffer.each do |line|
        if (found = line[ADVERTISER_RE, 1])
          address = found
        elsif address && (rssi = line[RSSI_RE, 1])
          next if @compared[address] && now - @compared[address] < COMPARE_INTERVAL
          @compared.clear if @compared.size >= COMPARE_LIMIT
          @compared[address] = now
          BlueHydra::SignalCompare.connector_heard(address, rssi.to_i)
        end
      end
    end

    def advertisement?(buffer)
      buffer[1].to_s.match?(LE_ADVERTISEMENT_RE)
    end

    def enqueue(buffer)
      first_line = buffer.first

      if first_line
        # strip the optional "toolname[pid]: " prefix so prefixed and unprefixed
        # lines dispatch the same way
        marker = first_line.sub(TOOL_PREFIX_RE, "")

        # Branches are ordered by observed frequency (see
        # spec/fixtures/btmon.stdout): received events (>) and sent commands (<)
        # dominate the stream, "@" is uncommon, and "=" / the banner are rare.
        case marker[0]
        when ">"
          # controller -> host; only "> HCI Event:" lines carry drop rules
          if marker.start_with?("> HCI Event:")
            code = (m = HCI_EVENT_CODE_RE.match(marker)) && m[1]

            # "Command Complete" (0x0e) is by far the most common event, so
            # check it first. Filters out local command responses but keeps
            # remote replies.
            return if code == "0e" && buffer[1] !~ /Remote/

            # Command Status (0x0f) / Number of Completed Packets (0x13)
            return if HCI_DROP_CODES.include?(code)

            # Unknown event (0x00 only ever appears as "> HCI Event: Unknown")
            return if code == "00"

            # l2ping against a gone host yields a Connect Complete / Remote Name
            # Req Complete with a non-Success status; do not send it to the
            # parser as it would 'online' the record when we actually want to
            # let it time out. (Page Timeout, ACL Connection Already Exists,
            # Command Disallowed, LMP/LL Response Timeout, Connection Timeout...)
            # Current btmon puts a "Request: #N" line before the Status.
            return if (code == "03" || code == "07") && !status_success?(buffer)

            return if code == "3e" && cancelled_le_connect?(buffer)
            return compare_signal(buffer) if code == "3e" && @connector && advertisement?(buffer)

          # elsif, so a surviving HCI event does not pay for this regex - ACL data
          # lines never start with "> HCI Event:". See ACL_DATA_RE.
          elsif marker =~ ACL_DATA_RE
            return
          end

        when "<"
          # anything we sent to the controller (host -> controller)
          return

        when "@"
          # local / MGMT events are noise except a classic Device Found (0x0012)
          return unless marker =~ MGMT_DEVICE_FOUND_RE
          return if buffer[1].to_s.match?(LE_ADDRESS_RE)

        when "="
          # bluez monitor notes / index bookkeeping
          return if marker =~ NOTE_DROP_RE

        else
          return if marker.start_with?("Bluetooth monitor ver")
        end
      end

      # log used btmon output for review
      if BlueHydra.config["btmon_log"] && !BlueHydra.config["file"] && !BlueHydra.config["btmon_rawlog"]
        buffer.each do |line|
          log_line(@log_writer, line)
        end
      end

      # unless this is a filtered message enqueue the buffer for realz.
      @parse_queue.push(buffer)
    end
  end
end
