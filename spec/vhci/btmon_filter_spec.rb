require "spec_helper"
require "support/vhci"

# Two btmons on the same controller, one with BtmonHandler.monitor_filter on its
# socket. What the handler passes on has to be the same text from both.
describe "the filter on btmon's socket", :vhci do
  handler = Class.new(BlueHydra::BtmonHandler) do
    def enqueue(buffer)
      Thread.current[:printed] << buffer.first
      super
    end
  end

  before do
    Vhci.drop_peer_links
    @mgmt = BlueHydra::Mgmt.new(Vhci.scanner_index)
    @mgmt.set_powered(true)
    @mgmt.ensure_transports_enabled
    @mgmt.remove_all_devices
    allow(BlueHydra::SocketQueue).to receive(:filter).and_wrap_original do |attach, *args|
      attach.call(*args) if Thread.current[:filtered]
    end
    @btmons = [true, false].map do |filtered|
      queue = Queue.new
      thread = Thread.new do
        Thread.current[:printed]  = []
        Thread.current[:filtered] = filtered
        allow(BlueHydra::SocketQueue).to receive(:watch).and_wrap_original do |watch, *args|
          watch.call(*args)
          Thread.current[:ready] = true
        end
        handler.new("btmon --columns 170 -T -i #{Vhci.scanner_device}", queue)
      end
      thread.report_on_exception = false
      [thread, queue]
    end
  end

  after do
    @btmons.each { |thread, _| thread.kill.join }
    @mgmt.stop_discovery
    @mgmt.close
  end

  def time(line)
    line[/\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+/]
  end

  def now
    Time.now.strftime("%F %T.%6N")
  end

  # Frames are counted per btmon, so their numbers differ.
  def between(from, to, messages)
    messages.select { |message| time(message.first)&.between?(from, to) }
            .map { |message| message.map { |line| line.gsub(/#\d+/, "#N").gsub(/ +/, " ") } }.uniq
  end

  it "changes nothing about the messages we use, and keeps the others from btmon" do
    @mgmt.start_discovery
    expect(Vhci.wait_until(10) { @btmons.all? { |thread, _| thread[:ready] } }).to be_truthy
    from = now
    BlueHydra::LeConnect.new(Vhci.scanner_index, connect_timeout: 5, link_hold: 0.5)
                        .connect_batch({ Vhci.peer("le-gatt")["address"] => BlueHydra::Mgmt::LE_PUBLIC }, Time.now + 7)
    BlueHydra::L2Ping.new(Vhci.scanner_index, connect_timeout: 6).reach?(Vhci.peer("classic-phone")["address"])
    @mgmt.start_discovery
    sleep 12 # an LE scan and an inquiry
    to = now
    sleep 1

    with, without = @btmons.map { |_, queue| between(from, to, Array.new(queue.size) { queue.pop }) }
    expect(with).to eq(without)
    %w[Advertising Inquiry\ Result BR/EDR\ Address LE.*Connection\ Complete Disconnect].each do |kind|
      expect(with.flatten.grep(/#{kind}/)).not_to be_empty, "no #{kind}"
    end

    unused = /ACL|Number of Completed Packets|@ MGMT Command:|Discovering/
    with, without = @btmons.map { |thread, _| thread[:printed].select { |line| time(line)&.between?(from, to) } }
    expect(without.grep(unused).size).to be > 10
    expect(with.grep(unused)).to be_empty
    expect(with.size).to be < without.size
  end
end
