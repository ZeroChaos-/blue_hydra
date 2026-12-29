module BlueHydra
  # this class take incoming and outgoing queues and batches messages coming
  # out of the btmon handler
  class Chunker

    # HCI event codes (first line) that on their own indicate the start of a new
    # device chunk. bluez monitor/packet.c static const struct event_data
    # event_table. Frozen set so membership is O(1) and adding a code neither
    # slows the check nor forces a per-call regex rebuild.
    # The rule is: any event that renders a device address starts its own chunk.
    # That includes the handle-carrying events, because bluez monitor resolves the
    # handle and prints "Handle: 256 (BR-ACL) Address: AA:BB:.." - so they carry an
    # address even though the wire format only has a handle. An address-bearing
    # event that is NOT listed here gets appended to whichever chunk is open, and
    # merges a second device into it whenever the open chunk belongs to a
    # different connection.
    HCI_EVENT_START_CODES = [
      "03", # Connect Complete
      "04", # Connect Request
      "05", # Disconnect Complete (new format carries Handle+Address)
      "07", # Remote Name Req Complete
      "0b", # Read Remote Supported Features Complete (Handle+Address)
      "0c", # Read Remote Version Information Complete (Handle+Address, LMP version)
      "0e", # Command Complete
      "12", # Role Change
      "1b", # Max Slots Change (Handle+Address)
      "22", # Inquiry Result with RSSI
      "23", # Read Remote Extended Features Complete (Handle+Address)
      "2f", # Extended Inquiry Result
      "38", # Link Supervision Timeout Changed (Handle+Address)
      "3d", # Remote Host Supported Features
    ].to_set.freeze

    # Pulls the "(0xNN)" event/subevent code out of a monitor header line once,
    # so we can dispatch on it instead of scanning the line with a regex per
    # case. Compiled once here rather than rebuilt on every call.
    EVENT_CODE_RE = /\(0x([0-9a-f]+)\)/.freeze

    # LE Meta Event (first line) code; the deciding subevent is on the second
    # line. bluez monitor/packet.h static const struct subevent_data
    # le_meta_event_table. Subevents that carry a device address and so start
    # their own chunk:
    #   0x01 LE Connection Complete
    #   0x02 LE Advertising Report
    #   0x03 LE Connection Update Complete (Handle+Address)
    #   0x04 LE Read Remote Used Features (Handle+Address)
    #   0x06 LE Remote Connection Parameter Request (Handle+Address)
    #   0x07 LE Data Length Change (Handle+Address)
    #   0x0a LE Enhanced Connection Complete (Peer address)
    #   0x0c LE PHY Update Complete (Handle+Address)
    #   0x0d LE Extended Advertising Report
    #   0x14 LE Channel Selection Algorithm (Handle+Address)
    #   0x2b LE Read All Remote Features Complete (Handle+Address), which the
    #        kernel asks for instead of 0x04 with a Core 6 controller
    #   0x35 LE Frame Space Update Complete (Handle+Address)
    #   0x37 LE Connection Rate Change (Handle+Address)
    # 0x03/0x07/0x0c were added after chunk-log evidence (blue_hydra_chunk.log)
    # showed them merging a second device into an open chunk during concurrent
    # connections (event-driven auto-connect keeps many devices connected at
    # once), which discarded the chunk as multi-unique-address.
    #
    # 0x06 was added for the same reason, found the same way: replaying a 17 hour
    # capture, all 109 of its events merged into somebody else's chunk (it was
    # never a start, so it always did), accounting for 109 of 117
    # multi-address-line chunks and ALL THREE discarded as multi-unique-address.
    # It is the peer asking to renegotiate an existing connection, so it turns up
    # interleaved with other devices' events whenever more than one device is
    # connected - which event-driven auto-connect makes the normal state.
    LE_META_EVENT_CODE     = "3e".freeze
    LE_META_START_SUBEVENT = /\(0x(?:01|02|03|04|06|07|0a|0c|0d|14|2b|35|37)\)/.freeze

    # name has been moved into the MGMT "Device Found" event in newer bluez
    MGMT_DEVICE_FOUND_RE   = /@ MGMT Event: .* \(0x0012\)/.freeze

    # Matches an "...address: <MAC>" line (Address:/Peer address:/etc.), pulling
    # out the MAC. Compiled once (used per chunk) instead of rebuilt each call.
    ADDRESS_RE = /^\s*.*ddress: ((?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2})/.freeze

    # The all-zero BD_ADDR is a placeholder ("not set") - e.g. the resolvable-
    # private-address fields of LE Connection Complete / Disconnect events are
    # 00:00:00:00:00:00 when unused. It is never a real device address, so it
    # must not count toward a chunk's address total; otherwise a single real
    # device plus those zero fields looks like a multi-device chunk and is
    # wrongly discarded as a missing start block. (See TODO on fuller
    # resolvable/direct address handling.)
    NULL_ADDRESS = "00:00:00:00:00:00".freeze

    # Handle -> address map. btmon prints "Handle: N" bare whenever it has no
    # connection on record for N: always in older releases (the 2015 capture in
    # spec/fixtures/btmon.stdout), and in current ones for a connection that
    # predates btmon. Such an event carries no address, so as a chunk start it
    # would be discarded as zero-address, LMP version or features included.
    # BlueZ 5.88 monitor/packet.c keeps the same map itself: Connect Complete
    # and LE (Enhanced) Connection Complete print the handle bare and the
    # address on a separate line in every release, and assign_handle /
    # release_handle act only on Status Success.
    CONNECT_COMPLETE_CODE        = "03".freeze
    DISCONNECT_COMPLETE_CODE     = "05".freeze
    LE_CONNECT_COMPLETE_SUBEVENT = /\(0x(?:01|0a)\)/.freeze
    MAC_PATTERN = "(?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}".freeze
    HANDLE_RE           = /^\s*Handle: (\d+)/.freeze
    BARE_HANDLE_RE      = /^(\s*Handle: (\d+))\s*$/.freeze
    INLINE_HANDLE_RE    = /^\s*Handle: (\d+)\b.*ddress: (#{MAC_PATTERN})/.freeze
    CONNECT_ADDRESS_RE  = /^\s*(?:Address|Peer address): (#{MAC_PATTERN})/.freeze
    STATUS_RE           = /^\s*Status: /.freeze
    STATUS_SUCCESS_RE   = /^\s*Status: Success \(0x00\)/.freeze

    # The time in a header line, without its fraction
    SECOND_RE = /\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}(?=.\d*\s*$)/.freeze

    # Seconds without a message after which the open chunk goes to the parser.
    # Only the next device's chunk would otherwise show that it is complete.
    QUIET = 0.1

    # initialize with incoming (from btmon) and outgoing (to parser) queues
    def initialize(incoming_q, outgoing_q)
      @incoming_q = incoming_q
      @outgoing_q = outgoing_q
      # Written and read only on the chunker thread. One btmon stream is one
      # controller, and the 12-bit handle space bounds the map even if a
      # Disconnect Complete is never seen.
      @handles    = {}
    end

    # non-placeholder, non-Direct addresses in a list of lines, one entry per
    # address line
    def self.addresses(lines)
      lines.filter_map do |line|
        next unless line.include?("ddress: ") && !line.include?("Direct address")
        address = line[ADDRESS_RE, 1]
        address unless address == NULL_ADDRESS
      end
    end

    # Worker method which takes in  batches of data from the incoming queue,
    # treating the messages as chunks of a set of data this method will
    # group the chunked messages into a bigger set and then flush to the
    # parser when a new device starts to appear, or nothing has for QUIET
    def chunk_it_up

      # start with an empty working set before any messages have been received
      working_set = []
      ts = last_second = released = nil
      quiet = QUIET unless BlueHydra.config["file"] # a pause in reading a file says nothing

      # pop a chunk (array of lines of filtered btmon output) off the
      # incoming queue
      loop do
        current_msg = @incoming_q.pop(timeout: working_set.empty? ? nil : quiet)
        break if current_msg.nil? && @incoming_q.closed?

        # test if the message indicates the start of a new message
        starting = current_msg && starting_chunk?(current_msg)
        attribute_handle(current_msg, starting) if current_msg

        # A message that belongs to the chunk already released sends it again,
        # with the message. The parser empties the arrays it is given.
        working_set = released if current_msg && !starting && working_set.empty? && released
        released    = current_msg ? nil : working_set.map(&:dup)

        # also bypass if our working set is empty as this indicates we are
        # receiving our first device of the run
        if (starting || current_msg.nil?) && !working_set.empty?

          # if we just got a new message shovel the working set into the
          # outgoing queue and reset it
          address_lines = Chunker.addresses(working_set.flatten)
          address_list  = address_lines.uniq
          address_count = address_list.count

          # Count every chunk that carries more than one address line - even
          # when they are all the same MAC. blue_hydra currently processes one
          # device at a time so message order is reliable; the plan to process
          # multiple devices concurrently will make that order unreliable, so we
          # need visibility into any chunk holding more than one address line.
          # This is orthogonal to the routing below: a valid single-address
          # chunk is still pushed for processing. The full chunk is only dropped
          # to the chunk log when chunker_debug is enabled.
          if address_lines.count > 1
            BlueHydra::CliUserInterfaceTracker.increment_multi_address_chunk_count
            if BlueHydra.config["chunker_debug"]
              working_set.flatten.each{|msg| BlueHydra.chunk_logger.info(msg.chomp) }
              BlueHydra.chunk_logger.info("-------------------------------------------------------------------------------")
            end
          end

          if address_count == 1
            unless BlueHydra.config["ignore_mac"].include?(address_list[0])
              @outgoing_q.push working_set
            end
          elsif address_count < 1
            BlueHydra::CliUserInterfaceTracker.increment_zero_address_chunk_count
            if BlueHydra.config["chunker_debug"]
              working_set.flatten.each{|msg| BlueHydra.chunk_logger.info(msg.chomp) }
              BlueHydra.chunk_logger.info("-------------------------------------------------------------------------------")
            else
              BlueHydra.logger.warn("Got a chunk with no addresses, dazed and confused, discarding...")
            end
            BlueHydra.send_event('blue_hydra',
            {
              key: 'blue_hydra_chunk_0_address',
              title: 'BlueHydra chunked a chunk with 0 addresses.',
              message: 'BlueHydra chunked a chunk with 0 addresses',
              severity: 'WARN'
            })
          else
            # more than one unique address: a start block was almost certainly
            # missed and two devices' data got merged, so discard it. The warn
            # is always emitted; the full chunk is dropped to the chunk log
            # above only when chunker_debug is on.
            BlueHydra::CliUserInterfaceTracker.increment_multi_unique_address_chunk_count
            BlueHydra.logger.warn("Got a chunk with multiple addresss, missing a start block. Discarding corrupted data...")
            BlueHydra.send_event('blue_hydra',
            {
              key: 'blue_hydra_chunk_2_address',
              title: 'BlueHydra chunked a chunk with more than 1 uniq address.',
              message: 'BlueHydra chunked a chunk with more than 1 uniq address.',
              severity: 'WARN'
            })
          end
          #always clear the working set
          working_set = []
        end
        next unless current_msg

        # inject a timestamp onto the message parsed out of the first line of
        # btmon output
        #
        # Original used the general-purpose Time.parse, which is much slower for
        # this fixed, known format and runs once per message on the chunker
        # thread. Kept for reference:
        #   ts = Time.parse(current_msg.first.strip.scan(/\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}.\d*$/)[0]).to_i
        #
        # Time.strptime parses the known format directly. It keeps the same
        # local-time interpretation as Time.parse (no zone in the string), and
        # the fractional seconds are discarded by to_i just as before.
        # Many messages share a second, so the last one is kept.
        second = current_msg.first[SECOND_RE]
        unless second && second == last_second
          ts          = Time.strptime(second, "%Y-%m-%d %H:%M:%S").to_i
          last_second = second
        end
        current_msg << "last_seen: #{ts}"

        # add the current message to the working set
        working_set << current_msg
      end
    end

    # Rewrites a chunk start's bare "Handle: N" line to "Handle: N Address:
    # MAC" from the map, so the address counting below and the parser's
    # Handle branch see what current btmon prints for a known connection. Only
    # starts are rewritten: a non-start merges into the open chunk, and an
    # address added to it would merge a second device there. Then keeps the
    # map in step with the message, the Disconnect Complete removal last so
    # that event is attributed first.
    def attribute_handle(msg, starting)
      if starting && Chunker.addresses(msg).empty?
        index = msg.index { |l| l.match?(BARE_HANDLE_RE) }
        if index
          bare = BARE_HANDLE_RE.match(msg[index])
          if (address = @handles[bare[2].to_i])
            msg[index] = "#{bare[1]} Address: #{address}#{msg[index][/\r?\n\z/]}"
            BlueHydra::CliUserInterfaceTracker.increment_handle_mapped_count
          else
            BlueHydra::CliUserInterfaceTracker.increment_handle_unmapped_count
          end
        end
      end

      msg.each do |line|
        next unless line.include?("Handle: ")
        inline = INLINE_HANDLE_RE.match(line)
        @handles[inline[1].to_i] = inline[2] if inline && inline[2] != NULL_ADDRESS
      end

      case handle_event(msg)
      when :connect
        handle  = first_capture(msg, BARE_HANDLE_RE, 2)
        address = first_capture(msg, CONNECT_ADDRESS_RE, 1)
        @handles[handle.to_i] = address if handle && address && succeeded?(msg)
      when :disconnect
        handle = first_capture(msg, HANDLE_RE, 1)
        @handles.delete(handle.to_i) if handle && succeeded?(msg)
      end
    end

    def first_capture(msg, re, group)
      msg.each do |line|
        m = re.match(line)
        return m[group] if m
      end
      nil
    end

    # :connect, :disconnect or nil for a message, from its event code
    def handle_event(msg)
      line = msg[0]
      return nil unless line && line.start_with?("> HCI Event:")
      code = (m = EVENT_CODE_RE.match(line)) && m[1]
      case code
      when CONNECT_COMPLETE_CODE    then :connect
      when DISCONNECT_COMPLETE_CODE then :disconnect
      when LE_META_EVENT_CODE       then :connect if msg[1] =~ LE_CONNECT_COMPLETE_SUBEVENT
      end
    end

    def succeeded?(msg)
      status = msg.find { |l| l.match?(STATUS_RE) }
      !status.nil? && status.match?(STATUS_SUCCESS_RE)
    end

    # test if the message indicates the start of a new message
    def starting_chunk?(chunk=[])
      line = chunk[0]
      return false unless line

      # Nearly every message reaching the chunker is a "> HCI Event:" line (see
      # spec/fixtures/btmon.stdout), so handle those first. Single-line HCI
      # events and the LE Meta Event share this header, so extract the event
      # code once and dispatch on it rather than running the line through a
      # separate regex for each case.
      if line.start_with?("> HCI Event:")
        code = (m = EVENT_CODE_RE.match(line)) && m[1]

        # LE Meta events (advertising / connection reports) are the most common
        # chunk start in practice, so check the second-line subevent first:
        # LE Connection Complete / LE Advertising Report / LE Extended
        # Advertising Report
        return true if code == LE_META_EVENT_CODE && chunk[1] =~ LE_META_START_SUBEVENT

        # otherwise a bare classic start code is enough on its own. An HCI event
        # line is never an MGMT event, so this is the final word for these lines.
        return HCI_EVENT_START_CODES.include?(code)
      end

      # name has been moved into the MGMT Device Found event, at least it has an
      # address (may be tool-prefixed, so this is matched unanchored)
      return true if line =~ MGMT_DEVICE_FOUND_RE

      # otherwise this will get grouped with the current working set in the
      # chunk it up method
      false
    end
  end
end
