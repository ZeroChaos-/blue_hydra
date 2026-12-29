require 'spec_helper'

describe BlueHydra::Parser do

  it "can calculate the indentation of a given line" do
    p = BlueHydra::Parser.new

    lines = [
      'test line',
      ' test line',
      '  test line',
      '   test line',
      '    test line',
      '     test line'
    ]

    lines.each_with_index do |ln, i|
      expect(p.line_depth(ln)).to eq(i)
    end
  end

  it "counts tabs, takes only leading whitespace and accepts a blank line" do
    p = BlueHydra::Parser.new
    expect(["\t\ttwo", "none  \tinside \r\n", "      Status: Success (0x00)\r\n", "", "\r\n"].map { |l| p.line_depth(l) })
      .to eq([2, 0, 6, 0, 2])
  end

  it "groups arrays of strings by whitespace depth" do
    p = BlueHydra::Parser.new
    x, y, z = "x", " y", "  z"

    a = [ x, x ]
    b = [ x, y ]
    c = [ x, x, y, y, z, x, y]

    ra = p.group_by_depth(a)
    rb = p.group_by_depth(b)
    rc = p.group_by_depth(c)
    expect(ra).to eq([[x],[x]])
    expect(rb).to eq([[x,y]])
    expect(rc).to eq([[x], [x, y, y, z], [x, y]])
  end


  it "converts a chunk of info about a device into a hash of attributes" do
    filepath = File.expand_path('../fixtures/btmon.stdout', __FILE__)
    command = "cat #{filepath} && sleep 1"
    queue1  = Queue.new
    queue2  = Queue.new

    begin
      BlueHydra::BtmonHandler.new(command, queue1)
    rescue BtmonExitedError
      # will be raised in file mode
    end

    chunker = BlueHydra::Chunker.new(queue1, queue2)

    Thread.new do
      chunker.chunk_it_up
    end

    chunks = []

    sleep 2 # let the chunker chunk

    until queue2.empty?
      chunks << queue2.pop
    end

    parsers = chunks.map do |c|
      p = BlueHydra::Parser.new(c)
      p.parse
      p
    end

    addrs = parsers.map do |p|
      p.attributes[:address]
    end.reject{|x| x == nil }

    addrs_per_device = addrs.map(&:uniq).map(&:count).uniq
    expect(addrs_per_device).to eq([1]) # 1 addr per device :)
  end

  it "extracts the address and lmp_version from a combined 'Handle: N Address: MAC' version event" do
    # Current btmon puts the handle and address on one line. The /^Handle:/ case
    # is matched before /^Address:/, so it must also pull the address out - else
    # attributes[:address] is nil and the whole result (incl. the version) is
    # dropped in the parser thread, which is why remote versions never reached
    # the VERS column.
    chunk = [[
      "> HCI Event: Read Remote Version Complete (0x0c) plen 8   #5 2026-07-31 14:00:00.000000",
      "        Status: Success (0x00)",
      "        Handle: 256 Address: 02:00:08:00:00:32 (OUI 02-00-08)",
      "        LMP version: Bluetooth 6.0 (0x0e) - Subversion 16904 (0x4208)",
      "        Manufacturer: Broadcom Corporation (15)",
      "last_seen: 1785521070"
    ]]

    p = BlueHydra::Parser.new(chunk)
    p.parse

    expect(p.attributes[:address]).to eq(["02:00:08:00:00:32"])
    expect(p.attributes[:lmp_version]).to eq(["Bluetooth 6.0 (0x0e) - Subversion 16904 (0x4208)"])
    expect(p.attributes[:classic_handle]).to eq(["256"]) # handle without the "Address" suffix

    # a version read is transport-agnostic; it must NOT assert classic_mode
    # (which would mislabel an LE device and make it a wasted l2ping candidate)
    expect(p.attributes[:classic_mode]).to be_nil
    expect(p.attributes[:le_mode]).to be_nil
  end

  it "does NOT assert classic_mode for a Disconnect Complete (transport-agnostic) event" do
    # Disconnect Complete (0x05) is shared by BR/EDR and LE ACL links and now
    # carries Handle+Address. Its second line is "Status:", so @bt_mode defaults
    # to classic - but stamping classic_mode=true here would mislabel every LE
    # device we auto-connect (each attempt produces a Disconnect Complete) and
    # flood the classic info_scan_queue with LE devices. It must only refresh
    # last_seen / address, never assert a transport.
    chunk = [[
      "> HCI Event: Disconnect Complete (0x05) plen 4   #190 2026-07-31 14:04:45.235779",
      "        Status: Success (0x00)",
      "        Handle: 2049 Address: C2:00:00:00:00:18 (Static)",
      "        Reason: Connection Failed to be Established (0x3e)",
      "last_seen: 1785521085"
    ]]

    p = BlueHydra::Parser.new(chunk)
    p.parse

    expect(p.attributes[:address]).to eq(["C2:00:00:00:00:18"])
    expect(p.attributes[:last_seen]).to eq([1785521085])
    expect(p.attributes[:classic_mode]).to be_nil
    expect(p.attributes[:le_mode]).to be_nil
  end
