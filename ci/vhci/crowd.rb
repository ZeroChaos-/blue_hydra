# A crowd of simulated Bluetooth devices around one emulated controller.
#
# CrowdProxy is a VhciProxy: the kernel sees a new controller whose setup and
# housekeeping a btvirt controller answers. Everything the crowd would answer
# (scans, inquiries, connects, GATT) is answered here instead, so hundreds of
# devices need no controllers of their own. Crowd.landing is the crowd of
# ci/vhci/landing.rb.
#
# Every device, address, name and payload is made up from the seed.
require "set"
require_relative "../../spec/support/vhci_proxy"
$LOAD_PATH.unshift(File.expand_path("../../lib", __dir__))
require_relative "../../spec/support/fake_att_peer"

module Crowd
  Codec = BlueHydra::AttCodec

  # One device. +interval+ is the mean time between its advertising events in
  # seconds, nil for a classic device, which does not advertise, +loss+ what
  # the way to the scanner costs in dB on top of distance.
  class Device
    attr_reader :kind, :address, :connectable, :interval, :data, :scan_response, :database, :server_mtu,
                :classic, :version, :rssi, :rng, :heard, :connects, :links, :pages
    attr_accessor :on_at, :first_heard, :left_at, :linked

    def initialize(kind:, address:, interval:, data:, rssi:, rng:, connectable: true, scan_response: nil,
                   database: nil, server_mtu: 185, classic: nil, version: [0x0c, 0x004c, 0x0001])
      raise ArgumentError, "#{data.bytesize} octets do not fit an advertisement" if data.bytesize > 31
      @kind, @address, @interval, @data, @rssi, @rng = kind, address, interval, data, rssi, rng
      @connectable, @scan_response, @database, @server_mtu = connectable, scan_response, database, server_mtu
      @classic, @version = classic, version
      @heard = @connects = @links = @pages = @late_tries = @late_pages = 0
    end

    # The next advertising event, 0 to 10 ms late as the specification asks.
    def next_event
      interval + rng.rand * 0.01
    end

    def hear(now)
      @first_heard ||= now
      @heard += 1
    end

    # Tries to connect, those made once the device had left counted apart too.
    attr_reader :late_tries, :late_pages

    def connect!
      @connects += 1
      late!
    end

    def page!
      @pages += 1
      @late_pages += 1 if left_at
      late!
    end

    def late!
      @late_tries += 1 if left_at
    end

    def link!
      @links += 1
    end

    def to_h
      { kind: kind, address: address, on_at: on_at, first_heard: first_heard, heard: heard, connects: connects,
        links: links, rssi: rssi.round, connectable: connectable, classic: classic && classic[:name] }
    end
  end

  # What reaches the scanner: distance, bodies, fading, and collisions between
  # all the devices that share the three advertising channels.
  class Radio
    AIRTIME     = 0.00035 # seconds an advertisement occupies one channel
    SENSITIVITY = -95

    def initialize(airtime = AIRTIME)
      @airtime = airtime
      @load    = 0.0
    end

    attr_reader :load # advertising events per second on the air

    def add(device)
      @load += 1 / device.interval if device.interval
    end

    def remove(device)
      @load -= 1 / device.interval if device.interval
    end

    # RSSI of one advertisement of +device+, or nil when it is lost. An
    # advertisement collides with any other that overlaps it, but a strong one
    # is received over weaker ones.
    def receive(device, rng = device.rng)
      rssi  = device.rssi + gauss(rng) * 4
      weak  = ((-40 - rssi) / 45.0).clamp(0.1, 1.0)
      clear = Math.exp(-2 * @load * @airtime * weak)
      rssi.round.clamp(-127, 20) if rssi > SENSITIVITY && rng.rand < clear
    end

    private

    def gauss(rng)
      Math.sqrt(-2 * Math.log(1 - rng.rand)) * Math.cos(2 * Math::PI * rng.rand)
    end
  end

  # 180 passengers in 30 rows of six, the scanner on a seat in row 12.
  module Cabin
    ROWS    = 30
    SEATS   = 6
    SCANNER = [12, 2].freeze

    module_function

    # Path loss from seat +number+ in dB, with the seats and people between.
    def rssi(number, rng, extra: 0)
      row, seat = (number / SEATS) % ROWS, number % SEATS
      metres = Math.hypot((row - SCANNER[0]) * 0.8, (seat - SCANNER[1]) * 0.5) + 0.4
      -46 - 26 * Math.log10(metres) - rng.rand * 14 - extra
    end
  end

  module_function

  def ad(type, bytes)
    [bytes.bytesize + 1, type].pack("CC") + bytes.b
  end

  APPLE     = [0x004c].pack("v").freeze
  MICROSOFT = [0x0006].pack("v").freeze
  FLAGS     = "\x1a".b.freeze

  # +top+ is the two most significant bits: 0b11 static, 0b01 resolvable
  # private, 0b00 non-resolvable private.
  def random_address(rng, top)
    first = rng.rand(0x40) | (top << 6)
    ([first] + Array.new(5) { rng.rand(256) }).map { |b| format("%02X", b) }.join(":")
  end

  def phone_database(name, model, maker, reject_secondary)
    services = GattDatabase.build do
      primary(0x1800) do
        characteristic 0x2a00, value: name
        characteristic 0x2a01, value: [0x0040].pack("v")
      end
      primary(0x1801) { characteristic 0x2a05, props: [:indicate] }
      primary(0x180a) do
        characteristic 0x2a29, value: maker
        characteristic 0x2a24, value: model
      end
      primary(0x180f) { characteristic 0x2a19, props: %i[read notify], read_error: 0x05 }
    end.services
    GattDatabase.new(services, reject_secondary: reject_secondary)
  end

  # +count+ of each kind. Beacons and headphones are on from the start; phones
  # and laptops come on when the crowd lands, within a few seconds of each other.
  # Each passenger has one pair of headphones, the LE ones spread among the seats.
  def landing(seed: 1, phones: 180, beacons: 180, laptops: 180, headphones: 144, le_headphones: 36)
    make = lambda do |count, offset, extra, &block|
      Array.new(count) do |n|
        rng = Random.new(seed * 100_000 + offset + n)
        block.call(n, rng, Cabin.rssi(n, rng, extra: extra))
      end
    end
    pairs = headphones + le_headphones
    { cruise: make.call(beacons, 0, 8) { |n, rng, rssi| beacon(n, rng, rssi) } +
              make.call(pairs, 30_000, 6) { |n, rng, rssi|
                (n + 1) * le_headphones / pairs > n * le_headphones / pairs ? le_headphone(n, rng, rssi) : headphone(n, rng, rssi)
              },
      landed: make.call(phones, 10_000, 0) { |n, rng, rssi| phone(n, rng, rssi) } +
              make.call(laptops, 20_000, 4) { |n, rng, rssi| laptop(n, rng, rssi) } }
  end

  # Three in five are iPhones, which advertise often while in use. Of the rest,
  # one in ten sits on its Bluetooth settings page and so answers inquiries.
  def phone(n, rng, rssi)
    if n % 5 < 3
      data = ad(0x01, FLAGS) + ad(0x0a, "\x0c") + ad(0xff, APPLE + "\x10\x05".b + rng.bytes(5))
      Device.new(kind: :phone, address: random_address(rng, 0b01), interval: 0.2 + rng.rand * 0.3, data: data,
                 rssi: rssi, rng: rng, database: phone_database("iPhone", "iPhone#{12 + n % 6},#{1 + n % 4}", "Apple Inc.", false))
    else
      classic = { address: format("02:00:5A:00:%02X:%02X", n >> 8, n & 0xff), name: "Phone #{n}", class: 0x5a020c } if n % 10 == 3
      Device.new(kind: :phone, address: random_address(rng, 0b01), interval: 0.8 + rng.rand * 0.4,
                 data: ad(0x16, [0xfef3].pack("v") + rng.bytes(27)), rssi: rssi, rng: rng, server_mtu: 517,
                 database: phone_database("Phone #{n}", "Model #{n % 9}", "Example", true), classic: classic,
                 version: [0x0d, 0x001d, 0x0100 + n % 7])
    end
  end

  # Two thirds are item finders, the rest iBeacons.
  def beacon(n, rng, rssi)
    if n % 3 < 2
      Device.new(kind: :beacon, address: random_address(rng, 0b11), interval: 2.0,
                 data: ad(0xff, APPLE + "\x12\x19\x10".b + rng.bytes(24)), rssi: rssi, rng: rng,
                 database: GattDatabase.build { primary(0x1800) { characteristic 0x2a00, value: "Tag" } })
    else
      uuid = ["b1e4d7a05c3f4e219a6b0aa010000003"].pack("H*")
      Device.new(kind: :beacon, address: random_address(rng, 0b11), interval: 0.35 + rng.rand * 0.65, connectable: false,
                 data: ad(0x01, "\x06") + ad(0xff, APPLE + "\x02\x15".b + uuid + [1, n, -59].pack("nnc")), rssi: rssi, rng: rng)
    end
  end

  def laptop(n, rng, rssi)
    if n.even?
      data = ad(0x01, FLAGS) + ad(0xff, APPLE + "\x0c\x0e".b + rng.bytes(14))
      Device.new(kind: :laptop, address: random_address(rng, 0b01), interval: 0.25 + rng.rand * 0.25, data: data,
                 rssi: rssi, rng: rng, database: phone_database("MacBook", "Mac#{14 + n % 3},#{1 + n % 9}", "Apple Inc.", false))
    else
      classic = { address: format("02:00:1A:00:%02X:%02X", n >> 8, n & 0xff), name: "LAPTOP-#{n}", class: 0x2a010c } if n % 20 == 1
      Device.new(kind: :laptop, address: random_address(rng, 0b00), interval: 0.3 + rng.rand * 0.4, connectable: false,
                 data: ad(0xff, MICROSOFT + "\x01\x09\x20\x02".b + rng.bytes(23)), rssi: rssi, rng: rng, classic: classic)
    end
  end

  # Classic only and discoverable, since nothing shows one that is not.
  def headphone(n, rng, rssi)
    address = format("02:00:48:00:%02X:%02X", n >> 8, n & 0xff)
    Device.new(kind: :headphone, address: address, interval: nil, connectable: false, data: "".b, rssi: rssi, rng: rng,
               classic: { address: address, name: "Headphones #{n}", class: 0x240418 }, version: [0x0b, 0x000a, 0x0200 + n % 5])
  end

  def le_headphone(n, rng, rssi)
    database = GattDatabase.build do
      primary(0x1800) { characteristic 0x2a00, value: "Buds #{n}" }
      primary(0x180a) { characteristic 0x2a29, value: "Example Audio" }
      primary(0x180f) { characteristic 0x2a19, value: [40 + n % 60].pack("C") }
    end
    Device.new(kind: :le_headphone, address: random_address(rng, n.even? ? 0b11 : 0b01), interval: 0.2 + rng.rand * 0.2,
               data: ad(0x01, "\x06") + ad(0x09, "Buds #{n}") + ad(0x03, [0x180f].pack("v")), rssi: rssi, rng: rng,
               database: database, version: [0x0c, 0x000a, 0x0300 + n % 5])
  end

  # A link to one device of the crowd.
  Link = Struct.new(:handle, :device, :mtu, :classic)

  class CrowdProxy < VhciProxy
    TICK      = 0.005
    MAX_LINKS = 10          # LE links the controller holds at once
    CONNECT_INTERVAL = 0.03 # seconds; a request is answered on the next one but one
    PAGE_TIMEOUT     = 5.12
    PAGE_MISSED      = 0.1  # share of pages a device does not answer, being busy

    H4_ACL = 0x02
    EV_INQUIRY_COMPLETE = 0x01
    EV_REMOTE_NAME      = 0x07
    EV_REMOTE_FEATURES  = 0x0b
    EV_REMOTE_VERSION   = 0x0c
    EV_PACKETS_DONE     = 0x13
    EV_REMOTE_EXT_FEATURES = 0x23
    EV_EXT_INQUIRY      = 0x2f

    OP_INQUIRY = 0x0401
    OP_INQUIRY_CANCEL = 0x0402
    OP_CREATE_CONN = 0x0405
    OP_CREATE_CONN_CANCEL = 0x0408
    OP_REMOTE_NAME = 0x0419
    OP_REMOTE_NAME_CANCEL = 0x041a
    OP_REMOTE_FEATURES = 0x041b
    OP_REMOTE_EXT_FEATURES = 0x041c
    OP_REMOTE_VERSION = 0x041d
    OP_READ_TX_POWER = 0x0c2d
    OP_READ_RSSI = 0x1405
    OP_LE_CLEAR_ACCEPT = 0x2010
    OP_LE_ADD_ACCEPT = 0x2011
    OP_LE_REMOVE_ACCEPT = 0x2012
    OP_LE_CONN_UPDATE = 0x2013
    OP_LE_REMOTE_FEATURES = 0x2016
    OP_LE_ALL_REMOTE_FEATURES = 0x2088
    OP_LE_DATA_LENGTH = 0x2022
    OP_LE_SET_PHY = 0x2032
    OP_LE_EXT_SCAN_PARAMS = 0x2041
    OP_LE_EXT_SCAN_ENABLE = 0x2042

    ST_UNKNOWN_COMMAND = 0x01
    ST_PAGE_TIMEOUT = 0x04
    ST_CONNECTION_LIMIT = 0x09
    ST_CONNECTION_TIMEOUT = 0x08
    ST_LOCAL_HOST_ENDED = 0x16

    ATT_CID = 0x0004

    ADV_CONNECTABLE = 0x0013
    ADV_NOT_CONNECTABLE = 0x0010
    SCAN_RESPONSE = 0x001b

    attr_reader :radio, :reports, :devices, :inquiries, :inquiries_finished

    # +duplicates+ is how many advertisements the controller's duplicate filter
    # remembers. Real ones hold few: with filtering on, an MT7925 reported the
    # same device four times in the median scan.
    def initialize(backend, hears: true, duplicates: 64, seed: 1, airtime: Radio::AIRTIME, **options)
      super(backend, **options)
      @radio      = Radio.new(airtime)
      @late       = 0
      @hears      = hears
      @rng        = Random.new(seed)
      @duplicates = duplicates
      @devices    = []
      @reports    = Hash.new(0) # epoch second => advertising reports sent
      @inquiries  = 0
      @inquiries_finished = 0
      @ticks      = Hash.new { |hash, tick| hash[tick] = [] }
      @tick       = tick_at(monotonic)
      @added      = Queue.new
      forget_host
    end

    # Most seconds the emulator has been behind its own clock. A crowd it cannot
    # keep up with is thinner than it was asked to be.
    def lateness
      @late * TICK
    end

    # Bring +devices+ on the air, each after a random share of +within+ seconds,
    # to go out of range +stay+ seconds later if that is given.
    def add(devices, within: 0, stay: nil)
      @added << [devices, within, stay]
      @wake_w.write("a")
    end

    # +devices+ have gone out of range.
    def leave(devices)
      devices.each { |device| device.left_at = Time.now.to_f }
      devices.each { |device| @radio.remove(device) }
    end

    private

    # What the host set up, which its reset ends.
    def forget_host
      @links&.each_value { |link| link.device.linked = false unless link.classic }
      @scanning = false
      @scan = { policy: 0, active: true, duty: 1.0, filter: true }
      @seen = {}
      @accept = Set.new
      @links = {}
      @connecting = nil
      @inquiry = nil
      @paging = nil
      @next_handle = 0x0800
    end

    def tick_at(time)
      (time / TICK).ceil
    end

    def later(seconds, &block)
      @ticks[[tick_at(monotonic + seconds), @tick + 1].max] << block
    end

    def forward
      loop do
        wait = (@tick + 1) * TICK - monotonic
        ready, = IO.select([@vhci, @user, @wake_r], nil, nil, wait.clamp(0, TICK))
        run_due
        next unless ready
        if ready.include?(@wake_r)
          return if @wake_r.read_nonblock(16).include?("x")
          take_added
        end
        from_host(@vhci.sysread(READ_SIZE)) if ready.include?(@vhci)
        if ready.include?(@user)
          packet = @user.sysread(READ_SIZE)
          track_links(packet)
          to_host(rewrite(packet))
        end
      end
    rescue IOError, SystemCallError => e
      warn "#{self.class}: hci#{@index} stopped answering: #{e.class} #{e.message}"
    end

    def run_due
      now   = (monotonic / TICK).floor
      @late = [@late, now - @tick - 1].max
      while @tick < now
        @tick += 1
        @ticks.delete(@tick)&.each(&:call)
      end
    end

    def take_added
      until @added.empty?
        devices, within, stay = @added.pop
        devices.each do |device|
          later(device.rng.rand * within) do
            device.on_at ||= Time.now.to_f
            @devices << device
            @radio.add(device)
            later(stay) { leave([device]) } if stay
            later(device.rng.rand * device.interval) { advertise(device) } if device.interval
          end
        end
      end
    end

    def event(code, params)
      to_host([H4_EVENT, code, params.bytesize].pack("CCC") + params)
    end

    def le_event(subevent, params)
      event(EV_LE_META, [subevent].pack("C") + params)
    end

    def status(opcode, code = 0)
      event(EV_CMD_STATUS, [code, 1, opcode].pack("CCv"))
    end

    def complete(opcode, params)
      event(EV_CMD_COMPLETE, [1, opcode].pack("Cv") + params)
    end

    def wire(address)
      [address.delete(":")].pack("H*").reverse
    end

    def address_at(params, offset)
      params.byteslice(offset, 6).reverse.unpack("C6").map { |b| format("%02X", b) }.join(":")
    end

    # -- advertising

    def advertise(device)
      return if device.left_at
      later(device.next_event) { advertise(device) }
      return if device.linked
      return connect_heard(device) if @connecting == device.address
      return unless @scanning && device.rng.rand < @scan[:duty]
      return if @scan[:policy].odd? && !@accept.include?(device.address)
      rssi = @radio.receive(device) or return
      device.hear(Time.now.to_f) if @hears
      report(device, device.connectable ? ADV_CONNECTABLE : ADV_NOT_CONNECTABLE, device.data, rssi)
      report(device, SCAN_RESPONSE, device.scan_response, rssi) if @scan[:active] && device.scan_response
    end

    def report(device, type, data, rssi)
      if @scan[:filter]
        key  = [device.address, type]
        seen = @seen.delete(key)
        @seen[key] = true
        return if seen
        @seen.shift if @seen.size > @duplicates
      end
      @reports[Time.now.to_i] += 1
      le_event(0x0d, [1, type, 1].pack("CvC") + wire(device.address) +
                     [1, 0, 0xff, 0x7f, rssi, 0, 0].pack("CCCCcvC") + "\x00".b * 6 + [data.bytesize].pack("C") + data)
    end

    # -- commands

    def from_host(packet)
      case packet.getbyte(0)
      when H4_COMMAND
        opcode = packet.byteslice(1, 2).unpack1("v")
        @user.syswrite(packet) unless command(opcode, packet.byteslice(4..) || "".b)
      when H4_ACL
        handle = packet.byteslice(1, 2).unpack1("v") & 0x0fff
        (link = @links[handle]) ? data_from_host(link, packet) : @user.syswrite(packet)
      else
        @user.syswrite(packet)
      end
    end

    # True when the crowd answers the command, false when btvirt is to.
    def command(opcode, params)
      case opcode
      when OP_RESET
        @handles.clear
        forget_host
        return false
      when OP_LE_EXT_SCAN_PARAMS
        interval, window = params.byteslice(4, 4).unpack("vv")
        @scan.update(policy: params.getbyte(1), active: params.getbyte(3) == 1,
                     duty: interval.to_i.zero? ? 1.0 : window / interval.to_f)
        return false
      when OP_LE_EXT_SCAN_ENABLE
        @scanning = params.getbyte(0) == 1
        @scan[:filter] = params.getbyte(1) != 0
        @seen.clear
        return false
      when OP_LE_CLEAR_ACCEPT then @accept.clear
        return false
      when OP_LE_ADD_ACCEPT then @accept << address_at(params, 1)
        return false
      when OP_LE_REMOVE_ACCEPT then @accept.delete(address_at(params, 1))
        return false
      when OP_LE_CREATE_CONN     then le_connect(opcode, address_at(params, 6))
      when OP_LE_EXT_CREATE_CONN then le_connect(opcode, address_at(params, 3))
      when OP_LE_CREATE_CONN_CANCEL
        complete(opcode, [@connecting ? 0 : 0x0c].pack("C"))
        le_connected(UNKNOWN_CONNECTION_ID) if @connecting
        @connecting = nil
      when OP_INQUIRY then inquiry(params.getbyte(3) * 1.28)
      when OP_INQUIRY_CANCEL
        @inquiry = nil
        complete(opcode, "\x00".b)
      when OP_REMOTE_NAME then remote_name(address_at(params, 0))
      when OP_REMOTE_NAME_CANCEL then complete(opcode, "\x00".b + params.byteslice(0, 6))
      when OP_CREATE_CONN then page(address_at(params, 0))
      when OP_CREATE_CONN_CANCEL
        complete(opcode, "\x00".b + params.byteslice(0, 6))
        classic_connected(UNKNOWN_CONNECTION_ID, 0, address_at(params, 0)) if @paging
        @paging = nil
      else
        link = params.bytesize >= 2 && link_command?(opcode) && @links[params.unpack1("v") & 0x0fff]
        return false unless link
        on_link(opcode, link)
      end
      true
    end

    def link_command?(opcode)
      [OP_DISCONNECT, OP_REMOTE_FEATURES, OP_REMOTE_EXT_FEATURES, OP_REMOTE_VERSION, OP_READ_TX_POWER, OP_READ_RSSI,
       OP_LE_CONN_UPDATE, OP_LE_REMOTE_FEATURES, OP_LE_ALL_REMOTE_FEATURES, OP_LE_DATA_LENGTH, OP_LE_SET_PHY,
       0x0411, 0x0413, 0x080d, 0x0c28, 0x0c37, 0x0c7b, 0x0c7c].include?(opcode)
    end

    def on_link(opcode, link)
      handle = [link.handle].pack("v")
      case opcode
      when OP_DISCONNECT
        status(opcode)
        answer(link) { drop(link, ST_LOCAL_HOST_ENDED) }
      when OP_REMOTE_VERSION
        status(opcode)
        answer(link) { event(EV_REMOTE_VERSION, "\x00".b + handle + link.device.version.pack("Cvv")) }
      when OP_LE_REMOTE_FEATURES
        status(opcode)
        answer(link) { le_event(0x04, "\x00".b + handle + "\xff\x59\x00\x00\x00\x00\x00\x00".b) }
      when OP_LE_ALL_REMOTE_FEATURES
        status(opcode)
        answer(link) do
          le_event(0x2b, "\x00".b + handle + "\x00\x00\xff\x59".b + "\x00".b * 246)
        end
      when OP_REMOTE_FEATURES
        status(opcode)
        answer(link) { event(EV_REMOTE_FEATURES, "\x00".b + handle + "\xbf\xfe\xcf\xfe\xdb\xff\x7b\x87".b) }
      when OP_REMOTE_EXT_FEATURES
        status(opcode)
        answer(link) { event(EV_REMOTE_EXT_FEATURES, "\x00".b + handle + "\x01\x01".b + "\x07".b + "\x00".b * 7) }
      when OP_LE_CONN_UPDATE
        status(opcode)
        answer(link) { le_event(0x03, "\x00".b + handle + [24, 0, 500].pack("vvv")) }
      when OP_LE_SET_PHY
        status(opcode)
        answer(link) { le_event(0x0c, "\x00".b + handle + "\x02\x02".b) }
      when OP_LE_DATA_LENGTH then complete(opcode, "\x00".b + handle)
      when OP_READ_RSSI      then complete(opcode, "\x00".b + handle + [link.device.rssi.round].pack("c"))
      when OP_READ_TX_POWER  then complete(opcode, "\x00".b + handle + "\x00".b)
      else status(opcode, ST_UNKNOWN_COMMAND)
      end
    end

    # Run the block when the peer has had a connection event to answer in, if
    # the link is still up.
    def answer(link)
      later(CONNECT_INTERVAL * (1 + @rng.rand)) { yield if @links[link.handle].equal?(link) }
    end

    # -- LE links

    def le_connect(opcode, address)
      return status(opcode, ST_CONNECTION_LIMIT) if @links.count { |_, link| !link.classic } >= MAX_LINKS
      status(opcode)
      @connecting = address
      @devices.find { |device| device.address == address }&.connect!
    end

    # The connect request goes out on an advertisement that was heard, and one
    # in ten is lost, which the host sees as a link that never came up.
    def connect_heard(device)
      return unless device.connectable && @radio.receive(device)
      @connecting = nil
      link = open_link(device, classic: false)
      le_connected(0, link.handle, device)
      le_event(0x14, [link.handle, 1].pack("vC"))
      if @rng.rand < 0.1
        later(CONNECT_INTERVAL * 6) { drop(link, 0x3e) if @links[link.handle].equal?(link) }
      else
        device.link!
        # one in ten walks out of range
        later(0.5 + @rng.rand * 4) { drop(link, ST_CONNECTION_TIMEOUT) if @links[link.handle].equal?(link) } if @rng.rand < 0.1
      end
    end

    def le_connected(code, handle = 0, device = nil)
      le_event(LE_ENHANCED_CONN_COMPLETE, [code, handle, 0, device ? 1 : 0].pack("CvCC") +
                                          (device ? wire(device.address) : "\x00".b * 6) + "\x00".b * 12 +
                                          [24, 0, 500, 0].pack("vvvC"))
    end

    def open_link(device, classic:)
      @next_handle = 0x0800 if (@next_handle += 1) > 0x0eff
      device.linked = true unless classic
      @links[@next_handle] = Link.new(@next_handle, device, 23, classic)
    end

    def drop(link, reason)
      link.device.linked = false unless link.classic
      @links.delete(link.handle)
      event(EV_DISCONN_COMPLETE, [0, link.handle, reason].pack("CvC"))
    end

    def data_from_host(link, packet)
      event(EV_PACKETS_DONE, [1, link.handle, 1].pack("Cvv"))
      size, cid = packet.byteslice(5, 4).unpack("vv")
      request = packet.byteslice(9..)
      return unless cid == ATT_CID && request && request.bytesize == size
      response = att_response(link, request) or return
      answer(link) do
        to_host([H4_ACL, link.handle | 0x2000, response.bytesize + 4, response.bytesize, ATT_CID].pack("Cvvvv") + response)
      end
    end

    def att_response(link, raw)
      database, request = link.device.database, Codec.decode(raw)
      pdu = case request
            when Codec::ExchangeMtuRequest
              link.mtu = [request.mtu, link.device.server_mtu].min.clamp(23, nil)
              Codec::ExchangeMtuResponse.new(mtu: link.device.server_mtu)
            when Codec::ReadByGroupTypeRequest
              if database.reject_secondary? && GattDatabase.same_uuid?(request.uuid, GattDatabase::SECONDARY_SERVICE)
                refuse(raw, GattDatabase::UNSUPPORTED_GROUP_TYPE, request.start_handle)
              else
                database.read_by_group_type(request, link.mtu)
              end
            when Codec::ReadByTypeRequest      then database.read_by_type(request, link.mtu)
            when Codec::FindInformationRequest then database.find_information(request, link.mtu)
            when Codec::ReadRequest            then database.read(request, link.mtu)
            when Codec::ReadBlobRequest        then database.read_blob(request, link.mtu)
            else
              # Only requests are answered: bit 6 is a command, odd opcodes are answers.
              return nil if raw.getbyte(0).odd? || raw.getbyte(0) & 0x40 != 0
              refuse(raw, GattDatabase::REQUEST_NOT_SUPPORTED, 0)
            end
      Codec.encode(pdu)
    end

    def refuse(raw, code, handle)
      Codec::ErrorResponse.new(request_opcode: raw.getbyte(0), handle: handle, error_code: code)
    end

    # -- BR/EDR

    def classic_device(address)
      @devices.find { |device| device.classic && device.classic[:address] == address }
    end

    def inquiry(seconds)
      status(OP_INQUIRY)
      @inquiries += 1
      run = @inquiry = Object.new
      @devices.select(&:classic).each do |device|
        later(@rng.rand * seconds) do
          rssi = @inquiry.equal?(run) && !device.left_at && @radio.receive(device, @rng) or next
          device.hear(Time.now.to_f) unless device.interval
          name = ad(0x09, device.classic[:name])
          event(EV_EXT_INQUIRY, "\x01".b + wire(device.classic[:address]) + "\x01\x00".b +
                                [device.classic[:class]].pack("V").byteslice(0, 3) + "\x00\x00".b + [rssi].pack("c") +
                                name.ljust(240, "\x00".b))
        end
      end
      later(seconds) do
        next unless @inquiry.equal?(run)
        @inquiry = nil
        @inquiries_finished += 1
        event(EV_INQUIRY_COMPLETE, "\x00".b)
      end
    end

    def ad(type, bytes)
      Crowd.ad(type, bytes)
    end

    def remote_name(address)
      status(OP_REMOTE_NAME)
      device = classic_device(address)
      later(device ? 0.2 : PAGE_TIMEOUT) do
        event(EV_REMOTE_NAME, [device ? 0 : ST_PAGE_TIMEOUT].pack("C") + wire(address) +
                              (device ? device.classic[:name] : "").b.ljust(248, "\x00".b))
      end
    end

    def page(address)
      status(OP_CREATE_CONN)
      device = classic_device(address)
      device&.page!
      device = nil if device&.left_at || @rng.rand < PAGE_MISSED
      run = @paging = Object.new
      later(device ? 0.3 : PAGE_TIMEOUT) do
        next unless @paging.equal?(run)
        @paging = nil
        next classic_connected(ST_PAGE_TIMEOUT, 0, address) unless device
        classic_connected(0, open_link(device, classic: true).handle, address)
      end
    end

    def classic_connected(code, handle, address)
      event(EV_CONN_COMPLETE, [code, handle].pack("Cv") + wire(address) + "\x01\x00".b)
    end
  end
end
