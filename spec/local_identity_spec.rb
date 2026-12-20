require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'blue_hydra/local_identity'

describe BlueHydra::LocalIdentity do
  let(:root)   { Dir.mktmpdir("bh-debugfs") }
  let(:static) { BlueHydra::Mgmt::SETTING_STATIC_ADDRESS }
  let(:public_address) { "00:AA:01:00:00:00" }

  after { FileUtils.remove_entry(root) }

  def write_identity(index, line)
    FileUtils.mkdir_p(File.join(root, "hci#{index}"))
    File.write(File.join(root, "hci#{index}", "identity"), line)
  end

  def resolve(**overrides)
    described_class.resolve(public_address: public_address, current_settings: 0, index: 0,
                            debugfs_root: root, **overrides)
  end

  describe ".resolve" do
    it "uses the public address as LE public when no static address is configured" do
      identity = resolve(current_settings: 0x0001)

      expect(identity.to_pair).to eq([public_address, BlueHydra::Mgmt::LE_PUBLIC])
      expect(identity.source).to eq(:public)
    end

    it "uses the public address when the settings are unknown" do
      expect(resolve(current_settings: nil).to_pair).to eq([public_address, BlueHydra::Mgmt::LE_PUBLIC])
    end

    # Measured on an MT7925 with force_static_address: a bind to the public
    # address matched no controller, 16 direct and 21 bearer connects failed
    # with EHOSTUNREACH. The identity is the static random address.
    it "reads the identity from debugfs when a static address is configured, as LE random for type 1" do
      write_identity(0, "C0:AA:BB:CC:DD:EE (type 1) 00112233445566778899aabbccddeeff 00:00:00:00:00:00\n")

      identity = resolve(current_settings: static | 0x0001)

      expect(identity.to_pair).to eq(["C0:AA:BB:CC:DD:EE", BlueHydra::Mgmt::LE_RANDOM])
      expect(identity.source).to eq(:debugfs)
    end

    it "reads a public identity from debugfs as LE public for type 0" do
      write_identity(0, "00:AA:01:00:00:00 (type 0) 00112233445566778899aabbccddeeff 00:00:00:00:00:00\n")

      expect(resolve(current_settings: static).to_pair).to eq(["00:AA:01:00:00:00", BlueHydra::Mgmt::LE_PUBLIC])
    end

    it "upcases the address" do
      write_identity(0, "c0:aa:bb:cc:dd:ee (type 1) 00 00:00:00:00:00:00\n")

      expect(resolve(current_settings: static).address).to eq("C0:AA:BB:CC:DD:EE")
    end

    it "reads the file of the controller's own index" do
      write_identity(0, "C0:00:00:00:00:00 (type 1) 00 00:00:00:00:00:00\n")
      write_identity(3, "C0:33:33:33:33:33 (type 1) 00 00:00:00:00:00:00\n")

      expect(resolve(current_settings: static, index: 3).address).to eq("C0:33:33:33:33:33")
    end

    [nil, "00:00:00:00:00:00"].each do |missing|
      it "falls through to debugfs when the public address is #{missing.inspect}" do
        write_identity(0, "C0:AA:BB:CC:DD:EE (type 1) 00 00:00:00:00:00:00\n")

        identity = resolve(public_address: missing, current_settings: 0)

        expect(identity.to_pair).to eq(["C0:AA:BB:CC:DD:EE", BlueHydra::Mgmt::LE_RANDOM])
        expect(identity.source).to eq(:debugfs)
      end

      it "is unknown when the public address is #{missing.inspect} and debugfs has nothing" do
        identity = resolve(public_address: missing, current_settings: nil)

        expect(identity.to_pair).to be_nil
        expect(identity.source).to eq(:unknown)
      end
    end

    it "is unknown, with the reason, when the debugfs file cannot be read and there is no probe" do
      identity = resolve(current_settings: static)

      expect(identity.to_pair).to be_nil
      expect(identity.source).to eq(:unknown)
      expect(identity.detail).to include("hci0/identity")
    end

    it "is unknown when the debugfs file cannot be parsed" do
      write_identity(0, "garbage\n")

      identity = resolve(current_settings: static)

      expect(identity.to_pair).to be_nil
      expect(identity.detail).to include("no address and type found")
    end

    it "does not put the IRK or any file content in the reason" do
      write_identity(0, "not an address 00112233445566778899aabbccddeeff\n")

      expect(resolve(current_settings: static).detail).not_to include("00112233445566778899aabbccddeeff")
    end

    it "is unknown for an address type it does not know" do
      write_identity(0, "C0:AA:BB:CC:DD:EE (type 7) 00 00:00:00:00:00:00\n")

      identity = resolve(current_settings: static)

      expect(identity.to_pair).to be_nil
      expect(identity.detail).to include("unknown address type 7")
    end

    it "takes the probe's answer when a static identity is not in debugfs" do
      identity = resolve(current_settings: static, probe: -> { ["C0:11:22:33:44:55", BlueHydra::Mgmt::LE_RANDOM] })

      expect(identity.to_pair).to eq(["C0:11:22:33:44:55", BlueHydra::Mgmt::LE_RANDOM])
      expect(identity.source).to eq(:probe)
    end

    it "is unknown when the probe finds no controller either" do
      identity = resolve(current_settings: static, probe: -> {})

      expect(identity.to_pair).to be_nil
      expect(identity.detail).to include("hci0/identity").and include("the probe connect found no controller")
    end

    it "takes the static address Mgmt assigned when there is no public address, before debugfs or the probe" do
      probe = -> { raise "probe called" }
      write_identity(0, "C0:AA:BB:CC:DD:EE (type 1) 00 00:00:00:00:00:00\n")

      identity = resolve(public_address: "00:00:00:00:00:00", current_settings: static, probe: probe,
                         assigned: "C0:FF:EE:00:00:01")

      expect(identity.to_pair).to eq(["C0:FF:EE:00:00:01", BlueHydra::Mgmt::LE_RANDOM])
      expect(identity.source).to eq(:assigned)
    end

    it "ignores an assigned address when the controller has a public address" do
      expect(resolve(current_settings: 0, assigned: "C0:FF:EE:00:00:01").source).to eq(:public)
    end

    # A controller with no public address and no static address yet: its
    # identity file reads all zeros, which is no address to bind to.
    it "does not take an all-zero debugfs identity, and goes on to the probe" do
      write_identity(0, "00:00:00:00:00:00 (type 1) 00 00:00:00:00:00:00\n")

      identity = resolve(public_address: "00:00:00:00:00:00", current_settings: static,
                         probe: -> { ["C0:11:22:33:44:55", BlueHydra::Mgmt::LE_RANDOM] })
      expect(identity.source).to eq(:probe)

      identity = resolve(public_address: "00:00:00:00:00:00", current_settings: static)
      expect(identity.to_pair).to be_nil
      expect(identity.detail).to include("no identity address")
    end

    it "asks the probe only when neither the public address nor debugfs answers" do
      probe = -> { raise "probe called" }
      write_identity(0, "C0:AA:BB:CC:DD:EE (type 1) 00 00:00:00:00:00:00\n")

      expect(resolve(current_settings: 0, probe: probe).source).to eq(:public)
      expect(resolve(current_settings: static, probe: probe).source).to eq(:debugfs)
    end
  end

  # The kernel puts the controller's identity in the socket's source at
  # connect (l2cap_chan_connect, from hci_conn_add's hci_copy_identity_address).
  describe ".probe" do
    def sockaddr(address, type)
      [BlueHydra::LocalIdentity::AF_BLUETOOTH, 0, BlueHydra::Mgmt.pack_address(address), 0, type].pack("S!S!a6S!C")
    end

    def fake_socket(connect_error: IO::EINPROGRESSWaitWritable, source: nil)
      sock = double("socket", close: nil)
      allow(sock).to receive(:connect_nonblock) { raise connect_error, "connect" }
      allow(sock).to receive(:getsockname).and_return(source)
      sock
    end

    it "reads the identity the kernel gave the probe socket, connecting unbound and closing it" do
      sock = fake_socket(source: sockaddr("C0:11:22:33:44:55", BlueHydra::Mgmt::LE_RANDOM))

      expect(described_class.probe(socket_factory: -> { sock })).to eq(["C0:11:22:33:44:55", BlueHydra::Mgmt::LE_RANDOM])
      expect(sock).to have_received(:connect_nonblock)
        .with(sockaddr(BlueHydra::LocalIdentity::PROBE_TARGET, BlueHydra::Mgmt::LE_RANDOM))
      expect(sock).not_to receive(:bind)
      expect(sock).to have_received(:close)
    end

    it "is nil when no controller takes the connect" do
      sock = fake_socket(connect_error: Errno::EHOSTUNREACH)

      expect(described_class.probe(socket_factory: -> { sock })).to be_nil
      expect(sock).to have_received(:close)
    end

    it "is nil when the socket has no source address" do
      sock = fake_socket(source: sockaddr("00:00:00:00:00:00", BlueHydra::Mgmt::LE_PUBLIC))

      expect(described_class.probe(socket_factory: -> { sock })).to be_nil
    end
  end
end