end

# BlueZ 5.88 btmon output the parser missed; these excerpts are from the vhci e2e
# run (emulated peers).
describe "BlueHydra::Parser on current btmon" do
  def parse(lines)
    p = BlueHydra::Parser.new([lines.map { |l| "#{l}\n" } + ["last_seen: 1797645713"]])
    p.parse
    p.attributes
  end

  it "reads Read Remote Supported Features as page 0" do
    a = parse(["> HCI Event: Read Remote Supported Features (0x0b) plen 11",
               "        Request: #524 (0.229 msec)",
               "        Status: Success (0x00)",
               "        Handle: 1 (BR-ACL) Address: 00:AA:01:05:00:05 (OUI 00-AA-01)",
               "        Features[0/0][8]:",
               "        a7 08 08 c6 d8 1f 7b 83                          ......{.        ",
               "          3 slot packets",
               "          5 slot packets",
               "          Extended features"])
    expect(a[:classic_features_bitmap]).to eq([["0", "0xa7 0x08 0x08 0xc6 0xd8 0x1f 0x7b 0x83"]])
    expect(a[:classic_features]).to eq(["3 slot packets, 5 slot packets, Extended features"])
    expect(a[:classic_unknown]).to be_nil
  end

  it "reads the page from Read Remote Extended Features" do
    a = parse(["> HCI Event: Read Remote Extended Features (0x23) plen 13",
               "        Request: #530 (0.010 msec)",
               "        Status: Success (0x00)",
               "        Handle: 1 (BR-ACL) Address: 00:AA:01:05:00:05 (OUI 00-AA-01)",
               "        Page: 1/1",
               "        Features[1/0][8]:",
               "        03 00 00 00 00 00 00 00                          ........        ",
               "          Secure Simple Pairing (Host Support)",
               "          LE Supported (Host)"])
    expect(a[:classic_features_bitmap]).to eq([["1", "0x03 0x00 0x00 0x00 0x00 0x00 0x00 0x00"]])
    expect(a[:classic_features]).to eq(["Secure Simple Pairing (Host Support), LE Supported (Host)"])
  end

  it "reads LE Read Remote Used Features as LE features" do
    a = parse(["> HCI Event: LE Meta Event (0x3e) plen 12",
               "      LE Read Remote Used Features (0x04)",
               "        Request: #138 (0.003 msec)",
               "        Status: Success (0x00)",
               "        Handle: 1 (LE-ACL) Address: 00:AA:01:01:00:01 (OUI 00-AA-01)",
               "        Features[0/0][8]:",
               "        40 39 00 f3 01 00 00 00                          @9......        ",
               "          LL Privacy",
               "          LE 2M PHY"])
    expect(a[:le_features_bitmap]).to eq([["0", "0x40 0x39 0x00 0xf3 0x01 0x00 0x00 0x00"]])
    expect(a[:le_features]).to eq(["LL Privacy, LE 2M PHY"])
  end

  it "reads every page of LE Read All Remote Features Complete" do
    a = parse(["> HCI Event: LE Meta Event (0x3e) plen 254",
               "      LE Read All Remote Features Complete (0x2b)",
               "        Status: Success (0x00)",
               "        Handle: 1 (LE-ACL) Address: 00:AA:01:01:00:01 (OUI 00-AA-01)",
               "        Max Pages: 0x01",
               "        Valid Pages: 0x01",
               "        Features[0/0][8]:",
               "        40 39 00 f3 01 00 00 80                          @9......        ",
               "          LL Privacy",
               "          LL Extended Feature Set",
               "        Features[1/0][8]:",
               "        00 03 00 00 00 00 00 00                          ........        ",
               "          Shorter Connection Intervals",
               "        Features[1/1][8]:",
               "        00 00 00 00 00 00 00 00                          ........        ",
               "        Features[1/2][8]:",
               "        00 00 00 00 00 00 00 04                          ........        "])
    expect(a[:address].uniq).to eq(["00:AA:01:01:00:01"])
    expect(a[:le_features_bitmap]).to eq(
      [["0", "0x40 0x39 0x00 0xf3 0x01 0x00 0x00 0x80"],
       ["1", (%w[0x00 0x03] + ["0x00"] * 21 + ["0x04"]).join(" ")]]
    )
    expect(a[:le_features]).to eq(["LL Privacy, LL Extended Feature Set", "Shorter Connection Intervals"])
    expect(a[:le_unknown]).to be_nil
  end

  it "reads the address of a classic mgmt Device Found" do
    a = parse(["@ MGMT Event: Device Found (0x0012) plen 19",
               "        BR/EDR Address: 00:AA:01:05:00:05 (OUI 00-AA-01)",
               "        RSSI: -60 dBm (0xc4)",
               "        Flags: 0x00000003",
               "          Confirm Name",
               "          Legacy Pairing",
               "        Data length: 5",
               "        Data[5]:",
               "        04 0d 0c 02 00                                   .....           ",
               "        Class: 0x00020c",
               "          Major class: Phone (cellular, cordless, payphone, modem)",
               "          Minor class: Smart phone"])
    expect(a[:address]).to eq(["00:AA:01:05:00:05"])
    expect(a[:classic_mode]).to eq([true])
    expect(a[:classic_minor_class]).to eq(["Smart phone"])
    expect(a[:le_random_address_type]).to be_nil
  end

  it "leaves a label without its hex dump alone" do
    a = parse(["> HCI Event: Read Remote Supported Features (0x0b) plen 11",
               "        Status: Success (0x00)",
               "        Handle: 1 (BR-ACL) Address: 00:AA:01:05:00:05 (OUI 00-AA-01)",
               "        Features[0/0][8]:",
               "          3 slot packets"])
    expect(a[:classic_features_bitmap]).to be_nil
    expect(a[:classic_features]).to be_nil
  end
