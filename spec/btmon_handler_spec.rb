require 'spec_helper'
require 'tempfile'

describe BlueHydra::BtmonHandler do
  it "a class" do
    expect(BlueHydra::BtmonHandler.class).to eq(Class)
  end

  it "will break the output of bluetooth data into chunks to be parsed" do
    filepath = File.expand_path('../fixtures/btmon.stdout', __FILE__)
    command = "cat #{filepath} && sleep 1"
    queue = Queue.new

    begin
      _handler = BlueHydra::BtmonHandler.new(command, queue)
    rescue BtmonExitedError
      # will be raised in file mode
    end

    expect(queue.empty?).to eq(false)
  end

  it "strips every btmon colour from a replayed capture and no other escape sequence" do
    colours = ["\e[0m"] + [0, 1].product((30..37).to_a).map { |bold, colour| "\e[#{bold};#{colour}m" }
    queue   = Queue.new
    Tempfile.create("btmon_colours") do |file|
      file.write("\e[0;35m> HCI Event: Extended Inquiry Result (0x2f) plen 255\e[0m\n",
                 "        Name: #{colours.join('x')}\n", "        Name: \e[4mkept\e[24m \e[2J\n")
      file.flush
      begin
        BlueHydra::BtmonHandler.new("cat #{file.path}", queue)
      rescue BtmonExitedError
        nil
      end
    end
    expect(queue.pop.map(&:chomp)).to eq(["> HCI Event: Extended Inquiry Result (0x2f) plen 255",
                                          "        Name: #{'x' * 16}", "        Name: \e[4mkept\e[24m \e[2J"])
  end

  describe "#enqueue filtering" do
    # build a handler without running initialize (which would spawn a PTY) so
    # we can exercise the filter chain in isolation
    def enqueued?(buffer)
      handler = BlueHydra::BtmonHandler.allocate
      queue   = Queue.new
      handler.instance_variable_set(:@parse_queue, queue)
      handler.enqueue(buffer)
      !queue.empty?
    end

    it "drops host->controller command lines, bare and tool-prefixed" do
      expect(enqueued?(["< HCI Command: LE Create Connection (0x08|0x000d)\r\n"])).to eq(false)
      expect(enqueued?(["hcitool[123]: < HCI Command: LE Set Scan Enable (0x08|0x000c)\r\n"])).to eq(false)
    end

    it "drops the advertisements an adapter that only connects hears, and nothing else about LE" do
      advertisement = lambda do |kind|
        ["> HCI Event: LE Meta Event (0x3e) plen 31\r\n", "      LE #{kind}\r\n",
         "        Address: 02:00:00:00:00:01 (OUI 02-00-00)\r\n", "        RSSI: -61 dBm (0xc3)\r\n"]
      end
      heard = []
      allow(BlueHydra::SignalCompare).to receive(:connector_heard) { |*reading| heard << reading }
      queue   = Queue.new
      handler = BlueHydra::BtmonHandler.allocate
      handler.instance_variable_set(:@parse_queue, queue)
      handler.instance_variable_set(:@connector, true)
      ["Advertising Report (0x02)", "Direct Advertising Report (0x0b)", "Extended Advertising Report (0x0d)"].each do |kind|
        handler.enqueue(advertisement.(kind))
        expect(queue).to be_empty
        expect(enqueued?(advertisement.(kind))).to eq(true)
      end
      handler.enqueue(advertisement.("Read Remote Used Features (0x04)"))
      expect(queue.size).to eq(1)
      expect(heard).to eq([["02:00:00:00:00:01", -61]])
    end

    describe "an LE Connection Complete" do
      def connect_complete(kind, status, address)
        ["> HCI Event: LE Meta Event (0x3e) plen 31       #7198 2026-12-27 15:11:10.957884\r\n",
         "      LE #{kind}\r\n",
         "        Request: #7155 (226.363 msec)\r\n",
         "        Status: #{status}\r\n",
         "        Handle: 0\r\n",
         "        Peer address: #{address} (OUI 00-00-00)\r\n",
         "        Peer resolvable private address: 00:00:00:00:00:00 (Non-Resolvable)\r\n"]
      end

      ["Connection Complete (0x01)", "Enhanced Connection Complete (0x0a)"].each do |kind|
        it "is dropped if the connect was cancelled and names no device (#{kind})" do
          cancelled = "Unknown Connection Identifier (0x02)"
          expect(enqueued?(connect_complete(kind, cancelled, "00:00:00:00:00:00"))).to eq(false)
          expect(enqueued?(connect_complete(kind, cancelled, "02:00:00:00:00:01"))).to eq(true)
          expect(enqueued?(connect_complete(kind, "Success (0x00)", "00:00:00:00:00:00"))).to eq(true)
          expect(enqueued?(connect_complete(kind, "Connection Failed to be Established (0x3e)", "00:00:00:00:00:00"))).to eq(true)
        end
      end

      it "is the only LE event dropped for that status" do
        other = connect_complete("Read Remote Used Features (0x04)", "Unknown Connection Identifier (0x02)", "00:00:00:00:00:00")
        expect(enqueued?(other)).to eq(true)
      end
    end

    it "keeps a classic MGMT Device Found but drops other @ events, bare and prefixed" do
      found = ["@ MGMT Event: Device Found (0x0012) plen 14\r\n", "        BR/EDR Address: AA:BB:CC:DD:EE:FF\r\n"]
      expect(enqueued?(found)).to eq(true)
      expect(enqueued?(["bluetoothd[123]: #{found[0]}", found[1]])).to eq(true)
      expect(enqueued?([found[0], "        LE Address: AA:BB:CC:DD:EE:FF (Static)\r\n"])).to eq(false)
      expect(enqueued?(["@ MGMT Event: Discovering (0x0013) plen 2\r\n"])).to eq(false)
      expect(enqueued?(["bluetoothd[123]: @ MGMT Open: bluetoothd (privileged) version 1.23\r\n"])).to eq(false)
      expect(enqueued?(["bluetoothd[123]: @ MGMT Command: Start Discovery (0x0023) plen 1\r\n"])).to eq(false)
    end

    it "finds the marker behind any process name" do
      ["", "ruby", "ruby3.3", "bluetooth-applet", "Web Content", "(sd-pam)"].each do |name|
        expect(enqueued?(["#{name}[123]: @ MGMT Command: Add Device (0x0033) plen 8\r\n",
                          "        LE Address: AA:BB:CC:DD:EE:FF\r\n"])).to eq(false), name
        expect(enqueued?(["#{name}[123]: < HCI Command: Inquiry (0x01|0x0001) plen 5\r\n"])).to eq(false), name
        expect(enqueued?(["#{name}[123]: > HCI Event: Extended Inquiry Result (0x2f) plen 255\r\n"])).to eq(true), name
      end
    end

    it "drops noisy HCI events by code" do
      expect(enqueued?(["> HCI Event: Command Status (0x0f) plen 4\r\n"])).to eq(false)
      expect(enqueued?(["> HCI Event: Number of Completed Packets (0x13) plen 5\r\n"])).to eq(false)
      expect(enqueued?(["> HCI Event: Unknown (0x00) plen 0\r\n"])).to eq(false)
    end

    it "keeps interesting HCI events like inquiry and advertising results" do
      expect(enqueued?(["> HCI Event: Extended Inquiry Result (0x2f) plen 255\r\n", "        Address: AA:BB:CC:DD:EE:FF\r\n"])).to eq(true)
      expect(enqueued?(["> HCI Event: LE Meta Event (0x3e) plen 42\r\n", "      LE Advertising Report (0x02)\r\n"])).to eq(true)
    end

    it "applies the second-line condition for Command Complete (0x0e)" do
      expect(enqueued?(["> HCI Event: Command Complete (0x0e) plen 4\r\n", "        Foo\r\n"])).to eq(false)
      expect(enqueued?(["> HCI Event: Command Complete (0x0e) plen 4\r\n", "        Remote Name blah\r\n"])).to eq(true)
    end

    it "drops non-success connect/remote-name complete (0x03/0x07) so it can time out" do
      expect(enqueued?(["> HCI Event: Connect Complete (0x03) plen 11\r\n", "        Status: Page Timeout (0x04)\r\n"])).to eq(false)
      expect(enqueued?(["> HCI Event: Connect Complete (0x03) plen 11\r\n", "        Status: Success (0x00)\r\n"])).to eq(true)
    end

    # BlueZ 5.88 btmon, from the vhci e2e run (emulated peer): the request line
    # comes first, and reading line 2 as the status dropped every successful
    # info-scan connect and remote name.
    it "finds the status after btmon's Request line on 0x03/0x07" do
      name = ["> HCI Event: Remote Name Req Complete (0x07) plen 255\r\n",
              "        Request: #518 (0.262 msec)\r\n",
              "        Status: Success (0x00)\r\n",
              "        Address: 00:AA:01:05:00:05 (OUI 00-AA-01)\r\n",
              "        Name: bh-vhci-phone\r\n"]
      expect(enqueued?(name)).to eq(true)
      expect(enqueued?(name.each_with_index.map { |l, i| i == 2 ? "        Status: Page Timeout (0x04)\r\n" : l })).to eq(false)
      expect(enqueued?(["> HCI Event: Connect Complete (0x03) plen 11\r\n",
                        "        Request: #514 (0.321 msec)\r\n",
                        "        Status: Success (0x00)\r\n",
                        "        Handle: 1\r\n"])).to eq(true)
      expect(enqueued?(["> HCI Event: Connect Complete (0x03) plen 11\r\n",
                        "        Request: #514 (0.321 msec)\r\n"])).to eq(false)
    end

    it "drops monitor notes and index bookkeeping, bare and prefixed = Note" do
      expect(enqueued?(["= New Index: AA:BB:CC:DD:EE:FF (BR/EDR,USB,hci0)\r\n"])).to eq(false)
      expect(enqueued?(["= Index Info: AA:BB:CC:DD:EE:FF (BR/EDR)\r\n"])).to eq(false)
      expect(enqueued?(["= Note: Linux version 6.1\r\n"])).to eq(false)
      expect(enqueued?(["foo[12]: = Note: Linux version 6.1\r\n"])).to eq(false)
    end

    it "drops the monitor version banner" do
      expect(enqueued?(["Bluetooth monitor ver 5.72\r\n"])).to eq(false)
    end

    # btmon decodes connection payloads instead of hex-dumping them, and the
    # decoded L2CAP field names collide with device attributes the parser stores.
    # See BtmonHandler::ACL_DATA_RE.
    it "drops connection payload (ACL/SCO/ISO data) messages" do
      l2cap_info_response = [
        "> BR-ACL: Handle 256 [02:00:13:00:00:39 (OUI 02-00-13)] flags 0x02 dlen 16\r\n",
        "      L2CAP: Information Response (0x0b) ident 1 len 8\r\n",
        "        Features: 0x000000b8\r\n",
        "          Enhanced Retransmission Mode\r\n",
        "          Streaming Mode\r\n"
      ]
      expect(enqueued?(l2cap_info_response)).to eq(false)

      expect(enqueued?(["> LE-ACL: Handle 2048 [AA:BB:CC:DD:EE:FF] flags 0x02 dlen 7\r\n",
                        "      ATT: Read Request (0x0a) len 2\r\n"])).to eq(false)
      # the older directional spelling, still used for SCO/ISO
      expect(enqueued?(["> ACL Data RX: Handle 256 flags 0x02 dlen 10\r\n"])).to eq(false)
      expect(enqueued?(["> SCO Data RX: Handle 257 flags 0x00 dlen 48\r\n"])).to eq(false)
      expect(enqueued?(["> ISO Data RX: Handle 258 flags 0x00 dlen 20\r\n"])).to eq(false)
      expect(enqueued?(["> ISO Data: Handle 258 flags 0x00 dlen 20\r\n"])).to eq(false)

      # and a real HCI event still gets through, i.e. the rule is not too greedy
      expect(enqueued?(["> HCI Event: Extended Inquiry Result (0x2f) plen 255\r\n",
                        "        Address: AA:BB:CC:DD:EE:FF\r\n"])).to eq(true)
    end

    # the exact corruption this drop exists to prevent: those L2CAP "Features:"
    # lines are stored by the parser as the DEVICE's LMP feature set
    it "keeps L2CAP channel features out of the device's feature attributes" do
      chunk = [
        "      L2CAP: Information Response (0x0b) ident 1 len 8\r\n",
        "        Features: 0x000000b8\r\n",
        "          Enhanced Retransmission Mode\r\n",
        "          Streaming Mode\r\n",
        "last_seen: #{Time.now.to_i}"
      ]
      # shown against the parser directly, since the point is what WOULD happen
      # if such a message ever reached it
      parser = BlueHydra::Parser.new([["> BR-ACL: Handle 256 [AA:BB:CC:DD:EE:FF] dlen 16\r\n"] + chunk])
      parser.parse
      expect(parser.attributes[:classic_features])
        .to eq(["Enhanced Retransmission Mode, Streaming Mode"])

      # ...which is why the handler never lets one through
      expect(enqueued?(["> BR-ACL: Handle 256 [AA:BB:CC:DD:EE:FF] dlen 16\r\n"] + chunk[0..-2])).to eq(false)
    end

    # A GATT Walk's ATT traffic rides the Att_Bearer's LE link as ACL data, so
    # every request we send and every response the peer returns appears in
    # btmon decoded (L2CAP / ATT), and the decoded field names ("UUID:",
    # "Handle range:") are exactly what parser branches key on. None of it may
    # reach raw_queue - the queue injected by enqueued? is what Runner hands the
    # handler as raw_queue - whichever way bluez spells the header, whichever
    # direction the data flowed, and with or without the "toolname[pid]: "
    # prefix. Requirements 15.1 and 15.4 of the gatt-service-scanning spec.
    describe "ATT traffic from a GATT Walk" do
      # decoded ATT bodies as btmon prints them, quoted from
      # spec/fixtures/btmon.stdout (BlueZ 5.3x) and btmon_raw_1789672574.log
      # (BlueZ 5.8x, a bluetoothd-driven walk): the MTU exchange, primary
      # service discovery, a Device Name read and an Error Response, both ends
      let(:att_bodies) do
        [
          ["      ATT: Exchange MTU Request (0x02) len 2\r\n",
           "        Client RX MTU: 517\r\n"],
          ["      ATT: Exchange MTU Response (0x03) len 2\r\n",
           "        Server RX MTU: 23\r\n"],
          ["      ATT: Read By Group Type Request (0x10) len 6\r\n",
           "        Handle range: 0x0001-0xffff\r\n",
           "        Attribute group type: Primary Service (0x2800)\r\n"],
          ["      ATT: Read By Group Type Response (0x11) len 19\r\n",
           "        Attribute data length: 6\r\n",
           "        Attribute group list: 3 entries\r\n",
           "        Handle range: 0x0001-0x0009\r\n",
           "        UUID: Generic Access Profile (0x1800)\r\n",
           "        Handle range: 0x000a-0x000f\r\n",
           "        UUID: Generic Attribute Profile (0x1801)\r\n",
           "        Handle range: 0x0010-0x001c\r\n",
           "        UUID: Device Information (0x180a)\r\n"],
          ["      ATT: Read By Group Type Response (0x11) len 21\r\n",
           "        Attribute data length: 20\r\n",
           "        Attribute group list: 1 entry\r\n",
           "        Handle range: 0x0006-0x0010\r\n",
           "        UUID: Vendor specific (00000211-b2d1-43f0-9b88-960cebf8b91e)\r\n"],
          ["      ATT: Read By Type Request (0x08) len 6\r\n",
           "        Handle range: 0x0001-0xffff\r\n",
           "        Attribute type: Device Name (0x2a00)\r\n"],
          ["      ATT: Read Request (0x0a) len 2\r\n",
           "        Handle: 0x0005 Type: Appearance (0x2a01)\r\n"],
          ["      ATT: Read Response (0x0b) len 15\r\n",
           "        Handle: 0x0003 Type: Device Name (0x2a00)\r\n",
           "        Value[15]:\r\n",
           "        44 45 56 49 43 45 2d 42 30 30 30 30 30 30 31     DEVICE-B0000001 \r\n"],
          ["      ATT: Error Response (0x01) len 4\r\n",
           "        Read By Type Request (0x08)\r\n",
           "        Handle: 0x0001\r\n",
           "        Error: Attribute Not Found (0x0a)\r\n"]
        ]
      end

      # decoded L2CAP bodies on the same links: LE signalling (CID 5) quoted
      # from btmon_raw_1790024381.log, the classic Information Response whose
      # "Features:" motivated ACL_DATA_RE, and the undecoded channel line btmon
      # falls back to when it has no decoder for a CID
      let(:l2cap_bodies) do
        [
          ["      LE L2CAP: Connection Parameter Update Request (0x12) ident 69 len 8\r\n",
           "        Min interval: 12\r\n",
           "        Max interval: 12\r\n",
           "        Peripheral latency: 0\r\n",
           "        Timeout multiplier: 400\r\n"],
          ["      L2CAP: Information Response (0x0b) ident 1 len 8\r\n",
           "        Features: 0x000000b8\r\n",
           "          Enhanced Retransmission Mode\r\n",
           "          Streaming Mode\r\n"],
          ["      Channel: 4 len 7 [PSM 0 mode Basic (0x00)] {chan 0}\r\n",
           "        02 17 00                                         ...\r\n"]
        ]
      end

      # the header after the spelling: the link-type forms bracket the peer
      # address, the older directional forms carry only the handle
      let(:header_tails) do
        {
          "LE-ACL"      => "Handle 2048 [C2:00:00:00:00:18 (Static)] flags 0x02 dlen 7",
          "BR-ACL"      => "Handle 256 [02:00:13:00:00:39 (OUI 02-00-13)] flags 0x02 dlen 16",
          "ACL Data RX" => "Handle 3585 flags 0x02 dlen 7",
          "ACL Data TX" => "Handle 3585 flags 0x00 dlen 7"
        }
      end

      # every spelling x direction x prefix form, so a header that should have
      # matched ACL_DATA_RE but did not shows up by name
      def each_acl_header
        header_tails.each do |spelling, tail|
          [">", "<"].each do |direction|
            ["", "ruby[2062621]: ", "bluetoothd[1210]: "].each do |prefix|
              yield "#{prefix}#{direction} #{spelling}: #{tail}\r\n"
            end
          end
        end
      end

      it "every spelling, direction and prefix form is one ACL_DATA_RE claims" do
        each_acl_header do |first|
          stripped = first.sub(BlueHydra::BtmonHandler::TOOL_PREFIX_RE, "")
          expect(stripped).to match(BlueHydra::BtmonHandler::ACL_DATA_RE),
            "ACL_DATA_RE does not match #{first.inspect}"
        end
      end

      it "pushes nothing onto raw_queue for ACL data carrying decoded ATT lines" do
        each_acl_header do |first|
          att_bodies.each do |body|
            expect(enqueued?([first] + body)).to eq(false),
              "expected nothing on raw_queue for #{first.inspect} + #{body.first.strip.inspect}"
          end
        end
      end

      it "pushes nothing onto raw_queue for ACL data carrying decoded L2CAP lines" do
        each_acl_header do |first|
          l2cap_bodies.each do |body|
            expect(enqueued?([first] + body)).to eq(false),
              "expected nothing on raw_queue for #{first.inspect} + #{body.first.strip.inspect}"
          end
        end
      end

      # the exact text two btmon generations print for a Walk's opening
      # exchange, trailing frame/timestamp columns included
      it "drops a Walk's MTU exchange and service discovery as btmon prints them" do
        # BlueZ 5.3x directional spelling, spec/fixtures/btmon.stdout
        expect(enqueued?([
          "< ACL Data TX: Handle 3585 flags 0x00 dlen 7         2015-12-10 11:30:58.881165\r\n",
          "      ATT: Exchange MTU Request (0x02) len 2\r\n",
          "        Client RX MTU: 517\r\n"])).to eq(false)
        expect(enqueued?([
          "> ACL Data RX: Handle 3585 flags 0x02 dlen 7         2015-12-10 11:30:58.913518\r\n",
          "      ATT: Exchange MTU Response (0x03) len 2\r\n",
          "        Server RX MTU: 23\r\n"])).to eq(false)
        expect(enqueued?([
          "> ACL Data RX: Handle 3585 flags 0x02 dlen 24        2015-12-10 11:30:58.951169\r\n",
          "      ATT: Read By Group Type Response (0x11) len 19\r\n",
          "        Attribute data length: 6\r\n",
          "        Attribute group list: 3 entries\r\n",
          "        Handle range: 0x0001-0x0009\r\n",
          "        UUID: Generic Access Profile (0x1800)\r\n",
          "        Handle range: 0x000a-0x000f\r\n",
          "        UUID: Generic Attribute Profile (0x1801)\r\n",
          "        Handle range: 0x0010-0x001c\r\n",
          "        UUID: Device Information (0x180a)\r\n"])).to eq(false)

        # BlueZ 5.8x link-type spelling, with the tool prefix bluez adds on
        # the sending side, spec/fixtures/btmon_raw_1789672574.log
        expect(enqueued?([
          "bluetoothd[5287]: < LE-ACL: Handle 2048 [1/6] [02:00:14:00:00:40 (OUI 02-00-14)    ] flags 0x00 dlen 11                                   #305 2026-09-17 15:16:36.985921\r\n",
          "      ATT: Read By Group Type Request (0x10) len 6\r\n",
          "        Handle range: 0x0001-0xffff\r\n",
          "        Attribute group type: Primary Service (0x2800)\r\n"])).to eq(false)
        expect(enqueued?([
          "> LE-ACL: Handle 2050 [02:00:04:00:00:14 (OUI 02-00-04)  ] flags 0x02 dlen 20                                                             #424 2026-09-17 15:16:38.148555\r\n",
          "      ATT: Read Response (0x0b) len 15\r\n",
          "        Handle: 0x0003 Type: Device Name (0x2a00)\r\n",
          "        Value[15]:\r\n",
          "        44 45 56 49 43 45 2d 42 30 30 30 30 30 30 31     DEVICE-B0000001 \r\n"])).to eq(false)
      end

      # Every ATT PDU the controller sends is acknowledged with a Number of
      # Completed Packets event, and bluez monitor resolves the handle to the
      # peer's address on the handle line. It is not a chunk start, so one that
      # reached raw_queue would merge the walked device's address into whichever
      # chunk is open. HCI_DROP_CODES already carries 0x13; this pins it for the
      # address-bearing form a Walk produces (Requirement 15.4).
      it "pushes nothing for Number of Completed Packets whose handle line carries the walked device's address" do
        # the acknowledgement of a Read By Type Request, as printed in
        # spec/fixtures/btmon_raw_1789672574.log, frame/timestamp columns included
        expect(enqueued?([
          "> HCI Event: Number of Completed Packets (0x13) plen 5                                                                                    #303 2026-09-17 15:16:36.895169\r\n",
          "        Num handles: 1\r\n",
          "        Handle: 2048 (LE-ACL) Address: 02:00:14:00:00:40 (OUI 02-00-14)\r\n",
          "        Count: 1\r\n"])).to eq(false)

        # a walked private-address device, tool-prefixed header
        expect(enqueued?([
          "ruby[2062621]: > HCI Event: Number of Completed Packets (0x13) plen 5\r\n",
          "        Num handles: 1\r\n",
          "        Handle: 3584 (LE-ACL) Address: 7A:BB:CC:DD:EE:FF (Resolvable)\r\n",
          "        Count: 1\r\n"])).to eq(false)

        # two Walks in flight: one event acknowledging packets on both links
        expect(enqueued?([
          "> HCI Event: Number of Completed Packets (0x13) plen 9\r\n",
          "        Num handles: 2\r\n",
          "        Handle: 2048 (LE-ACL) Address: C2:00:00:00:00:18 (Static)\r\n",
          "        Count: 1\r\n",
          "        Handle: 2049 (LE-ACL) Address: 7A:BB:CC:DD:EE:FF (Resolvable)\r\n",
          "        Count: 2\r\n"])).to eq(false)
      end
    end
  end

  describe "btmon --color=never handling" do
    it "detects color-never support from the real btmon --help format" do
      handler = BlueHydra::BtmonHandler.allocate

      # BlueZ 5.86 advertises the option as "-c, --color [mode]" with the modes
      # listed separately (auto/always/never) - the literal "--color=never" is
      # never printed, which is why the old exact-substring check missed it.
      allow(handler).to receive(:btmon_help).and_return(
        "Usage:\n\tbtmon [options]\nOptions:\n\t-c, --color [mode]     Output color: auto/always/never\n\t-w, --write <file>     Save traces\n"
      )
      expect(handler.color_never_supported?).to eq(true)

      # also match an explicit "--color=never" spelling if a build uses it
      allow(handler).to receive(:btmon_help).and_return(
        "Options:\n\t--color=never  Disable colored output\n"
      )
      expect(handler.color_never_supported?).to eq(true)

      # older btmon with no color option at all
      allow(handler).to receive(:btmon_help).and_return(
        "Usage:\n\tbtmon [options]\nOptions:\n\t-w, --write <file>  Save traces\n"
      )
      expect(handler.color_never_supported?).to eq(false)
    end

    it "disables the color-stripping gsub and adds --color=never when supported" do
      supported = BlueHydra::BtmonHandler.allocate
      supported.instance_variable_set(:@command, "btmon --columns 170 -T -i hci0")
      allow(supported).to receive(:color_never_supported?).and_return(true)

      supported.configure_color_handling

      expect(supported.instance_variable_get(:@strip_colors)).to eq(false)
      expect(supported.instance_variable_get(:@command)).to include("--color=never")

      # older btmon without the flag keeps stripping and is left unmodified
      legacy = BlueHydra::BtmonHandler.allocate
      legacy.instance_variable_set(:@command, "btmon --columns 170 -T -i hci0")
      allow(legacy).to receive(:color_never_supported?).and_return(false)

      legacy.configure_color_handling

      expect(legacy.instance_variable_get(:@strip_colors)).to eq(true)
      expect(legacy.instance_variable_get(:@command)).not_to include("--color=never")
    end

    it "still strips color codes when reading from a file" do
      require 'tempfile'
      # a color-coded btmon message (as raw btmon logs contain) that passes the
      # enqueue filter (Extended Inquiry Result, 0x2f)
      content =
        "\e[0;35m> HCI Event: Extended Inquiry Result\e[0m (0x2f) plen 255   2015-12-10 11:30:24.387882\r\n" \
        "        Address: \e[0;33mDE:AD:BE:EF:CA:FE\e[0m (OUI DE-AD-BE)\r\n"

      file = Tempfile.new(['btmon_colored', '.log'])
      file.write(content)
      file.close

      queue = Queue.new
      begin
        # file mode (command does not start with "btmon") -> should still strip
        BlueHydra::BtmonHandler.new("cat #{file.path}", queue)
      rescue BtmonExitedError
        # expected at end of file
      end

      expect(queue.empty?).to eq(false)
      joined = queue.pop.join
      expect(joined).not_to include("\e[")            # no ANSI escapes remain
      expect(joined).to include("Extended Inquiry Result")
      expect(joined).to include("DE:AD:BE:EF:CA:FE")
    ensure
      file.unlink if file
    end
  end

  describe "a btmon line that is not valid UTF-8" do
    # btmon copies an advertised name into its output byte for byte (BlueZ
    # monitor/packet.c prints the AD field with "%s"; btmon 5.85 was seen to
    # pass 0xC3, 0xE2 0x80 and 0xFF through unchanged), so a name cut inside a
    # multibyte character, or sent in another charset, reaches the handler as
    # invalid UTF-8. Any regex match on such a line raises ArgumentError,
    # whichever color path is in use, so both are covered.

    # one LE Advertising Report as btmon -T renders it
    def advertising_report(address, name)
      "> HCI Event: LE Meta Event (0x3e) plen 27".b.ljust(133) + "#1 [hci0] 2026-11-18 11:06:40.000000\n".b +
        "      LE Advertising Report (0x02)\n" \
        "        Num reports: 1\n" \
        "        Event type: Connectable undirected - ADV_IND (0x00)\n" \
        "        Address type: Public (0x00)\n" \
        "        Address: #{address} (OUI 02-00-00)\n" \
        "        Data length: 15\n" \
        "        Flags: 0x06\n" \
        "          LE General Discoverable Mode\n" \
        "          BR/EDR Not Supported\n".b +
        "        Name (complete): ".b + name.b + "\n".b +
        "        RSSI: -60 dBm (0xc4)\n".b
    end

    # run the shipped PTY read loop over +bytes+ and return what it enqueued
    def messages_enqueued_by_spawn(bytes, strip_colors:)
      require 'tempfile'
      file = Tempfile.new(["btmon_invalid_utf8", ".log"])
      file.binmode
      file.write(bytes)
      file.close
      handler = BlueHydra::BtmonHandler.allocate
      queue   = Queue.new
      handler.instance_variable_set(:@command, "cat #{file.path}")
      handler.instance_variable_set(:@parse_queue, queue)
      handler.instance_variable_set(:@strip_colors, strip_colors)
      expect { handler.spawn }.to raise_error(BtmonExitedError) # end of input
      messages = []
      messages << queue.pop until queue.empty?
      messages
    ensure
      file&.unlink
    end

    [true, false].each do |strip_colors|
      it "replaces the invalid bytes with U+FFFD and reads on (color strip #{strip_colors ? 'on' : 'off, --color=never'})" do
        # 0xC3 is a two-byte lead with no continuation byte after it
        messages = messages_enqueued_by_spawn(
          advertising_report("02:00:00:00:00:01", "SYNTH-CAF\xC3") +
            advertising_report("02:00:00:00:00:02", "SYNTH-CLEAN"),
          strip_colors: strip_colors
        )

        expect(messages.size).to eq(2)
        expect(messages.flatten).to all(be_valid_encoding)
        name = messages[0].find { |l| l.include?("Name (complete):") }
        expect(name.chomp).to eq("        Name (complete): SYNTH-CAF\uFFFD")
        expect(messages[1].join).to include("Address: 02:00:00:00:00:02")
        expect(messages[1].join).to include("Name (complete): SYNTH-CLEAN")
      end
    end
  end

  describe "a pause in btmon's output" do
    def message(n)
      "> HCI Event: Extended Inquiry Result (0x2f) plen 255  #1 2026-11-18 11:06:40.00000#{n}\n        Name: caf\u00e9 #{n}\n"
    end

    # Runs +script+ through the shipped read loop, yielding the queue meanwhile.
    def handle(script)
      queue  = Queue.new
      thread = Thread.new { BlueHydra::BtmonHandler.new(script, queue) rescue BtmonExitedError }
      yield queue
    ensure
      thread.kill
      thread.join
    end

    it "hands on the last message without waiting for the next" do
      handle("printf '#{message(1)}#{message(2)}'; exec sleep 30") do |queue|
        got = Array.new(2) { queue.pop(timeout: 5)&.join&.delete("\r") }
        expect(got).to eq([message(1), message(2)])
      end
    end

    it "sends a message again, whole, if the pause was in the middle of it" do
      head, body = message(2).lines
      handle("printf '#{message(1)}#{head}'; sleep 0.4; printf '#{body}#{message(3)}'; exec sleep 30") do |queue|
        got = Array.new(4) { queue.pop(timeout: 5)&.join&.delete("\r") }
        expect(got).to eq([message(1), head, message(2), message(3)])
        expect(queue).to be_empty
      end
    end

    it "waits for a program that is held up rather than idle" do
      head, body = message(2).lines
      Dir.mktmpdir("btmon_spec") do |dir|
        File.write("#{dir}/busy.rb", <<~RUBY)
          $stdout.sync = true
          print #{(message(1) + head).dump}
          start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          nil while Process.clock_gettime(Process::CLOCK_MONOTONIC) - start < 0.5
          print #{body.dump}
          sleep 30
        RUBY
        handle("#{RbConfig.ruby} --disable-gems #{dir}/busy.rb") do |queue|
          got = Array.new(2) { queue.pop(timeout: 10)&.join&.delete("\r") }
          expect(got).to eq([message(1), message(2)])
          expect(queue).to be_empty
        end
      end
    end

    # Property 1: however the output is cut into reads, and wherever it pauses,
    # each line comes out once, whole and in order, and a pause is told once.
    it "reads the same lines wherever the output is cut" do
      stub_const("BlueHydra::BtmonHandler::QUIET", 0.001)
      handler = BlueHydra::BtmonHandler.allocate
      property_of {
        Array.new(range(1, 12)) { [sized(range(0, 30)) { string(:alnum) } + choose("", "\u00e9", "\r") + "\n", integer(40), boolean] }
      }.check(200) do |parts|
        lines = parts.map(&:first)
        bytes = lines.join.b
        reader, writer = IO.pipe
        writer.binmode
        thread = Thread.new do
          parts.each do |_, cut, pause|
            writer.write(bytes.slice!(0, cut))
            sleep 0.002 if pause
          end
          writer.write(bytes)
        ensure
          writer.close
        end
        seen = []
        handler.each_line(reader) { |line| seen << line }
        thread.join
        expect(seen.compact).to eq(lines), "cut #{parts.inspect} into #{seen.inspect}"
        expect(seen.each_cons(2)).not_to include([nil, nil])
        expect(seen.first).not_to be_nil
        reader.close
      end
    end
  end

  describe "btmon's own socket" do
    let(:sock) { instance_double(Socket, close: nil) }

    # The shipped read loop over a program called btmon that prints +output+.
    def run_btmon(output, options = "-T")
      Dir.mktmpdir("btmon_spec") do |dir|
        File.write("#{dir}/btmon", "#!/bin/sh\nprintf '#{output}'\n", perm: 0o755)
        path = ENV["PATH"]
        ENV["PATH"] = "#{dir}:#{path}"
        begin
          BlueHydra::BtmonHandler.new("btmon #{options}", Queue.new)
        rescue BtmonExitedError
          nil
        ensure
          ENV["PATH"] = path
        end
      end
    end

    before { allow(BlueHydra::SocketQueue).to receive_messages(enlarge: nil, filter: nil, watch: nil, unwatch: nil) }

    it "gets a longer queue and has its drops counted until btmon ends" do
      allow(BlueHydra::SocketQueue).to receive(:of_process).and_return([sock])
      run_btmon("Bluetooth monitor ver 5.88\\n= Note: a\\n= Note: b\\n= Note: c\\n")
      expect(BlueHydra::SocketQueue).to have_received(:of_process).with(Integer, 31).once
      expect(BlueHydra::SocketQueue).to have_received(:enlarge).with(sock, BlueHydra::BtmonHandler::SOCKET_QUEUE).once
      expect(BlueHydra::SocketQueue).to have_received(:watch).with(:btmon, sock).once
      expect(BlueHydra::SocketQueue).to have_received(:unwatch).with(:btmon, sock).once
      expect(sock).to have_received(:close).once
    end

    it "gets a filter for the controller btmon is on, but not for a raw log or without -i" do
      allow(BlueHydra::SocketQueue).to receive(:of_process).and_return([sock])
      filters = []
      allow(BlueHydra::SocketQueue).to receive(:filter) { |*args| filters << args }
      output = "Bluetooth monitor ver 5.88\\n= Note: a\\n= Note: b\\n"
      run_btmon(output, "--columns 170 -T -i hci12")
      expect(filters).to eq([[sock, BlueHydra::BtmonHandler.monitor_filter(12)]])
      run_btmon(output)
      Dir.mktmpdir do |dir|
        allow(BlueHydra).to receive(:config).and_return(BlueHydra.config.merge("btmon_rawlog" => true))
        allow(Dir).to receive(:exist?).and_call_original
        allow(Dir).to receive(:exist?).with("/var/log/blue_hydra").and_return(false)
        Dir.chdir(dir) { run_btmon(output, "-T -i hci12") }
      end
      expect(filters.size).to eq(1)
    end

    it "ends with btmon's own ending when that interrupts a write to the raw log" do
      allow(BlueHydra::SocketQueue).to receive(:of_process).and_return([])
      allow_any_instance_of(Zlib::GzipWriter).to receive(:puts).and_raise(Zlib::BufError)
      Dir.mktmpdir do |dir|
        allow(BlueHydra).to receive(:config).and_return(BlueHydra.config.merge("btmon_rawlog" => true))
        allow(Dir).to receive(:exist?).and_call_original
        allow(Dir).to receive(:exist?).with("/var/log/blue_hydra").and_return(false)
        Dir.chdir(dir) { expect { run_btmon("= Note: a\\n= Note: b\\n", "-T -i hci12") }.not_to raise_error }
      end
    end

    it "is not looked for while only the version has been printed, or in a replay" do
      allow(BlueHydra::SocketQueue).to receive(:of_process)
      run_btmon("Bluetooth monitor ver 5.88\\n")
      expect { BlueHydra::BtmonHandler.new("printf '= Note: a\\n= Note: b\\n'", Queue.new) }.to raise_error(BtmonExitedError)
      expect(BlueHydra::SocketQueue).not_to have_received(:of_process)
    end

    it "is left as it is, and that is logged, where it cannot be reached" do
      allow(BlueHydra::SocketQueue).to receive(:of_process).and_raise(Errno::EPERM)
      allow(BlueHydra.logger).to receive(:info)
      run_btmon("Bluetooth monitor ver 5.88\\n= Note: a\\n= Note: b\\n")
      expect(BlueHydra.logger).to have_received(:info).with(/btmon's socket cannot be reached \(Operation not permitted\)/).once
      expect(BlueHydra::SocketQueue).not_to have_received(:watch)
    end
  end

  describe "truncated/wrapped btmon output detection" do
    before { BlueHydra::CliUserInterfaceTracker.truncation_detected_count = 0 }

    it "counts every truncated line but warns/alerts only once" do
      handler = BlueHydra::BtmonHandler.allocate
      logger  = double("logger")
      allow(BlueHydra).to receive(:logger).and_return(logger)

      # the warn log and event are gated so they fire once, not per line
      expect(logger).to receive(:warn).once
      expect(BlueHydra).to receive(:send_event).once.with(
        'blue_hydra', hash_including(key: 'blue_hydra_btmon_truncated_output', severity: 'WARN')
      )

      # btmon truncates the name with ".." and wraps when --columns is too small
      handler.check_for_truncation("< HCI Command: Write Scan.. (0x03|0x001a) plen 1")
      handler.check_for_truncation("< HCI Command: LE Set Ext.. (0x08|0x0039) plen 2")
      handler.check_for_truncation("< HCI Command: LE Clear A.. (0x08|0x003d) plen 0")

      # the counter is NOT gated - every truncated line is counted
      expect(BlueHydra::CliUserInterfaceTracker.truncation_detected_count).to eq(3)
    end

    it "does not count, warn, or alert on full-width (untruncated) output" do
      handler = BlueHydra::BtmonHandler.allocate
      logger  = double("logger")
      allow(BlueHydra).to receive(:logger).and_return(logger)

      expect(logger).not_to receive(:warn)
      expect(BlueHydra).not_to receive(:send_event)

      handler.check_for_truncation("< HCI Command: Write Scan Enable (0x03|0x001a) plen 1")
      handler.check_for_truncation("        Status: Success (0x00)")

      expect(BlueHydra::CliUserInterfaceTracker.truncation_detected_count).to eq(0)
    end
  end

  describe "gzip log durability" do
    # flush_writer uses Zlib::SYNC_FLUSH, which raises Zlib::BufError when there
    # is nothing new to flush (e.g. an interval where every line was filtered
    # out). That previously crashed the btmon thread; flush_writer must swallow
    # it.
    it "flush_writer swallows Zlib::BufError when there is nothing new to flush" do
      require 'zlib'
      require 'tempfile'
      handler = BlueHydra::BtmonHandler.allocate
      file = Tempfile.new(['bh_flush', '.gz'])
      gz   = Zlib::GzipWriter.wrap(File.open(file.path, 'wb'))

      gz.puts("first line")
      handler.flush_writer(gz)                                 # flush real data - fine
      expect { handler.flush_writer(gz) }.not_to raise_error   # nothing new -> BufError guarded
      expect { handler.flush_writer(gz) }.not_to raise_error

      gz.close
      file.unlink
    end

    # opening the gzip log in binary mode ('wb') avoids the ASCII-8BIT -> UTF-8
    # conversion crash; here we confirm the resulting file is a valid,
    # decodable gzip after periodic flushes + close.
    it "writes a valid, decodable gzip log through periodic flushes" do
      require 'zlib'
      require 'tempfile'
      handler = BlueHydra::BtmonHandler.allocate
      file = Tempfile.new(['bh_valid', '.gz'])
      gz   = Zlib::GzipWriter.wrap(File.open(file.path, 'wb'))

      gz.puts("line one"); handler.flush_writer(gz)
      gz.puts("line two"); handler.flush_writer(gz)
      gz.close

      expect(Zlib::GzipReader.open(file.path, &:read)).to eq("line one\nline two\n")
      file.unlink
    end
  end
end
