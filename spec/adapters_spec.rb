require 'spec_helper'

describe BlueHydra::Adapters do
  let(:zero)   { BlueHydra::Mgmt::NO_ADDRESS }
  let(:first)  { "02:00:00:00:00:01" }
  let(:second) { "02:00:00:00:00:02" }

  before do
    @config = BlueHydra.config.dup
    BlueHydra.config["bt_device"] = "hci1"
    BlueHydra.config["bt_connect_device"] = "hci2"
    described_class.notices = []
    %i[info warn].each { |level| allow(BlueHydra.logger).to receive(level) }
    allow(BlueHydra).to receive(:send_event)
  end

  after do
    BlueHydra.config.replace(@config)
    described_class.notices = []
  end

  def find(addresses)
    described_class.find(read: addresses.method(:[]))
  end

  def settings
    BlueHydra.config.values_at("bt_device", "bt_connect_device")
  end

  describe ".find" do
    it "keeps two adapters that are both there" do
      expect(find("hci1" => first, "hci2" => second)).to eq("bt_device" => first, "bt_connect_device" => second)
      expect(settings).to eq(%w[hci1 hci2])
      expect(described_class.notices).to eq([])
    end

    { "hci2" => "hci1", "hci1" => "hci2" }.each do |missing, present|
      it "gives #{present} both jobs when #{missing} is not there, and keeps saying so" do
        expect(find(present => first)).to eq("bt_device" => first)
        expect(settings).to eq([present, false])
        expect(described_class.notices).to contain_exactly(
          "ONLY ONE ADAPTER IN USE: #{missing} was not found at start, so #{present} listens and connects. " \
          "Plug #{missing} in and restart"
        )
        expect(BlueHydra.logger).to have_received(:warn).once
        expect(BlueHydra).to have_received(:send_event)
          .with('blue_hydra', hash_including(key: 'blue_hydra_one_adapter', severity: 'WARN')).once
      end
    end

    it "leaves both missing to the caller" do
      expect(find({})["bt_device"]).to be_nil
      expect(described_class.notices).to eq([])
    end

    it "refuses one adapter named twice, however it is written" do
      BlueHydra.config["bt_connect_device"] = "hci01"
      expect { find("hci1" => first) }.to raise_error(described_class::ConfigError, /both hci1/)
    end

    it "refuses two adapters with the same address" do
      expect { find("hci1" => first, "hci2" => first) }.to raise_error(described_class::ConfigError, /same address/)
    end

    it "accepts two without an address, which each get their own" do
      expect(find("hci1" => zero, "hci2" => zero).values).to eq([zero, zero])
    end
  end

  describe ".power_on" do
    let(:listener)  { BlueHydra::Adapter.new("bt_device", address: first) }
    let(:connector) { BlueHydra::Adapter.new("bt_connect_device", address: second) }
    let(:order)     { [] }
    let(:success)   { BlueHydra::Mgmt::STATUS_SUCCESS }
    let(:models)    { {} }

    before { allow(described_class).to receive(:usb_id) { |index| @usb&.[](index) } }
    after  { BlueHydra::SignalCompare.reset }

    # +answers+: by adapter name, what Set Powered does.
    def power_on(answers, assigned = {})
      open = lambda do |adapter|
        name = adapter.name
        mgmt = instance_double(BlueHydra::Mgmt, close: nil, assigned_static_address: assigned[name],
                                                read_model: models.fetch(name, { version: 12, manufacturer: 10, settings: 1 }))
        allow(mgmt).to receive(:set_powered).with(true) do
          order << name
          answers[name].is_a?(Integer) ? answers[name] : raise(answers[name])
        end
        mgmt
      end
      described_class.power_on(listener, connector, open: open)
    end

    it "powers the listener on first and uses both" do
      expect(power_on("hci1" => success, "hci2" => success)).to eq([listener, connector])
      expect(order).to eq(%w[hci1 hci2])
      expect(settings).to eq(%w[hci1 hci2])
    end

    it "hands on the address an adapter without one was given" do
      power_on({ "hci1" => success, "hci2" => success }, "hci1" => "C2:00:00:00:00:01", "hci2" => "C2:00:00:00:00:02")
      expect([listener, connector].map(&:static_address)).to eq(%w[C2:00:00:00:00:01 C2:00:00:00:00:02])
    end

    [Timeout::Error, BluezNotReadyError, BlueHydra::Mgmt::STATUS_FAILED].each do |answer|
      it "uses the listener alone when the connector answers #{answer}, and names the hub" do
        used = power_on("hci1" => success, "hci2" => answer)
        expect(used.map(&:name)).to eq(%w[hci1 hci1])
        expect(used.first).to equal(used.last)
        expect(used.first.address).to eq(first)
        expect(settings).to eq(["hci1", false])
        expect(described_class.notices.first).to include("hci2 does not switch on", "another USB port", "hubs")
      end
    end

    it "uses the connector alone when the listener does not switch on" do
      used = power_on("hci1" => Timeout::Error, "hci2" => success)
      expect(used.map { |adapter| [adapter.name, adapter.address] }).to eq([["hci2", second]] * 2)
      expect(settings).to eq(["hci2", false])
    end

    it "names what differs between two models, and goes on with both" do
      @usb = { 1 => "0a12:0001", 2 => "0e8d:e025" }
      models["hci2"] = { version: 13, manufacturer: 10, settings: 1 }
      expect(power_on("hci1" => success, "hci2" => success)).to eq([listener, connector])
      expect(described_class.notices.first)
        .to include("DIFFERENT MODELS: hci1 and hci2 differ in USB model, Bluetooth version.")
      expect(BlueHydra::SignalCompare.rough).to eq(true)
      expect(BlueHydra).to have_received(:send_event)
        .with('blue_hydra', hash_including(key: 'blue_hydra_adapter_models_differ', severity: 'WARN')).once
    end

    it "says nothing about two of one model, or one whose model cannot be read" do
      power_on("hci1" => success, "hci2" => success)
      models["hci2"] = nil
      power_on("hci1" => success, "hci2" => success)
      expect(described_class.notices).to eq([])
      expect(BlueHydra::SignalCompare.rough).to eq(false)
    end

    it "leaves the failure of both to the usual startup errors" do
      expect(power_on("hci1" => Timeout::Error, "hci2" => Timeout::Error)).to eq([listener, connector])
      expect(described_class.notices).to eq([])
    end
  end
end