end

# A failed Read Remote Version Complete still carries a full payload, filled with
# Reserved (0xff) / Manufacturer 65535. Recording it overwrites a device's real
# version with junk, which is what happened on-device to 26 of 65 version reads.
describe "BlueHydra::Parser#parse_single_line" do
  def attributes(line)
    parser = BlueHydra::Parser.new
    parser.parse_single_line(line, "le", "last_seen: 1449765068")
    parser.attributes
  end

  it "takes a field by its whole label only" do
    address = "02:00:00:00:00:01"
    ["Address", "Peer address", "LE Address", "BR/EDR Address"].each do |label|
      expect(attributes("        #{label}: #{address} (Static)\r\n")[:address]).to eq([address]), label
    end
    ["Direct address", "Peer resolvable private address"].each do |label|
      expect(attributes("        #{label}: #{address} (Static)\r\n")).to eq({}), label
    end
  end

  it "takes the UUID out of a service data label" do
    expect(attributes("        Service Data (UUID 0xfe9f): 0000\r\n")).to eq(le_service_uuids: ["0xfe9f"])
  end

  it "ignores lines without a label" do
    ["", "\r\n", "        Connectable\r\n", ":\r\n"].each { |line| expect(attributes(line)).to eq({}), line.inspect }
  end
end

