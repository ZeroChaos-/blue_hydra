require 'spec_helper'

describe BlueHydra::Chunker do
  it "sends a device's chunk on after a silence, but not while replaying a file, where a pause says nothing" do
    message = ["> HCI Event: Role Change (0x12) plen 8      2015-12-10 11:31:08.667931\r\n",
               "        Address: 02:00:00:00:02:00 (Apple)\r\n"]
    sent = [false, "capture.log"].map do |file|
      allow(BlueHydra).to receive(:config).and_return(BlueHydra.config.merge("file" => file))
      incoming, outgoing = Queue.new, Queue.new
      thread = Thread.new { described_class.new(incoming, outgoing).chunk_it_up }
      incoming << message
      chunk = outgoing.pop(timeout: 0.5)
      incoming.close
      thread.join
      chunk
    end
    expect(sent.map(&:nil?)).to eq([false, true])
  end

  it "can determine if a message indicates a new host" do
    yep1 = ["> HCI Event: Connect Complete (0x03) plen 11         2015-12-10 11:30:24.387882\r\n",
            "        Status: Page Timeout (0x04)\r\n",
            "        Handle: 65535\r\n",
            "        Address: C2:00:00:00:00:36 (OUI C2-00-00)\r\n",
            "        Link type: ACL (0x01)\r\n",
            "        Encryption: Disabled (0x00)\r\n"]
    yep2 = ["> HCI Event: Role Change (0x12) plen 8               2015-12-10 11:31:08.667931\r\n",
            "        Status: Success (0x00)\r\n",
            "        Address: 02:00:09:00:00:33 (OUI 02-00-09)\r\n",
            "        Role: Slave (0x01)\r\n"]
    yep3 = ["> HCI Event: LE Meta Event (0x3e) plen 19            2015-12-10 11:30:58.880870\r\n",
             "      LE Connection Complete (0x01)\r\n",
             "        Status: Success (0x00)\r\n",
             "        Handle: 3585\r\n",
             "        Role: Master (0x00)\r\n",
             "        Peer address type: Public (0x00)\r\n",
             "        Peer address: 02:00:11:00:00:37 (OUI 02-00-11)\r\n",
             "        Connection interval: 18.75 msec (0x000f)\r\n",
             "        Connection latency: 0.00 msec (0x0000)\r\n",
             "        Supervision timeout: 32000 msec (0x0c80)\r\n",
             "        Master clock accuracy: 0x00\r\n"]

    nope1 = ["Bluetooth monitor ver 5.35\r\n"]
    nope2 = ["= New Index: 02:00:12:00:00:38 (BR/EDR,USB,hci1)     2015-12-10 11:29:46.064195\r\n"]
    # Encryption Change (0x08) is address-bearing but not a chunk-start code.
    # (Disconnect Complete 0x05 and then Max Slots Change 0x1b were both here
    # before and are now starts - see Chunker::HCI_EVENT_START_CODES.)
    nope3 = ["> HCI Event: Encryption Change (0x08) plen 4         2015-12-10 11:30:58.970878\r\n",
             "        Status: Success (0x00)\r\n",
             "        Handle: 3585\r\n",
             "        Encryption: Enabled with E0 (0x01)\r\n"]

    q1 = Queue.new
    q2 = Queue.new
    chunker = BlueHydra::Chunker.new(q1, q2)
    expect(chunker.starting_chunk?(yep1)).to eq(true)
    expect(chunker.starting_chunk?(yep2)).to eq(true)
    expect(chunker.starting_chunk?(yep3)).to eq(true)

    expect(chunker.starting_chunk?(nope1)).to eq(false)
    expect(chunker.starting_chunk?(nope2)).to eq(false)
    expect(chunker.starting_chunk?(nope3)).to eq(false)
  end

  it "finds the address on every kind of address line, one per line" do
    lines = ["> HCI Event: LE Meta Event (0x3e) plen 42  2015-12-10 11:30:58.970878\r\n",
             "        Address: 02:00:00:00:00:01 (Resolvable)\r\n",
             "        Address type: Random (0x01)\r\n",
             "        Peer address: 02:00:00:00:00:02\r\n",
             "        LE Address: 02:00:00:00:00:03\r\n",
             "        BR/EDR Address: 02-00-00-00-00-04\r\n",
             "        Handle: 256 Address: 02:00:00:00:00:05\r\n",
             "        Direct address: 02:00:00:00:00:06\r\n",
             "        Local resolvable private address: 00:00:00:00:00:00\r\n",
             "        Name (complete): 02:00:00:00:00:07\r\n",
             "last_seen: 1449765058",
             "        Address: 02:00:00:00:00:01\r\n"]
    expect(BlueHydra::Chunker.addresses(lines))
      .to eq(%w[02:00:00:00:00:01 02:00:00:00:00:02 02:00:00:00:00:03 02-00-00-00-00-04 02:00:00:00:00:05 02:00:00:00:00:01])
  end

  it "treats an MGMT Device Found event as a chunk start" do
    chunker = BlueHydra::Chunker.new(Queue.new, Queue.new)

    device_found = ["@ MGMT Event: Device Found (0x0012) plen 14\r\n",
                    "        LE Address: DE:AD:BE:EF:CA:FE (Resolvable)\r\n"]
    expect(chunker.starting_chunk?(device_found)).to eq(true)

    # a different MGMT event is not a chunk start
    other_mgmt = ["@ MGMT Event: Discovering (0x0013) plen 2\r\n"]
    expect(chunker.starting_chunk?(other_mgmt)).to eq(false)
  end

  it "can chunk up a queue of message blocks" do
    filepath = File.expand_path('../fixtures/btmon.stdout', __FILE__)
    command = "cat #{filepath} && sleep 1"
    queue1 = Queue.new
    queue2 = Queue.new

    begin
      BlueHydra::BtmonHandler.new(command, queue1)
    rescue BtmonExitedError
      # will be raised in file mode
    end

    chunker = BlueHydra::Chunker.new(queue1, queue2)

    t = Thread.new do
      chunker.chunk_it_up
    end

    begin
      expect(chunker.starting_chunk?(queue2.pop.first)).to eq(true)
    ensure
      t.kill
    end
  end

  it "injects a last_seen timestamp parsed from the btmon header" do
    header_ts = "2015-12-10 11:31:08.667931"
    msg1 = ["> HCI Event: Role Change (0x12) plen 8               #{header_ts}\r\n",
            "        Status: Success (0x00)\r\n",
            "        Address: 02:00:09:00:00:33 (OUI 02-00-09)\r\n"]
    # a second starting chunk is what causes msg1's working set to be flushed
    msg2 = ["> HCI Event: Role Change (0x12) plen 8               2015-12-10 11:32:00.123456\r\n",
            "        Status: Success (0x00)\r\n",
            "        Address: 02:00:09:00:00:33 (OUI 02-00-09)\r\n"]

    incoming = Queue.new
    outgoing = Queue.new
    incoming.push(msg1)
    incoming.push(msg2)

    chunker = BlueHydra::Chunker.new(incoming, outgoing)
    t = Thread.new { chunker.chunk_it_up }

    begin
      working_set = Timeout.timeout(5) { outgoing.pop }
    ensure
      t.kill
    end

    # the chunker appends "last_seen: <epoch>" as the final line of the message
    last_seen_line = working_set.first.last
    expect(last_seen_line).to match(/^last_seen: \d+$/)

    # strptime must produce the same integer epoch the original Time.parse did,
    # including the same local-time interpretation
    expected = Time.parse(header_ts).to_i
    expect(last_seen_line.split(': ')[1].to_i).to eq(expected)
  end

  describe "when nothing more arrives" do
    let(:incoming) { Queue.new }
    let(:outgoing) { Queue.new }
    let(:first)    { ["> HCI Event: Read Remote Version Complete (0x0c) plen 8  2026-07-28 16:07:58.0\r\n",
                      "        Handle: 256 Address: 02:00:09:00:00:01 (OUI 02-00-09)\r\n"] }
    let(:rest)     { ["> HCI Event: Encryption Change (0x08) plen 4  2026-07-28 16:07:59.0\r\n", "        Encryption: Disabled\r\n"] }

    before do
      @thread = Thread.new { BlueHydra::Chunker.new(incoming, outgoing).chunk_it_up }
    end

    after do
      incoming.close
      @thread.join
    end

    it "sends the open chunk to the parser" do
      incoming.push(first.dup)
      chunk = outgoing.pop(timeout: 5)
      expect(chunk.map { |message| message[0..-2] }).to eq([first])
      expect(chunk[0].last).to start_with("last_seen: ")
    end

    it "sends the chunk again, whole, with a message that belongs to it, whatever the parser did to the first" do
      incoming.push(first.dup)
      BlueHydra::Parser.new(outgoing.pop(timeout: 5)).parse
      zero = BlueHydra::CliUserInterfaceTracker.zero_address_chunk_count
      2.times do |n|
        incoming.push(rest.dup)
        chunk = outgoing.pop(timeout: 5)
        expect(chunk.map { |message| message[0..-2] }).to eq([first, *[rest] * (n + 1)])
      end
      expect(BlueHydra::CliUserInterfaceTracker.zero_address_chunk_count).to eq(zero)
    end

    it "starts the next device's chunk afresh" do
      incoming.push(first.dup)
      outgoing.pop(timeout: 5)
      other = first.map { |line| line.sub("00:01", "00:02") }
      incoming.push(other.dup)
      expect(outgoing.pop(timeout: 5).map { |message| message[0..-2] }).to eq([other])
      expect(outgoing).to be_empty
    end
  end

  describe "#chunk_it_up flushing, routing and chunk logging" do
    let(:chunk_log) { double("chunk_logger", info: nil) }

    before do
      @orig_debug  = BlueHydra.config["chunker_debug"]
      @orig_ignore = BlueHydra.config["ignore_mac"]
      BlueHydra.config["chunker_debug"] = false
      BlueHydra.config["ignore_mac"]    = []
      allow(BlueHydra).to receive(:chunk_logger).and_return(chunk_log)
      allow(BlueHydra).to receive(:send_event)
      allow(BlueHydra.logger).to receive(:warn)
    end

    after do
      BlueHydra.config["chunker_debug"] = @orig_debug
      BlueHydra.config["ignore_mac"]    = @orig_ignore
    end

    # Feed `messages` as one chunk, then a trailing start block to force that
    # working set to flush. Returns the chunks pushed to the parser (the
    # trailing block itself is never flushed, so it does not affect assertions).
    def flush_chunk(messages)
      incoming = Queue.new
      outgoing = Queue.new
      messages.each { |m| incoming.push(m) }
      incoming.push([
        "> HCI Event: Inquiry Result with RSSI (0x22) plen 1   #999 2026-07-28 16:07:59.999999\r\n",
        "        Address: 99:99:99:99:99:99 (OUI 99-99-99)\r\n"
      ])
      incoming.close
      BlueHydra::Chunker.new(incoming, outgoing).chunk_it_up
      pushed = []
      pushed << outgoing.pop until outgoing.empty?
      pushed
    end

    # ---- message building blocks -------------------------------------------
    # a start block (Inquiry Result with RSSI, 0x22) carrying one address line
    def inquiry(mac)
      ["> HCI Event: Inquiry Result with RSSI (0x22) plen 1   #1 2026-07-28 16:07:00.100000\r\n",
       "        Address: #{mac} (OUI AA-BB-CC)\r\n"]
    end

    # a NON-start address-bearing event (Encryption Change, 0x08) whose
    # new-format line carries an address, so it merges into the current chunk and
    # adds an address line.
    #
    # This helper has been repointed twice as the start list grew: the Read Remote
    # Supported/Version/Extended Features events became starts, then Max Slots
    # Change (0x1b) did too. 0x08 is the current stand-in for "address-bearing but
    # not a start", which is the condition these merge/discard specs exist to
    # exercise - not any property of Encryption Change itself.
    def merged_address_event(mac)
      ["> HCI Event: Encryption Change (0x08) plen 4   #2 2026-07-28 16:07:00.200000\r\n",
       "        Status: Success (0x00)\r\n",
       "        Handle: 256 Address: #{mac} (OUI AA-BB-CC)\r\n",
       "        Encryption: Enabled with E0 (0x01)\r\n"]
    end

    # a start block (Command Complete, 0x0e) with no address line at all
    def no_address
      ["> HCI Event: Command Complete (0x0e) plen 4   #1 2026-07-28 16:07:00.100000\r\n",
       "        Some Field: 0x00\r\n"]
    end

    # an LE (Enhanced) Connection Complete-style message: carries the device's
    # real Peer address plus the all-zero resolvable-private-address fields that
    # used to be miscounted as a second device (the missing-start-block false
    # positive fixed by rejecting NULL_ADDRESS)
    def le_connection_complete(mac)
      ["> HCI Event: LE Meta Event (0x3e) plen 31   #3 2026-07-28 16:07:00.300000\r\n",
       "        LE Enhanced Connection Complete (0x0a)\r\n",
       "        Status: Success (0x00)\r\n",
       "        Handle: 2048\r\n",
       "        Peer address type: Public (0x00)\r\n",
       "        Peer address: #{mac} (OUI AA-BB-CC)\r\n",
       "        Local resolvable private address: 00:00:00:00:00:00 (Non-Resolvable)\r\n",
       "        Peer resolvable private address: 00:00:00:00:00:00 (Non-Resolvable)\r\n"]
    end

    def counter
      BlueHydra::CliUserInterfaceTracker.multi_address_chunk_count
    end

    def zero_counter
      BlueHydra::CliUserInterfaceTracker.zero_address_chunk_count
    end

    def unique_counter
      BlueHydra::CliUserInterfaceTracker.multi_unique_address_chunk_count
    end

    it "pushes a normal single-address chunk without counting or chunk-logging it" do
      before_count = counter
      pushed = flush_chunk([inquiry("AA:AA:AA:AA:AA:AA")])

      expect(pushed.size).to eq(1)
      expect(counter - before_count).to eq(0)
      expect(chunk_log).not_to have_received(:info)
      expect(BlueHydra).not_to have_received(:send_event)
      expect(BlueHydra.logger).not_to have_received(:warn)
    end

    it "processes and counts a same-MAC multi-line chunk without chunk-logging when debug is off" do
      before_count = counter
      pushed = flush_chunk([inquiry("AA:AA:AA:AA:AA:AA"), merged_address_event("AA:AA:AA:AA:AA:AA")])

      expect(pushed.size).to eq(1)                       # still processed
      expect(counter - before_count).to eq(1)            # counted
      expect(chunk_log).not_to have_received(:info)      # chunk log only in debug
      expect(BlueHydra).not_to have_received(:send_event) # not treated as corrupt
      expect(BlueHydra.logger).not_to have_received(:warn)
    end

    it "chunk-logs a same-MAC multi-line chunk when chunker_debug is on (still processed and counted)" do
      BlueHydra.config["chunker_debug"] = true
      before_count = counter
      pushed = flush_chunk([inquiry("AA:AA:AA:AA:AA:AA"), merged_address_event("AA:AA:AA:AA:AA:AA")])

      expect(pushed.size).to eq(1)                       # still processed
      expect(counter - before_count).to eq(1)            # counted
      expect(chunk_log).to have_received(:info).at_least(:once) # chunk-logged in debug
      expect(BlueHydra).not_to have_received(:send_event)
      expect(BlueHydra.logger).not_to have_received(:warn)
    end

    it "does not push a chunk whose address is in ignore_mac" do
      BlueHydra.config["ignore_mac"] = ["AA:AA:AA:AA:AA:AA"]
      pushed = flush_chunk([inquiry("AA:AA:AA:AA:AA:AA")])
      expect(pushed).to be_empty
    end

    context "a chunk with no addresses" do
      it "warns and does not chunk-log when chunker_debug is off" do
        before_count = counter
        before_zero  = zero_counter
        pushed = flush_chunk([no_address])

        expect(pushed).to be_empty
        expect(counter - before_count).to eq(0)        # not a multi-address-line chunk
        expect(zero_counter - before_zero).to eq(1)    # counted as a 0-address chunk
        expect(chunk_log).not_to have_received(:info)
        expect(BlueHydra.logger).to have_received(:warn).with(/no addresses/)
        expect(BlueHydra).to have_received(:send_event).with('blue_hydra', hash_including(key: 'blue_hydra_chunk_0_address'))
      end

      it "chunk-logs and does not warn when chunker_debug is on" do
        BlueHydra.config["chunker_debug"] = true
        before_zero = zero_counter
        pushed = flush_chunk([no_address])

        expect(pushed).to be_empty
        expect(zero_counter - before_zero).to eq(1)
        expect(chunk_log).to have_received(:info).at_least(:once)
        expect(BlueHydra.logger).not_to have_received(:warn)
        expect(BlueHydra).to have_received(:send_event).with('blue_hydra', hash_including(key: 'blue_hydra_chunk_0_address'))
      end
    end

    context "a chunk whose only extra address is the all-zero resolvable private address" do
      it "is processed as a single-address chunk, not discarded as multi-unique" do
        before_unique = unique_counter
        pushed = flush_chunk([le_connection_complete("AA:AA:AA:AA:AA:AA")])

        expect(pushed.size).to eq(1)                     # processed, not discarded
        expect(unique_counter - before_unique).to eq(0)  # NOT treated as multi-unique
        expect(BlueHydra).not_to have_received(:send_event).with('blue_hydra', hash_including(key: 'blue_hydra_chunk_2_address'))
        expect(BlueHydra.logger).not_to have_received(:warn).with(/multiple address/)
      end
    end

    context "a chunk with more than one unique address (missing start block)" do
      it "counts, warns and discards but does NOT chunk-log when chunker_debug is off" do
        before_count  = counter
        before_unique = unique_counter
        pushed = flush_chunk([inquiry("AA:AA:AA:AA:AA:AA"), merged_address_event("BB:BB:BB:BB:BB:BB")])

        expect(pushed).to be_empty                              # discarded
        expect(counter - before_count).to eq(1)                 # counted as multi-address-line
        expect(unique_counter - before_unique).to eq(1)         # and as multi-unique-address
        expect(chunk_log).not_to have_received(:info)           # chunk log only in debug
        expect(BlueHydra.logger).to have_received(:warn).with(/multiple address/)  # warn is unconditional
        expect(BlueHydra).to have_received(:send_event).with('blue_hydra', hash_including(key: 'blue_hydra_chunk_2_address'))
      end

      it "counts, chunk-logs, warns and discards when chunker_debug is on" do
        BlueHydra.config["chunker_debug"] = true
        before_count  = counter
        before_unique = unique_counter
        pushed = flush_chunk([inquiry("AA:AA:AA:AA:AA:AA"), merged_address_event("BB:BB:BB:BB:BB:BB")])

        expect(pushed).to be_empty
        expect(counter - before_count).to eq(1)
        expect(unique_counter - before_unique).to eq(1)
        expect(chunk_log).to have_received(:info).at_least(:once)  # chunk-logged in debug
        expect(BlueHydra.logger).to have_received(:warn).with(/multiple address/)  # warn is unconditional
        expect(BlueHydra).to have_received(:send_event).with('blue_hydra', hash_including(key: 'blue_hydra_chunk_2_address'))
      end
    end

    context "address-bearing response events start their own chunk (fix 2)" do
      # Read Remote Version Complete (0x0c) - now a chunk-start code - carrying
      # its own device address on the new-format Handle+Address line
      def read_remote_version(mac)
        ["> HCI Event: Read Remote Version Complete (0x0c) plen 8   #5 2026-07-28 16:07:00.500000\r\n",
         "        Status: Success (0x00)\r\n",
         "        Handle: 256 Address: #{mac} (OUI AA-BB-CC)\r\n",
         "        LMP version: Bluetooth 5.4 (0x0d) - Subversion 1 (0x0001)\r\n"]
      end

      it "does not merge a different device's version read into the open chunk" do
        before_unique = unique_counter
        pushed = flush_chunk([inquiry("AA:AA:AA:AA:AA:AA"), read_remote_version("BB:BB:BB:BB:BB:BB")])

        # each becomes its own single-address chunk instead of one discarded
        # multi-unique chunk
        expect(pushed.size).to eq(2)
        expect(unique_counter - before_unique).to eq(0)
        joined = pushed.map { |c| c.flatten.join }
        expect(joined.any? { |c| c.include?("AA:AA:AA:AA:AA:AA") }).to eq(true)
        expect(joined.any? { |c| c.include?("BB:BB:BB:BB:BB:BB") }).to eq(true)
        expect(BlueHydra).not_to have_received(:send_event).with('blue_hydra', hash_including(key: 'blue_hydra_chunk_2_address'))
      end

      it "recognizes the newly added address-bearing events as chunk starts" do
        chunker = BlueHydra::Chunker.new(Queue.new, Queue.new)
        expect(chunker.starting_chunk?(read_remote_version("AA:AA:AA:AA:AA:AA"))).to eq(true)    # 0x0c classic
        expect(chunker.starting_chunk?(le_connection_complete("AA:AA:AA:AA:AA:AA"))).to eq(true) # 0x0a LE meta subevent
        # a still-non-start address-bearing event stays merged (the safety net)
        expect(chunker.starting_chunk?(merged_address_event("AA:AA:AA:AA:AA:AA"))).to eq(false)  # 0x08 Encryption Change
      end
    end

    # bluez monitor resolves a connection handle and prints "Handle: 256 (BR-ACL)
    # Address: AA:BB:.." - so these carry an address despite the wire format only
    # having a handle, and have to start their own chunk like any other
    # address-bearing event. Found by replaying a 17 hour capture: between them
    # they produced the 8 multi-address-line chunks that 0x06 did not explain.
    context "classic handle-resolved events start their own chunk" do
      def max_slots_change(mac)
        ["> HCI Event: Max Slots Change (0x1b) plen 3   #20 2026-09-17 16:30:23.993697\r\n",
         "        Handle: 256 (BR-ACL) Address: #{mac} (Arcadyan Corporation)\r\n",
         "        Max slots: 5\r\n"]
      end

      def link_supervision_timeout_changed(mac)
        ["> HCI Event: Link Supervision Timeout Changed (0x38) plen 4   #21 2026-09-17 16:50:19.360263\r\n",
         "        Handle: 256 (BR-ACL) Address: #{mac} (Arcadyan Corporation)\r\n",
         "        Timeout: 5000.000 msec (0x1f40)\r\n"]
      end

      it "recognizes 0x1b and 0x38 as chunk starts" do
        chunker = BlueHydra::Chunker.new(Queue.new, Queue.new)
        expect(chunker.starting_chunk?(max_slots_change("AA:AA:AA:AA:AA:AA"))).to eq(true)
        expect(chunker.starting_chunk?(link_supervision_timeout_changed("AA:AA:AA:AA:AA:AA"))).to eq(true)
      end

      it "no longer adds a second address line to a classic connect chunk" do
        before_count = counter
        pushed = flush_chunk([inquiry("AA:AA:AA:AA:AA:AA"),
                              link_supervision_timeout_changed("AA:AA:AA:AA:AA:AA"),
                              max_slots_change("AA:AA:AA:AA:AA:AA")])

        expect(pushed.size).to eq(3)               # three single-address chunks
        expect(counter - before_count).to eq(0)    # and no multi-address-line count
      end
    end

    # LE Remote Connection Parameter Request: the peer asking to renegotiate an
    # existing connection. It carries Handle+Address, and with several devices
    # connected at once it lands in whatever chunk happens to be open. In a 17
    # hour capture every one of its 109 events merged, and 3 of those merges were
    # across devices and lost the whole chunk.
    context "LE Remote Connection Parameter Request (0x06) starts its own chunk" do
      def le_remote_conn_param_request(mac)
        ["> HCI Event: LE Meta Event (0x3e) plen 11   #30 2026-09-17 18:10:36.840398\r\n",
         "        LE Remote Connection Parameter Request (0x06)\r\n",
         "        Handle: 2049 (LE-ACL) Address: #{mac} (Resolvable)\r\n",
         "        Min connection interval: 30.00 msec (0x0018)\r\n",
         "        Max connection interval: 50.00 msec (0x0028)\r\n"]
      end

      it "is recognized as a chunk start" do
        chunker = BlueHydra::Chunker.new(Queue.new, Queue.new)
        expect(chunker.starting_chunk?(le_remote_conn_param_request("AA:AA:AA:AA:AA:AA"))).to eq(true)
      end

      # the exact shape of the three chunks the capture discarded: an advertising
      # report for one device followed by a parameter request for another
      it "does not discard an advertising report because another device renegotiates" do
        before_count  = counter
        before_unique = unique_counter
        pushed = flush_chunk([inquiry("02:00:10:00:00:35"),
                              le_remote_conn_param_request("42:00:00:00:00:34")])

        expect(pushed.size).to eq(2)
        expect(unique_counter - before_unique).to eq(0) # nothing discarded
        expect(counter - before_count).to eq(0)
        joined = pushed.map { |c| c.flatten.join }
        expect(joined.any? { |c| c.include?("02:00:10:00:00:35") }).to eq(true)
        expect(joined.any? { |c| c.include?("42:00:00:00:00:34") }).to eq(true)
        expect(BlueHydra).not_to have_received(:send_event)
          .with('blue_hydra', hash_including(key: 'blue_hydra_chunk_2_address'))
      end

      it "no longer merges a same-device parameter request either" do
        before_count = counter
        pushed = flush_chunk([inquiry("AA:AA:AA:AA:AA:AA"),
                              le_remote_conn_param_request("AA:AA:AA:AA:AA:AA")])

        expect(pushed.size).to eq(2)
        expect(counter - before_count).to eq(0)
      end
    end

    context "LE link-management subevents start their own chunk (fix 3)" do
      # These carry Handle+Address and interleave during concurrent connections
      # (event-driven auto-connect keeps many devices connected at once). Chunk
      # log evidence showed them merging a second device into an open chunk.
      def le_connection_update(mac)
        ["> HCI Event: LE Meta Event (0x3e) plen 10   #10 2026-07-31 11:49:54.700000\r\n",
         "        LE Connection Update Complete (0x03)\r\n",
         "        Handle: 2048 Address: #{mac} (OUI AA-BB-CC)\r\n"]
      end

      def le_data_length_change(mac)
        ["> HCI Event: LE Meta Event (0x3e) plen 11   #11 2026-07-31 11:49:54.800000\r\n",
         "        LE Data Length Change (0x07)\r\n",
         "        Handle: 2048 Address: #{mac} (OUI AA-BB-CC)\r\n"]
      end

      def le_phy_update(mac)
        ["> HCI Event: LE Meta Event (0x3e) plen 6   #12 2026-07-31 11:49:55.000000\r\n",
         "        LE PHY Update Complete (0x0c)\r\n",
         "        Handle: 2048 Address: #{mac} (OUI AA-BB-CC)\r\n"]
      end

      it "recognizes 0x03 / 0x07 / 0x0c LE meta subevents as chunk starts" do
        chunker = BlueHydra::Chunker.new(Queue.new, Queue.new)
        expect(chunker.starting_chunk?(le_connection_update("AA:AA:AA:AA:AA:AA"))).to eq(true) # 0x03
        expect(chunker.starting_chunk?(le_data_length_change("AA:AA:AA:AA:AA:AA"))).to eq(true) # 0x07
        expect(chunker.starting_chunk?(le_phy_update("AA:AA:AA:AA:AA:AA"))).to eq(true)         # 0x0c
      end

      it "recognizes the LE meta subevents of Core 6 controllers as chunk starts" do
        chunker = BlueHydra::Chunker.new(Queue.new, Queue.new)
        ["LE Read All Remote Features Complete (0x2b)", "LE Frame Space Update Complete (0x35)",
         "LE Connection Rate Change (0x37)"].each do |name|
          event = ["> HCI Event: LE Meta Event (0x3e) plen 254\r\n", "      #{name}\r\n",
                   "        Handle: 1 (LE-ACL) Address: AA:AA:AA:AA:AA:AA (OUI AA-AA-AA)\r\n"]
          expect(chunker.starting_chunk?(event)).to eq(true), name
        end
      end

      it "does not merge a different device's link-management event into the open chunk" do
        before_unique = unique_counter
        pushed = flush_chunk([inquiry("AA:AA:AA:AA:AA:AA"), le_data_length_change("BB:BB:BB:BB:BB:BB")])

        # each becomes its own single-address chunk instead of one discarded
        # multi-unique chunk
        expect(pushed.size).to eq(2)
        expect(unique_counter - before_unique).to eq(0)
        expect(BlueHydra).not_to have_received(:send_event).with('blue_hydra', hash_including(key: 'blue_hydra_chunk_2_address'))
      end
    end
  end

  # TODO item 3(b). btmon prints "Handle: N" with no address for a connection
  # it has no record of: always before it tracked connections (the 2015
  # spec/fixtures/btmon.stdout), and in BlueZ 5.88 for a link that predates
  # btmon. Connect Complete and LE (Enhanced) Connection Complete print the
  # handle bare and the address on its own line in every release.
  it "stamps each message with its own second" do
    incoming, outgoing = Queue.new, Queue.new
    times = ["11:31:08.667931", "11:31:08.900000", "11:31:09.000001", "11:31:08.999999"]
    times.each_with_index do |time, n|
      incoming.push(["> HCI Event: Role Change (0x12) plen 8               2015-12-10 #{time}\r\n",
                     "        Address: 02:00:09:00:00:0#{n} (OUI 02-00-09)\r\n"])
    end
    incoming.push(["> HCI Event: Role Change (0x12) plen 8  2015-12-10 11:31:10.0\r\n"])
    incoming.close
    BlueHydra::Chunker.new(incoming, outgoing).chunk_it_up
    base = Time.new(2015, 12, 10, 11, 31, 8).to_i
    expect(Array.new(outgoing.size) { outgoing.pop[0].last }).to eq([0, 0, 1, 0].map { |s| "last_seen: #{base + s}" })
  end

  describe "handle -> address map" do
    let(:chunk_log) { double("chunk_logger", info: nil) }
    let(:tracker)   { BlueHydra::CliUserInterfaceTracker }
    let(:counters) do
      %i[handle_mapped_count handle_unmapped_count zero_address_chunk_count
         multi_address_chunk_count multi_unique_address_chunk_count]
    end

    before do
      @orig_debug  = BlueHydra.config["chunker_debug"]
      @orig_ignore = BlueHydra.config["ignore_mac"]
      BlueHydra.config["chunker_debug"] = false
      BlueHydra.config["ignore_mac"]    = []
      allow(BlueHydra).to receive(:chunk_logger).and_return(chunk_log)
      allow(BlueHydra).to receive(:send_event)
      allow(BlueHydra.logger).to receive(:warn)
    end

    after do
      BlueHydra.config["chunker_debug"] = @orig_debug
      BlueHydra.config["ignore_mac"]    = @orig_ignore
    end

    # Runs the real Chunker over messages plus a trailing start, so every
    # message given is flushed. Returns the chunks pushed and how far each
    # counter moved.
    def run_chunker(messages)
      before = counters.to_h { |c| [c, tracker.send(c)] }
      incoming = Queue.new
      outgoing = Queue.new
      messages.each { |m| incoming.push(m) }
      incoming.push(["> HCI Event: Inquiry Result with RSSI (0x22) plen 1   #99999 2015-12-10 11:59:59.999999\r\n",
                     "        Address: 02:00:00:00:00:99 (OUI 02-00-00)\r\n"])
      incoming.close
      BlueHydra::Chunker.new(incoming, outgoing).chunk_it_up
      chunks = []
      chunks << outgoing.pop until outgoing.empty?
      [chunks, counters.to_h { |c| [c, tracker.send(c) - before[c]] }]
    end

    def header(code_and_name, seq)
      name, code = code_and_name
      "> HCI Event: #{name} (0x#{code}) plen 8   ##{seq} 2015-12-10 11:31:08.#{format('%06d', seq)}\r\n"
    end

    def le_header(subevent, code, seq)
      [header(["LE Meta Event", "3e"], seq), "      #{subevent} (0x#{code})\r\n"]
    end

    def status(ok)
      ok ? "        Status: Success (0x00)\r\n" : "        Status: Page Timeout (0x04)\r\n"
    end

    def connect_complete(handle, mac, seq: 1, ok: true)
      [header(["Connect Complete", "03"], seq), status(ok),
       "        Handle: #{handle}\r\n",
       "        Address: #{mac} (OUI 02-00-00)\r\n",
       "        Link type: ACL (0x01)\r\n",
       "        Encryption: Disabled (0x00)\r\n"]
    end

    def le_connection_complete(handle, mac, seq: 1, ok: true)
      le_header("LE Connection Complete", "01", seq) +
        [status(ok),
         "        Handle: #{handle}\r\n",
         "        Role: Master (0x00)\r\n",
         "        Peer address type: Public (0x00)\r\n",
         "        Peer address: #{mac} (OUI 02-00-00)\r\n",
         "        Connection interval: 18.75 msec (0x000f)\r\n"]
    end

    def le_enhanced_connection_complete(handle, mac, seq: 1, ok: true)
      le_header("LE Enhanced Connection Complete", "0a", seq) +
        [status(ok),
         "        Handle: #{handle}\r\n",
         "        Role: Central (0x00)\r\n",
         "        Peer address type: Public (0x00)\r\n",
         "        Peer address: #{mac} (OUI 02-00-00)\r\n",
         "        Local resolvable private address: 00:00:00:00:00:00 (Non-Resolvable)\r\n",
         "        Peer resolvable private address: 00:00:00:00:00:00 (Non-Resolvable)\r\n"]
    end

    def bare_version(handle, seq: 2)
      [header(["Read Remote Version Complete", "0c"], seq), status(true),
       "        Handle: #{handle}\r\n",
       "        LMP version: Bluetooth 4.1 (0x07) - Subversion 16653 (0x410d)\r\n",
       "        Manufacturer: Broadcom Corporation (15)\r\n"]
    end

    def bare_features(handle, seq: 2)
      [header(["Read Remote Supported Features", "0b"], seq), status(true),
       "        Handle: #{handle}\r\n",
       "        Features: 0x07 0x00 0x00 0x00 0x00 0x00 0x00 0x00\r\n",
       "          3 slot packets\r\n"]
    end

    def bare_max_slots(handle, seq: 2)
      [header(["Max Slots Change", "1b"], seq), "        Handle: #{handle}\r\n", "        Max slots: 5\r\n"]
    end

    def bare_le_used_features(handle, seq: 2)
      le_header("LE Read Remote Used Features", "04", seq) +
        [status(true), "        Handle: #{handle}\r\n", "        Features: 0x01 0x00 0x00 0x00 0x00 0x00 0x00 0x00\r\n",
         "          LE Encryption\r\n"]
    end

    def bare_le_data_length_change(handle, seq: 2)
      le_header("LE Data Length Change", "07", seq) +
        ["        Handle: #{handle}\r\n", "        Max TX octets: 251\r\n"]
    end

    def bare_disconnect(handle, seq: 3, ok: true)
      [header(["Disconnect Complete", "05"], seq),
       ok ? "        Status: Success (0x00)\r\n" : "        Status: Command Disallowed (0x0c)\r\n",
       "        Handle: #{handle}\r\n",
       "        Reason: Connection Terminated By Local Host (0x16)\r\n"]
    end

    # BlueZ 5.88 print_handle_native for a connection btmon knows
    def modern_version(handle, mac, seq: 2)
      [header(["Read Remote Version Complete", "0c"], seq), status(true),
       "        Handle: #{handle} (BR-ACL) Address: #{mac} (OUI 02-00-00)\r\n",
       "        LMP version: Bluetooth 5.3 (0x0c) - Subversion 1 (0x0001)\r\n"]
    end

    def modern_le_connection_update(handle, mac, seq: 2)
      le_header("LE Connection Update Complete", "03", seq) +
        [status(true), "        Handle: #{handle} (LE-ACL) Address: #{mac} (OUI 02-00-00)\r\n",
         "        Connection interval: 30.00 msec (0x0018)\r\n"]
    end

    def modern_disconnect(handle, mac, seq: 3)
      [header(["Disconnect Complete", "05"], seq), status(true),
       "        Handle: #{handle} (BR-ACL) Address: #{mac} (OUI 02-00-00)\r\n",
       "        Reason: Remote User Terminated Connection (0x13)\r\n"]
    end

    def chunk_with_seq(chunks, seq)
      chunks.find { |c| c.first.first.include?(" ##{seq} ") }
    end

    def addresses(chunk)
      BlueHydra::Chunker.addresses(chunk.flatten).uniq
    end

    let(:dev_a) { "02:00:00:00:00:01" }
    let(:dev_b) { "02:00:00:00:00:02" }

    it "attributes an old-format handle-only Read Remote Version Complete after an old-format Connect Complete" do
      chunks, delta = run_chunker([connect_complete(256, dev_a, seq: 1), bare_version(256, seq: 2)])

      version = chunk_with_seq(chunks, 2)
      expect(version.size).to eq(1)
      expect(version.first[2]).to eq("        Handle: 256 Address: #{dev_a}\r\n")
      expect(addresses(version)).to eq([dev_a])
      expect(delta).to eq(handle_mapped_count: 1, handle_unmapped_count: 0, zero_address_chunk_count: 0,
                          multi_address_chunk_count: 0, multi_unique_address_chunk_count: 0)

      parser = BlueHydra::Parser.new(version.dup)
      parser.parse
      expect(parser.attributes[:address]).to eq([dev_a])
      expect(parser.attributes[:lmp_version]).to eq(["Bluetooth 4.1 (0x07) - Subversion 16653 (0x410d)"])
      expect(parser.attributes[:classic_handle]).to eq(["256"])
    end

    it "maps from LE Connection Complete and LE Enhanced Connection Complete (Peer address, not the RPA fields)" do
      chunks, delta = run_chunker([le_connection_complete(3585, dev_a, seq: 1),
                                   le_enhanced_connection_complete(3586, dev_b, seq: 2),
                                   bare_le_used_features(3585, seq: 3),
                                   bare_le_data_length_change(3586, seq: 4)])

      expect(addresses(chunk_with_seq(chunks, 3))).to eq([dev_a])
      expect(addresses(chunk_with_seq(chunks, 4))).to eq([dev_b])
      expect(delta.values_at(:handle_mapped_count, :handle_unmapped_count, :multi_address_chunk_count,
                             :multi_unique_address_chunk_count)).to eq([2, 0, 0, 0])
    end

    it "does not map a connect that failed" do
      chunks, delta = run_chunker([le_connection_complete(3585, dev_a, seq: 1, ok: false),
                                   bare_version(3585, seq: 2)])

      expect(chunk_with_seq(chunks, 2)).to be_nil
      expect(delta.values_at(:handle_mapped_count, :handle_unmapped_count, :zero_address_chunk_count)).to eq([0, 1, 1])
    end

    it "leaves an unmapped handle-only event as it was, counted and dropped as zero-address" do
      message = bare_version(256, seq: 2)
      original = message.dup
      chunks, delta = run_chunker([message])

      expect(chunks.size).to eq(0)
      expect(message.first(original.size)).to eq(original)
      expect(delta.values_at(:handle_mapped_count, :handle_unmapped_count, :zero_address_chunk_count)).to eq([0, 1, 1])
    end

    it "refreshes the map from modern-format events that print the address beside the handle" do
      chunks, delta = run_chunker([connect_complete(256, dev_a, seq: 1),
                                   modern_version(256, dev_b, seq: 2),
                                   bare_features(256, seq: 3),
                                   modern_le_connection_update(2048, dev_a, seq: 4),
                                   bare_max_slots(2048, seq: 5)])

      expect(addresses(chunk_with_seq(chunks, 3))).to eq([dev_b])
      expect(addresses(chunk_with_seq(chunks, 5))).to eq([dev_a])
      expect(chunk_with_seq(chunks, 2).first[2]).to eq("        Handle: 256 (BR-ACL) Address: #{dev_b} (OUI 02-00-00)\r\n")
      expect(delta.values_at(:handle_mapped_count, :handle_unmapped_count, :multi_address_chunk_count)).to eq([2, 0, 0])
    end

    it "attributes the Disconnect Complete itself, then removes the mapping" do
      chunks, delta = run_chunker([connect_complete(256, dev_a, seq: 1),
                                   bare_disconnect(256, seq: 2),
                                   bare_version(256, seq: 3)])

      expect(addresses(chunk_with_seq(chunks, 2))).to eq([dev_a])
      expect(chunk_with_seq(chunks, 3)).to be_nil
      expect(delta).to eq(handle_mapped_count: 1, handle_unmapped_count: 1, zero_address_chunk_count: 1,
                          multi_address_chunk_count: 0, multi_unique_address_chunk_count: 0)
    end

    it "removes the mapping on a modern-format Disconnect Complete too" do
      chunks, delta = run_chunker([connect_complete(256, dev_a, seq: 1),
                                   modern_disconnect(256, dev_a, seq: 2),
                                   bare_version(256, seq: 3)])

      expect(addresses(chunk_with_seq(chunks, 2))).to eq([dev_a])
      expect(chunk_with_seq(chunks, 3)).to be_nil
      expect(delta.values_at(:handle_mapped_count, :handle_unmapped_count)).to eq([0, 1])
    end

    it "keeps the mapping when the Disconnect Complete failed" do
      chunks, delta = run_chunker([connect_complete(256, dev_a, seq: 1),
                                   bare_disconnect(256, seq: 2, ok: false),
                                   bare_version(256, seq: 3)])

      expect(addresses(chunk_with_seq(chunks, 3))).to eq([dev_a])
      expect(delta.values_at(:handle_mapped_count, :handle_unmapped_count)).to eq([2, 0])
    end

    # the kernel hands a freed handle to the next connection
    it "attributes a reused handle to the device that connected on it last" do
      chunks, delta = run_chunker([connect_complete(256, dev_a, seq: 1),
                                   bare_version(256, seq: 2),
                                   bare_disconnect(256, seq: 3),
                                   connect_complete(256, dev_b, seq: 4),
                                   bare_version(256, seq: 5)])

      expect(addresses(chunk_with_seq(chunks, 2))).to eq([dev_a])
      expect(addresses(chunk_with_seq(chunks, 3))).to eq([dev_a])
      expect(addresses(chunk_with_seq(chunks, 5))).to eq([dev_b])
      expect(delta).to eq(handle_mapped_count: 3, handle_unmapped_count: 0, zero_address_chunk_count: 0,
                          multi_address_chunk_count: 0, multi_unique_address_chunk_count: 0)
    end

    it "overwrites on a new Connect Complete even without a Disconnect Complete in between" do
      chunks, _delta = run_chunker([le_connection_complete(2048, dev_a, seq: 1),
                                    le_connection_complete(2048, dev_b, seq: 2),
                                    bare_le_used_features(2048, seq: 3)])

      expect(addresses(chunk_with_seq(chunks, 3))).to eq([dev_b])
    end

    # A non-start merges into the open chunk; an address added to it would
    # merge a second device there.
    it "does not rewrite a handle-only message that is not a chunk start" do
      encryption_change = [header(["Encryption Change", "08"], 2), status(true),
                           "        Handle: 256\r\n", "        Encryption: Enabled with E0 (0x01)\r\n"]
      chunks, delta = run_chunker([connect_complete(256, dev_a, seq: 1), encryption_change,
                                   connect_complete(257, dev_b, seq: 3)])

      expect(encryption_change[2]).to eq("        Handle: 256\r\n")
      expect(chunk_with_seq(chunks, 1).size).to eq(2)
      expect(delta.values_at(:handle_mapped_count, :handle_unmapped_count, :multi_address_chunk_count)).to eq([0, 0, 0])
    end

    # Feature: chunker-handle-map, Property 1: a bare-handle chunk start is
    # attributed to the address that holds the handle at that moment
    #
    # For any interleaving of Connect Complete, LE Connection Complete and LE
    # Enhanced Connection Complete (each succeeding or failing), modern events
    # printing "Handle: N (...) Address: X", bare-handle events and
    # Disconnect Completes (succeeding or failing) over three handles and four
    # addresses, every bare-handle chunk start (Disconnect Complete included)
    # reaches the parser as a one-message chunk carrying exactly the address
    # that held its handle at that moment, or is discarded as zero-address when
    # no address held it. A handle is held from a successful connect or a
    # modern event until a successful Disconnect Complete or the next holder.
    # handle-mapped and handle-unmapped count those two outcomes, and no chunk
    # carries more than one address line.
    #
    # The input is the list of operations. A plain Array is not shrinkable in
    # rantly, so a failing case is printed as generated.
    it "Property 1: attributes every bare-handle start to its handle's holder at that moment, or leaves it unmapped" do
      handles   = [1, 256, 3585]
      addrs     = %w[02:00:00:00:00:01 02:00:00:00:00:02 02:00:00:00:00:03 02:00:00:00:00:04]
      connects  = %i[connect_complete le_connection_complete le_enhanced_connection_complete]
      bares     = %i[bare_version bare_features bare_max_slots bare_le_used_features bare_le_data_length_change]
      moderns   = %i[modern_version modern_le_connection_update]

      property_of {
        array(range(1, 40)) {
          [freq([3, :literal, :connect], [2, :literal, :modern], [5, :literal, :bare], [2, :literal, :disconnect]),
           range(0, handles.size - 1), range(0, addrs.size - 1), freq([4, :literal, true], [1, :literal, false]),
           range(0, 4)]
        }
      }.check(300) { |ops|
        holder   = {}
        expected = {}
        messages = ops.each_with_index.map do |(op, h, a, ok, kind), i|
          handle = handles[h]
          seq    = i + 1
          case op
          when :connect
            holder[handle] = addrs[a] if ok
            send(connects[kind % connects.size], handle, addrs[a], seq: seq, ok: ok)
          when :modern
            holder[handle] = addrs[a]
            send(moderns[kind % moderns.size], handle, addrs[a], seq: seq)
          when :bare
            expected[seq] = holder[handle]
            send(bares[kind], handle, seq: seq)
          when :disconnect
            expected[seq] = holder[handle]
            holder.delete(handle) if ok
            bare_disconnect(handle, seq: seq, ok: ok)
          end
        end

        chunks, delta = run_chunker(messages)
        context = "in #{ops.inspect}"

        expect(chunks.map(&:size).uniq - [1]).to eq([]), "a chunk held more than one message #{context}"
        expected.each do |seq, address|
          chunk = chunk_with_seq(chunks, seq)
          if address
            expect(chunk).not_to be_nil, "message #{seq} was dropped, expected #{address} #{context}"
            expect(addresses(chunk)).to eq([address]), "message #{seq} #{context}"
          else
            expect(chunk).to be_nil, "message #{seq} was attributed, expected unmapped #{context}"
          end
        end
        mapped = expected.values.compact.size
        expect(delta).to eq({ handle_mapped_count: mapped,
                              handle_unmapped_count: expected.size - mapped,
                              zero_address_chunk_count: expected.size - mapped,
                              multi_address_chunk_count: 0,
                              multi_unique_address_chunk_count: 0 }), context
      }
    end
  end
end