describe "BlueHydra::Parser failed remote-version reads" do
  def version_chunk(status)
    [[
      "> HCI Event: Read Remote Version Complete (0x0c) plen 8",
      "        Status: #{status}",
      "        Handle: 2048 (LE-ACL) Address: 02:00:07:00:00:31 (OUI 02-00-07)",
      "        LMP version: #{status =~ /Success/ ? 'Bluetooth 5.0 (0x09) - Subversion 22 (0x0016)' : 'Reserved (0xff) - Subversion 65535 (0xffff)'}",
      "        Manufacturer: #{status =~ /Success/ ? 'Broadcom Corporation (15)' : 'Ericsson Technology Licensing (65535)'}",
      "last_seen: 1449747024"
    ]]
  end

  it "records the version when the read succeeded" do
    parser = BlueHydra::Parser.new(version_chunk("Success (0x00)"))
    parser.parse
    expect(parser.attributes[:lmp_version].first).to eq("Bluetooth 5.0 (0x09) - Subversion 22 (0x0016)")
    expect(parser.attributes[:address].first).to eq("02:00:07:00:00:31")
  end

  it "ignores the version when the read failed" do
    parser = BlueHydra::Parser.new(version_chunk("Connection Failed to be Established (0x3e)"))
    parser.parse
    expect(parser.attributes[:lmp_version]).to be_nil
    expect(parser.attributes[:manufacturer]).to be_nil
    # the address is still good - only the payload the failure invalidates is dropped
    expect(parser.attributes[:address].first).to eq("02:00:07:00:00:31")
  end

  it "does not suppress payloads on unrelated events that carry a status" do
    # an LE Connection Complete failure must not stop us recording other data
    chunk = [[
      "> HCI Event: LE Meta Event (0x3e) plen 19",
      "        LE Connection Complete (0x01)",
      "        Status: Unknown Connection Identifier (0x02)",
      "        Address: 02:00:07:00:00:31 (OUI 02-00-07)",
      "last_seen: 1449747024"
    ]]
    parser = BlueHydra::Parser.new(chunk)
    parser.parse
    expect(parser.attributes[:address].first).to eq("02:00:07:00:00:31")
  end
end

# Whether an advertiser declared itself connectable decides whether a connect to
# it could ever succeed. Over a 47 hour run 733 of 1329 attempted addresses had
# never once advertised as connectable - attempts that could not have worked. See
# BlueHydra::ConnectTracker and the connect_to_nonconnectable config.
describe "BlueHydra::Parser advertising connectability" do
  def parse(lines)
    chunk  = lines + ["last_seen: #{Time.now.to_i}"]
    parser = BlueHydra::Parser.new([chunk])
    parser.parse
    parser.attributes
  end

  # the extended form: a Props bitmask with the bits named underneath
  def extended(props, *flags)
    ["> HCI Event: LE Meta Event (0x3e) plen 57   #1 2026-09-21 08:52:19.588311\r\n",
     "      LE Extended Advertising Report (0x0d)\r\n",
     "        Num reports: 1\r\n",
     "        Entry 0\r\n",
     "          Event type: #{props}\r\n",
     "            Props: #{props}\r\n"] +
      flags.map { |f| "              #{f}\r\n" } +
      ["          Address type: Random (0x01)\r\n",
       "          Address: 7A:BB:CC:DD:EE:FF (Static)\r\n"]
  end

  context "extended advertising reports (0x0d)" do
    it "records connectable when the Connectable bit is named" do
      attrs = parse(extended("0x0013", "Connectable", "Scannable", "Use legacy advertising PDUs"))
      expect(attrs[:le_connectable]).to eq([true])
      expect(attrs[:address]).to eq(["7A:BB:CC:DD:EE:FF"])
    end

    it "records NOT connectable when the bit is absent" do
      attrs = parse(extended("0x0012", "Scannable", "Use legacy advertising PDUs"))
      expect(attrs[:le_connectable]).to eq([false])
    end

    it "records NOT connectable for a bare non-connectable beacon" do
      attrs = parse(extended("0x0010", "Use legacy advertising PDUs"))
      expect(attrs[:le_connectable]).to eq([false])
    end

    # btmon carries the Connectable bit onto the scan response of a connectable
    # advertiser, so SCAN_RSP needs no special case in the extended form
    it "records connectable from a scan response that kept the bit" do
      attrs = parse(extended("0x001b", "Connectable", "Scannable", "Scan response",
                             "Use legacy advertising PDUs"))
      expect(attrs[:le_connectable]).to eq([true])
    end
  end

  context "legacy advertising reports (0x02), which name the PDU on one line" do
    def legacy(event_type)
      ["> HCI Event: LE Meta Event (0x3e) plen 42   #1 2026-09-21 08:52:19.588311\r\n",
       "      LE Advertising Report (0x02)\r\n",
       "        Num reports: 1\r\n",
       "        Event type: #{event_type}\r\n",
       "        Address type: Random (0x01)\r\n",
       "        Address: 7A:BB:CC:DD:EE:FF (Static)\r\n"]
    end

    it "reads ADV_IND as connectable" do
      expect(parse(legacy("Connectable undirected - ADV_IND (0x00)"))[:le_connectable]).to eq([true])
    end

    it "reads ADV_DIRECT_IND as connectable" do
      expect(parse(legacy("Connectable directed - ADV_DIRECT_IND (0x01)"))[:le_connectable]).to eq([true])
    end

    # "Non connectable" must not match a naive search for "Connectable"
    it "reads ADV_NONCONN_IND as not connectable" do
      expect(parse(legacy("Non connectable undirected - ADV_NONCONN_IND (0x03)"))[:le_connectable])
        .to eq([false])
    end

    it "gives a device that is not connectable the flag the kernel has for it" do
      expect(parse(legacy("Non connectable undirected - ADV_NONCONN_IND (0x03)"))[:le_flags]).to eq(["Not Connectable"])
      expect(parse(extended("0x0010", "Use legacy advertising PDUs"))[:le_flags]).to eq(["Not Connectable"])
      expect(parse(legacy("Connectable undirected - ADV_IND (0x00)"))[:le_flags]).to be_nil
      expect(parse(legacy("Scan response - SCAN_RSP (0x04)"))[:le_flags]).to be_nil
      expect(parse(extended("0x0013", "Connectable", "Scannable"))[:le_flags]).to be_nil
    end

    it "reads ADV_SCAN_IND as not connectable" do
      expect(parse(legacy("Scannable undirected - ADV_SCAN_IND (0x02)"))[:le_connectable]).to eq([false])
    end

    # a scan response says nothing either way, so it must record nothing rather
    # than record false
    it "records nothing for a bare scan response" do
      expect(parse(legacy("Scan response - SCAN_RSP (0x04)"))[:le_connectable]).to be_nil
    end

    # the extended form's bitmask arriving ungrouped carries no flags on the line
    it "records nothing for a bare hex Event type with no flags" do
      expect(parse(legacy("0x0013"))[:le_connectable]).to be_nil
    end
  end

  it "records nothing for a chunk with no advertising report at all" do
    attrs = parse([
      "> HCI Event: Read Remote Version Complete (0x0c) plen 8   #1 2026-09-21 08:52:19.588311\r\n",
      "        Status: Success (0x00)\r\n",
      "        Handle: 256 Address: 7A:BB:CC:DD:EE:FF (OUI AA-BB-CC)\r\n",
      "        LMP version: Bluetooth 5.4 (0x0d) - Subversion 1 (0x0001)\r\n"
    ])
    expect(attrs[:le_connectable]).to be_nil
    expect(attrs[:classic_connectable]).to be_nil
  end
end
