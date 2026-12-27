require 'spec_helper'
require 'timeout'

describe BlueHydra::Mgmt do
  describe "packet framing (pure helpers)" do
    it "encodes a packet as a 6 byte little-endian header plus params" do
      params = [0x07].pack("C")
      packet = BlueHydra::Mgmt.encode_packet(BlueHydra::Mgmt::CMD_START_DISCOVERY, 0, params)

      # opcode 0x0023, index 0x0000, param length 0x0001, then the param byte
      expect(packet.bytes).to eq([0x23, 0x00, 0x00, 0x00, 0x01, 0x00, 0x07])
    end

    it "round-trips through decode_packet" do
      params = [0x01].pack("C")
      packet = BlueHydra::Mgmt.encode_packet(BlueHydra::Mgmt::CMD_STOP_DISCOVERY, 2, params)
      opcode, index, decoded = BlueHydra::Mgmt.decode_packet(packet)

      expect(opcode).to eq(BlueHydra::Mgmt::CMD_STOP_DISCOVERY)
      expect(index).to eq(2)
      expect(decoded.b).to eq(params.b)
    end

    it "extracts [command_opcode, status] from command result params" do
      params  = [BlueHydra::Mgmt::CMD_START_DISCOVERY, BlueHydra::Mgmt::STATUS_SUCCESS].pack("S<C")
      command, status = BlueHydra::Mgmt.command_result(params)

      expect(command).to eq(BlueHydra::Mgmt::CMD_START_DISCOVERY)
      expect(status).to eq(BlueHydra::Mgmt::STATUS_SUCCESS)
    end

    it "parses a little-endian BD_ADDR into an uppercase MAC" do
      le = [0xFF, 0xEE, 0xDD, 0xCC, 0xBB, 0xAA].pack("C*")
      expect(BlueHydra::Mgmt.parse_address(le)).to eq("AA:BB:CC:DD:EE:FF")
    end

    it "returns nil for a wrong-size address" do
      expect(BlueHydra::Mgmt.parse_address("\x01\x02")).to be_nil
      expect(BlueHydra::Mgmt.parse_address(nil)).to be_nil
    end

    it "packs a MAC into little-endian and round-trips with parse_address" do
      packed = BlueHydra::Mgmt.pack_address("AA:BB:CC:DD:EE:FF")
      expect(packed.bytes).to eq([0xFF, 0xEE, 0xDD, 0xCC, 0xBB, 0xAA])
      expect(BlueHydra::Mgmt.parse_address(packed)).to eq("AA:BB:CC:DD:EE:FF")
    end
  end

  # These exercise the real command path: the Mgmt reader thread reads replies
  # off the socket and hands them back to the (blocking) command caller. We
  # simulate the kernel end with a small responder thread that reads each issued
  # command and replies with a Command Complete for that command's opcode.
  describe "commands over an injected socket (async reader thread)" do
    let(:pair)   { Socket.pair(:UNIX, :SOCK_DGRAM, 0) }
    let(:ours)   { pair[0] }
    let(:kernel) { pair[1] }
    let(:mgmt)   { BlueHydra::Mgmt.new(0, socket: ours) }

    after do
      mgmt.close rescue nil
      @kernel_thread&.kill
    end

    # Reply to +replies.size+ commands read from the +k+ end. Each reply is a
    # hash {status:, extra: ""}. Records received commands in @received.
    def serve_on(k, *replies)
      @received = []
      @kernel_thread = Thread.new do
        replies.each do |reply|
          packet = k.recv(4096)
          opcode, _index, params = BlueHydra::Mgmt.decode_packet(packet)
          @received << { opcode: opcode, params: params }
          body = [opcode, reply.fetch(:status)].pack("S<C") + (reply[:extra] || "").b
          k.send(BlueHydra::Mgmt.encode_packet(BlueHydra::Mgmt::EV_CMD_COMPLETE, 0, body), 0)
        end
      end
    end

    def serve(*replies)
      serve_on(kernel, *replies)
    end

    it "start_discovery sends the start opcode and returns the reply status" do
      serve(status: BlueHydra::Mgmt::STATUS_SUCCESS)

      expect(mgmt.start_discovery).to eq(BlueHydra::Mgmt::STATUS_SUCCESS)

      @kernel_thread.join(2)
      expect(@received.first[:opcode]).to eq(BlueHydra::Mgmt::CMD_START_DISCOVERY)
      expect(@received.first[:params].bytes).to eq([BlueHydra::Mgmt::ADDR_TYPE_ALL])
    end

    it "stop_discovery returns the reply status" do
      serve(status: BlueHydra::Mgmt::STATUS_SUCCESS)
      expect(mgmt.stop_discovery).to eq(BlueHydra::Mgmt::STATUS_SUCCESS)
    end

    it "set_powered returns the reply status" do
      serve(status: BlueHydra::Mgmt::STATUS_SUCCESS)
      expect(mgmt.set_powered(true)).to eq(BlueHydra::Mgmt::STATUS_SUCCESS)
    end

    # hci_dev_open_sync (net/bluetooth/hci_sync.c) refuses to power on a
    # controller with neither a public nor a static address: EADDRNOTAVAIL,
    # which mgmt_errno_status reports as FAILED.
    describe "set_powered on a controller with no address" do
      let(:mgmt)    { BlueHydra::Mgmt.new(0, socket: ours, address: BlueHydra::Mgmt::NO_ADDRESS) }
      let(:failed)  { { status: BlueHydra::Mgmt::STATUS_FAILED } }
      let(:success) { { status: BlueHydra::Mgmt::STATUS_SUCCESS } }

      before do
        allow(BlueHydra.logger).to receive(:info)
        allow(BlueHydra.logger).to receive(:warn)
      end

      def sent
        @kernel_thread.join(2)
        @received.map { |r| [r[:opcode], r[:params]] }
      end

      def static_from(params)
        BlueHydra::Mgmt.parse_address(params)
      end

      it "sets a static random address and powers on again" do
        serve(failed, success, success)

        expect(mgmt.set_powered(true)).to eq(BlueHydra::Mgmt::STATUS_SUCCESS)

        opcodes = sent.map(&:first)
        expect(opcodes).to eq([BlueHydra::Mgmt::CMD_SET_POWERED, BlueHydra::Mgmt::CMD_SET_STATIC_ADDRESS,
                               BlueHydra::Mgmt::CMD_SET_POWERED])
        address = static_from(sent[1][1])
        expect(address.split(":").first.to_i(16) & 0xC0).to eq(0xC0)
        expect(mgmt.assigned_static_address).to eq(address)
        expect(BlueHydra.logger).to have_received(:info)
          .with("mgmt: hci0 has no public or static address; set static random address #{address}")
      end

      it "sets the same address again on the controller that comes back" do
        serve(failed, success, success, failed, success, success)

        2.times { mgmt.set_powered(true) }

        statics = sent.select { |op, _| op == BlueHydra::Mgmt::CMD_SET_STATIC_ADDRESS }.map { |_, params| params }
        expect(statics.size).to eq(2)
        expect(statics.uniq.size).to eq(1)
      end

      it "sets nothing when the power-on succeeds" do
        serve(success)

        expect(mgmt.set_powered(true)).to eq(BlueHydra::Mgmt::STATUS_SUCCESS)
        expect(sent.map(&:first)).to eq([BlueHydra::Mgmt::CMD_SET_POWERED])
        expect(mgmt.assigned_static_address).to be_nil
      end

      it "sets nothing on a controller with an address, whose failed power-on is its own" do
        addressed = BlueHydra::Mgmt.new(0, socket: ours, address: "AA:BB:CC:DD:EE:FF")
        serve(failed)

        expect(addressed.set_powered(true)).to eq(BlueHydra::Mgmt::STATUS_FAILED)
        expect(sent.map(&:first)).to eq([BlueHydra::Mgmt::CMD_SET_POWERED])
      ensure
        addressed&.close
      end

      it "reports the failure, with no address assigned, when the kernel refuses the static address" do
        serve(failed, { status: BlueHydra::Mgmt::STATUS_REJECTED })

        expect(mgmt.set_powered(true)).to eq(BlueHydra::Mgmt::STATUS_FAILED)
        expect(mgmt.assigned_static_address).to be_nil
        expect(BlueHydra.logger).to have_received(:warn)
          .with("mgmt: hci0 has no address and setting a static one failed (status 0x0b (REJECTED))")
      end

      it "assigns an address set during a restore to the generation the restore starts, and to no other" do
        serve(failed, success, success)
        mgmt.instance_variable_set(:@presence, :absent)

        mgmt.set_powered(true)
        expect(mgmt.assigned_static_address).to be_nil

        mgmt.instance_variable_set(:@controller_generation, 1)
        expect(mgmt.assigned_static_address).not_to be_nil

        mgmt.instance_variable_set(:@controller_generation, 2)
        expect(mgmt.assigned_static_address).to be_nil
      end
    end

    # Powering off drops every Link, so set_powered(false) empties the link-up
    # set link_up? answers from (see the link-up tracking block below for how
    # the reader thread fills it). It does so in an ensure: a stale entry would
    # let a Walk connect its ATT bearer with no Link up, which asks the kernel to
    # create a new connection, so a refused or failed power-off must clear too.
    describe "set_powered and the link-up set" do
      # Seed the set the way the reader thread does: a Device Connected event
      # (6 byte LE address + address_type + flags) through dispatch_event.
      def link_up(mac)
        params = BlueHydra::Mgmt.pack_address(mac) + "\x01".b + ("\x00" * 8).b
        mgmt.send(:dispatch_event, BlueHydra::Mgmt::EV_DEVICE_CONNECTED, params, 0)
      end

      it "set_powered(false) clears every link-up entry" do
        link_up("AA:BB:CC:DD:EE:FF")
        link_up("11:22:33:44:55:66")
        serve(status: BlueHydra::Mgmt::STATUS_SUCCESS)

        expect(mgmt.set_powered(false)).to eq(BlueHydra::Mgmt::STATUS_SUCCESS)
        expect(mgmt.link_up?("AA:BB:CC:DD:EE:FF")).to be_nil
        expect(mgmt.link_up?("11:22:33:44:55:66")).to be_nil
        expect(mgmt.instance_variable_get(:@link_up)).to be_empty

        @kernel_thread.join(2)
        expect(@received.first[:opcode]).to eq(BlueHydra::Mgmt::CMD_SET_POWERED)
        expect(@received.first[:params].bytes).to eq([0x00])
      end

      it "set_powered(false) clears the set even when the kernel refuses the power-off" do
        link_up("AA:BB:CC:DD:EE:FF")
        # REJECTED is the kernel's catch-all refusal and not a not-ready status,
        # so it comes back as a plain unsuccessful result
        serve(status: BlueHydra::Mgmt::STATUS_REJECTED)

        expect(mgmt.set_powered(false)).to eq(BlueHydra::Mgmt::STATUS_REJECTED)
        expect(mgmt.link_up?("AA:BB:CC:DD:EE:FF")).to be_nil
      end

      it "set_powered(false) clears the set even when the command raises" do
        link_up("AA:BB:CC:DD:EE:FF")
        allow(mgmt).to receive(:open_socket).and_return(ours)
        allow(mgmt).to receive(:send_command).and_raise(IOError.new("closed stream"))
        allow(BlueHydra).to receive(:send_event)

        expect { mgmt.set_powered(false) }.to raise_error(MgmtSocketError)
        expect(mgmt.link_up?("AA:BB:CC:DD:EE:FF")).to be_nil
      end

      it "set_powered(true) leaves the link-up set alone" do
        link_up("AA:BB:CC:DD:EE:FF")
        connected_at = mgmt.link_up?("AA:BB:CC:DD:EE:FF")
        serve(status: BlueHydra::Mgmt::STATUS_SUCCESS)

        expect(mgmt.set_powered(true)).to eq(BlueHydra::Mgmt::STATUS_SUCCESS)
        expect(mgmt.link_up?("AA:BB:CC:DD:EE:FF")).to eq(connected_at)
      end
    end

    it "add_device sends Add Device with packed address, type and auto-connect action" do
      serve(status: BlueHydra::Mgmt::STATUS_SUCCESS)

      expect(mgmt.add_device("AA:BB:CC:DD:EE:FF", BlueHydra::Mgmt::LE_RANDOM))
        .to eq(BlueHydra::Mgmt::STATUS_SUCCESS)

      @kernel_thread.join(2)
      expect(@received.first[:opcode]).to eq(BlueHydra::Mgmt::CMD_ADD_DEVICE)
      expect(@received.first[:params][0, 6]).to eq(BlueHydra::Mgmt.pack_address("AA:BB:CC:DD:EE:FF"))
      expect(@received.first[:params].bytes[6, 2])
        .to eq([BlueHydra::Mgmt::LE_RANDOM, BlueHydra::Mgmt::ACTION_AUTO_CONNECT])
    end

    it "remove_device sends Remove Device with packed address and type" do
      serve(status: BlueHydra::Mgmt::STATUS_SUCCESS)

      expect(mgmt.remove_device("AA:BB:CC:DD:EE:FF", BlueHydra::Mgmt::LE_PUBLIC))
        .to eq(BlueHydra::Mgmt::STATUS_SUCCESS)

      @kernel_thread.join(2)
      expect(@received.first[:opcode]).to eq(BlueHydra::Mgmt::CMD_REMOVE_DEVICE)
      expect(@received.first[:params].bytes[6]).to eq(BlueHydra::Mgmt::LE_PUBLIC)
    end

    it "remove_all_devices sends Remove Device for BDADDR_ANY, type BR/EDR" do
      serve(status: BlueHydra::Mgmt::STATUS_SUCCESS)

      expect(mgmt.remove_all_devices).to eq(BlueHydra::Mgmt::STATUS_SUCCESS)

      @kernel_thread.join(2)
      expect(@received.first[:opcode]).to eq(BlueHydra::Mgmt::CMD_REMOVE_DEVICE)
      expect(@received.first[:params].bytes).to eq([0, 0, 0, 0, 0, 0, BlueHydra::Mgmt::ADDR_TYPE_BREDR])
    end

    it "set_bondable sends Set Bondable with the flag byte" do
      serve(status: BlueHydra::Mgmt::STATUS_SUCCESS)
      expect(mgmt.set_bondable(false)).to eq(BlueHydra::Mgmt::STATUS_SUCCESS)
      @kernel_thread.join(2)
      expect(@received.first[:opcode]).to eq(BlueHydra::Mgmt::CMD_SET_BONDABLE)
      expect(@received.first[:params].bytes).to eq([0x00])
    end

    it "set_io_capability sends Set IO Capability with NoInputNoOutput" do
      serve(status: BlueHydra::Mgmt::STATUS_SUCCESS)
      expect(mgmt.set_io_capability).to eq(BlueHydra::Mgmt::STATUS_SUCCESS)
      @kernel_thread.join(2)
      expect(@received.first[:opcode]).to eq(BlueHydra::Mgmt::CMD_SET_IO_CAPABILITY)
      expect(@received.first[:params].bytes).to eq([BlueHydra::Mgmt::IO_CAP_NO_INPUT_NO_OUTPUT])
    end

    it "read_address returns the adapter MAC on success" do
      info = [0xFF, 0xEE, 0xDD, 0xCC, 0xBB, 0xAA].pack("C*") + ("\x00" * 20)
      serve(status: BlueHydra::Mgmt::STATUS_SUCCESS, extra: info)

      expect(mgmt.read_address).to eq("AA:BB:CC:DD:EE:FF")
    end

    it "read_address returns nil when the controller info read is unsuccessful" do
      # STATUS_BUSY is not a not-ready status, so it comes back as a plain
      # unsuccessful result rather than triggering recovery
      serve(status: BlueHydra::Mgmt::STATUS_BUSY, extra: "\x00" * 6)
      expect(mgmt.read_address).to be_nil
    end

    # Set Powered's reply carries the controller's settings after the status.
    # Those of the reply that ended a 14 h run, where discovery was refused
    # with NOT_POWERED 0.5 ms later.
    def settings(powered)
      [0x01fc0280 | (powered ? BlueHydra::Mgmt::SETTING_POWERED : 0)].pack("V")
    end

    let(:success)     { BlueHydra::Mgmt::STATUS_SUCCESS }
    let(:not_powered) { BlueHydra::Mgmt::STATUS_NOT_POWERED }
    let(:turned_on)   { { status: success, extra: settings(true) } }
    let(:ignored)     { { status: success, extra: settings(false) } }
    let(:set_powered) { BlueHydra::Mgmt::CMD_SET_POWERED }
    let(:start)       { BlueHydra::Mgmt::CMD_START_DISCOVERY }

    def sent_opcodes
      @kernel_thread.join(2)
      @received.map { |r| r[:opcode] }
    end

    describe "a power on answered with SUCCESS" do
      before { allow(BlueHydra::Command).to receive(:execute3).and_return({ exit_code: 0 }) }

      it "is sent once when the settings say the radio is on" do
        serve(turned_on)

        expect(mgmt.set_powered(true)).to eq(success)
        expect(mgmt.power_on_ignored_count).to eq(0)
      end

      it "is sent again until the settings say so" do
        serve(ignored, ignored, turned_on)

        expect(mgmt.set_powered(true)).to eq(success)
        expect(sent_opcodes).to eq([set_powered] * 3)
        expect(@received.map { |r| r[:params].bytes }).to eq([[1]] * 3)
        expect(mgmt.power_on_ignored_count).to eq(2)
      end

      it "is reported as NOT_POWERED when the radio never comes on" do
        serve(*[ignored] * BlueHydra::Mgmt::POWER_ON_ATTEMPTS)

        expect(mgmt.set_powered(true)).to eq(not_powered)
        expect(sent_opcodes.size).to eq(BlueHydra::Mgmt::POWER_ON_ATTEMPTS)
      end

      it "is not checked for a power off, whose settings never have the bit" do
        serve(ignored)

        expect(mgmt.set_powered(false)).to eq(success)
        expect(sent_opcodes).to eq([set_powered])
      end

      it "lets the cycle that ended that run go on to discovery" do
        serve(ignored, ignored, turned_on, { status: success })
        runner = BlueHydra::Runner.new
        runner.mgmt = mgmt

        runner.hci_reset
        expect(mgmt.start_discovery).to eq(success)
        expect(@received.map { |r| [r[:opcode], r[:params].bytes.first] })
          .to eq([[set_powered, 0], [set_powered, 1], [set_powered, 1], [start, 7]])
        expect(BlueHydra::Command).not_to have_received(:execute3)
      end
    end

    describe "a reply that takes longer than DEFAULT_TIMEOUT" do
      before do
        stub_const("BlueHydra::Mgmt::DEFAULT_TIMEOUT", 0.1)
        stub_const("BlueHydra::Mgmt::POWER_TIMEOUT", 2)
      end

      def serve_late(reply)
        kernel
        @kernel_thread = Thread.new do
          opcode, = BlueHydra::Mgmt.decode_packet(kernel.recv(4096))
          sleep 0.3
          body = [opcode, reply.fetch(:status)].pack("S<C") + (reply[:extra] || "").b
          kernel.send(BlueHydra::Mgmt.encode_packet(BlueHydra::Mgmt::EV_CMD_COMPLETE, 0, body), 0)
        end
      end

      it "is waited for after a power off" do
        serve_late(ignored)
        expect(mgmt.set_powered(false)).to eq(success)
      end

      it "is given up on after any other command" do
        serve_late(status: success)
        expect { mgmt.stop_discovery }.to raise_error(Timeout::Error, /0x0024/)
      end

      # Behind several LE connects the reply took up to 18.5 s on an MT7925.
      it "leaves a Start Discovery to the kernel, as already starting" do
        allow(BlueHydra.logger).to receive(:info)
        serve_late(status: success)
        expect(mgmt.start_discovery).to eq(BlueHydra::Mgmt::STATUS_BUSY)
        expect(BlueHydra.logger).to have_received(:info).with(/0x0023, discovery starts/)
        expect(mgmt.instance_variable_get(:@discovery_starting)).to be(false)
        expect(mgmt.send(:rearm_discovery?)).to be_truthy
      end

      it "is given up on after a power off once shutdown has started" do
        mgmt.stopping!
        serve_late(ignored)
        expect { mgmt.set_powered(false) }.to raise_error(Timeout::Error, /0x0005/)
      end
    end

    describe "a command the controller is not ready for" do
      let(:rfkilled) { BlueHydra::Mgmt::STATUS_RFKILLED }

      before { allow(BlueHydra::Command).to receive(:execute3).and_return({ exit_code: 0 }) }

      it "is sent again once the radio has been powered on, with no rfkill" do
        serve({ status: not_powered }, turned_on, { status: success })

        expect(mgmt.start_discovery).to eq(success)
        expect(sent_opcodes).to eq([start, set_powered, start])
        expect(BlueHydra::Command).not_to have_received(:execute3)
      end

      it "gets past a power on the kernel ignores" do
        serve({ status: not_powered }, ignored, turned_on, { status: success })

        expect(mgmt.start_discovery).to eq(success)
        expect(sent_opcodes).to eq([start, set_powered, set_powered, start])
      end

      it "is sent again after rfkill and a power on when the radio is blocked" do
        serve({ status: not_powered }, { status: rfkilled }, turned_on, { status: success })

        expect(mgmt.start_discovery).to eq(success)
        expect(sent_opcodes).to eq([start, set_powered, set_powered, start])
        expect(BlueHydra::Command).to have_received(:execute3).once
      end

      it "needs no second power on when it is itself the power on" do
        serve({ status: rfkilled }, turned_on)

        expect(mgmt.set_powered(true)).to eq(success)
        expect(sent_opcodes).to eq([set_powered, set_powered])
        expect(BlueHydra::Command).to have_received(:execute3).once
      end

      it "raises BluezNotReadyError when rfkill fails" do
        allow(BlueHydra::Command).to receive(:execute3)
          .and_return({ stdout: "Unable to automagically fix", exit_code: 0 })
        serve({ status: not_powered }, { status: rfkilled })

        expect { mgmt.start_discovery }.to raise_error(BluezNotReadyError)
        expect(sent_opcodes).to eq([start, set_powered])
      end

      it "raises BluezNotReadyError when the radio does not come back on after rfkill" do
        serve({ status: not_powered }, { status: rfkilled }, { status: rfkilled })

        expect { mgmt.start_discovery }.to raise_error(BluezNotReadyError)
        expect(sent_opcodes).to eq([start, set_powered, set_powered])
      end

      it "raises BluezNotReadyError when it is still refused with the radio on" do
        serve({ status: not_powered }, turned_on, { status: not_powered })

        expect { mgmt.start_discovery }.to raise_error(BluezNotReadyError)
      end
    end

    it "reopens the control socket if it is found closed before a command" do
      new_ours, new_kernel = Socket.pair(:UNIX, :SOCK_DGRAM, 0)
      allow(mgmt).to receive(:open_socket).and_return(new_ours)
      ours.close # simulate the socket having closed unexpectedly
      serve_on(new_kernel, status: BlueHydra::Mgmt::STATUS_SUCCESS)

      expect(mgmt.start_discovery).to eq(BlueHydra::Mgmt::STATUS_SUCCESS)
      expect(mgmt).to have_received(:open_socket)
    end

    it "emits one event and raises MgmtSocketError if the socket error persists" do
      allow(mgmt).to receive(:open_socket).and_return(ours)
      allow(mgmt).to receive(:send_command).and_raise(IOError.new("closed stream"))
      expect(BlueHydra).to receive(:send_event).once.with(
        'blue_hydra', hash_including(key: 'blue_hydra_mgmt_socket_error', severity: 'ERROR')
      )

      expect { mgmt.stop_discovery }.to raise_error(MgmtSocketError)
    end

    it "ignores unrelated events while waiting for the matching completion" do
      @kernel_thread = Thread.new do
        opcode, _i, _p = BlueHydra::Mgmt.decode_packet(kernel.recv(4096))
        # an unrelated event (Device Found-ish)
        kernel.send(BlueHydra::Mgmt.encode_packet(0x0012, 0, "\x00\x01\x02".b), 0)
        # a Command Status for a DIFFERENT opcode
        other = [BlueHydra::Mgmt::CMD_STOP_DISCOVERY, BlueHydra::Mgmt::STATUS_SUCCESS].pack("S<C")
        kernel.send(BlueHydra::Mgmt.encode_packet(BlueHydra::Mgmt::EV_CMD_STATUS, 0, other), 0)
        # then the real completion for the command we actually issued
        body = [opcode, BlueHydra::Mgmt::STATUS_SUCCESS].pack("S<C")
        kernel.send(BlueHydra::Mgmt.encode_packet(BlueHydra::Mgmt::EV_CMD_COMPLETE, 0, body), 0)
      end

      expect(mgmt.start_discovery).to eq(BlueHydra::Mgmt::STATUS_SUCCESS)
    end

    it "re-issues start discovery when the kernel reports discovery stopped" do
      serve(status: BlueHydra::Mgmt::STATUS_SUCCESS)
      expect(mgmt.start_discovery).to eq(BlueHydra::Mgmt::STATUS_SUCCESS)
      @kernel_thread.join(2)

      # kernel signals discovery wound down (Discovering, state = off)
      off = [BlueHydra::Mgmt::ADDR_TYPE_ALL, 0].pack("CC")
      kernel.send(BlueHydra::Mgmt.encode_packet(BlueHydra::Mgmt::EV_DISCOVERING, 0, off), 0)

      # the reader thread should re-send Start Discovery to keep scanning alive
      packet = nil
      Timeout.timeout(3) { packet = kernel.recv(4096) }
      opcode, _index, _params = BlueHydra::Mgmt.decode_packet(packet)
      expect(opcode).to eq(BlueHydra::Mgmt::CMD_START_DISCOVERY)
    end

    it "does NOT re-issue discovery after stop_discovery" do
      serve({ status: BlueHydra::Mgmt::STATUS_SUCCESS },
            { status: BlueHydra::Mgmt::STATUS_SUCCESS })
      mgmt.start_discovery
      mgmt.stop_discovery
      @kernel_thread.join(2)

      # a Discovering-off after stop should NOT trigger a restart
      off = [BlueHydra::Mgmt::ADDR_TYPE_ALL, 0].pack("CC")
      kernel.send(BlueHydra::Mgmt.encode_packet(BlueHydra::Mgmt::EV_DISCOVERING, 0, off), 0)

      expect { Timeout.timeout(1) { kernel.recv(4096) } }.to raise_error(Timeout::Error)
    end

    it "start_discovery clears the suppression flag and stop_discovery sets it" do
      serve({ status: BlueHydra::Mgmt::STATUS_SUCCESS },
            { status: BlueHydra::Mgmt::STATUS_SUCCESS })
      mgmt.start_discovery
      expect(mgmt.instance_variable_get(:@discovery_suppressed)).to be false
      mgmt.stop_discovery
      expect(mgmt.instance_variable_get(:@discovery_suppressed)).to be true
    end
  end

  # The reader thread decodes unsolicited connection events and forwards them to
  # the discovery thread via the connection_events queue. Exercise the decode
  # path directly (no socket needed): dispatch_event only reads its params.
  describe "connection event decoding (dispatch_event -> connection_events)" do
    let(:mgmt) { BlueHydra::Mgmt.new(0) }
    after { mgmt.close rescue nil }

    # 6 byte LE address + address_type + trailing bytes (flags/reason/status/eir)
    def conn_params(mac, trailing = "\x01".b + ("\x00" * 8).b)
      BlueHydra::Mgmt.pack_address(mac) + trailing.b
    end

    def dispatch(code, params)
      mgmt.send(:dispatch_event, code, params, 0)
    end

    it "forwards Device Connected as {type: :connected, address:}" do
      dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, conn_params("AA:BB:CC:DD:EE:FF"))
      expect(mgmt.connection_events.pop).to include(type: :connected, address: "AA:BB:CC:DD:EE:FF")
    end

    it "forwards Device Disconnected as {type: :disconnected, address:}" do
      dispatch(BlueHydra::Mgmt::EV_DEVICE_DISCONNECTED, conn_params("11:22:33:44:55:66"))
      expect(mgmt.connection_events.pop).to include(type: :disconnected, address: "11:22:33:44:55:66")
    end

    it "forwards Connect Failed as {type: :failed, address:}" do
      dispatch(BlueHydra::Mgmt::EV_CONNECT_FAILED, conn_params("AA:BB:CC:DD:EE:FF"))
      expect(mgmt.connection_events.pop).to include(type: :failed, address: "AA:BB:CC:DD:EE:FF")
    end

    def bredr_params(mac)
      conn_params(mac, [BlueHydra::Mgmt::ADDR_TYPE_BREDR].pack("C") + ("\x00" * 8).b)
    end

    it "queues each event with its address type and a rising sequence number" do
      expect(mgmt.connection_event_seq).to eq(0)

      dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, conn_params("AA:BB:CC:DD:EE:FF"))
      dispatch(BlueHydra::Mgmt::EV_CONNECT_FAILED, bredr_params("AA:BB:CC:DD:EE:FF"))

      expect([mgmt.connection_events.pop, mgmt.connection_events.pop]).to eq([
        { type: :connected, address: "AA:BB:CC:DD:EE:FF", address_type: BlueHydra::Mgmt::LE_PUBLIC, seq: 1 },
        { type: :failed, address: "AA:BB:CC:DD:EE:FF", address_type: BlueHydra::Mgmt::ADDR_TYPE_BREDR, seq: 2 }
      ])
      expect(mgmt.connection_event_seq).to eq(2)
    end

    # A dual-mode device reports both links under one address. Against emulated
    # peers a classic info scan's BR/EDR link came and went while the device's
    # LE link was the one a Walk needed.
    it "keeps a BR/EDR link out of link_up? and the Device Connected callback, but queues it" do
      calls = []
      mgmt.on_device_connected = ->(address) { calls << address }

      dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, conn_params("AA:BB:CC:DD:EE:FF"))
      dispatch(BlueHydra::Mgmt::EV_DEVICE_DISCONNECTED, bredr_params("AA:BB:CC:DD:EE:FF"))
      dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, bredr_params("11:22:33:44:55:66"))

      expect(mgmt.link_up?("AA:BB:CC:DD:EE:FF")).to be_a(Float)
      expect(mgmt.link_up?("11:22:33:44:55:66")).to be_nil
      expect(calls).to eq(["AA:BB:CC:DD:EE:FF"])
      expect(Array.new(3) { mgmt.connection_events.pop.values_at(:type, :address_type) }).to eq([
        [:connected, BlueHydra::Mgmt::LE_PUBLIC],
        [:disconnected, BlueHydra::Mgmt::ADDR_TYPE_BREDR],
        [:connected, BlueHydra::Mgmt::ADDR_TYPE_BREDR]
      ])
    end

    it "drops an undecodable (too-short) connection event without raising or enqueuing" do
      expect { dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, "\x01\x02".b) }.not_to raise_error
      expect(mgmt.connection_events.empty?).to be true
    end

    # addr(6) + addr_type(1) prefix shared by the pairing-request events
    def pairing_params(mac, type = 0x00, trailing = "")
      BlueHydra::Mgmt.pack_address(mac) + [type].pack("C") + trailing.b
    end

    it "auto-rejects a PIN Code Request with a PIN Code Negative Reply" do
      allow(mgmt).to receive(:send_command)
      params = pairing_params("AA:BB:CC:DD:EE:FF", 0x00, "\x00")
      dispatch(BlueHydra::Mgmt::EV_PIN_CODE_REQUEST, params)
      expect(mgmt).to have_received(:send_command)
        .with(BlueHydra::Mgmt::CMD_PIN_CODE_NEG_REPLY, params[0, 7])
    end

    it "auto-rejects a User Confirmation Request with a negative reply" do
      allow(mgmt).to receive(:send_command)
      params = pairing_params("11:22:33:44:55:66", 0x01, "\x00\x00\x00\x00\x00")
      dispatch(BlueHydra::Mgmt::EV_USER_CONFIRM_REQUEST, params)
      expect(mgmt).to have_received(:send_command)
        .with(BlueHydra::Mgmt::CMD_USER_CONFIRM_NEG_REPLY, params[0, 7])
    end

    it "auto-rejects a User Passkey Request with a negative reply" do
      allow(mgmt).to receive(:send_command)
      params = pairing_params("11:22:33:44:55:66", 0x01)
      dispatch(BlueHydra::Mgmt::EV_USER_PASSKEY_REQUEST, params)
      expect(mgmt).to have_received(:send_command)
        .with(BlueHydra::Mgmt::CMD_USER_PASSKEY_NEG_REPLY, params[0, 7])
    end

    it "does not reject (or raise) on a malformed too-short pairing request" do
      allow(mgmt).to receive(:send_command)
      expect { dispatch(BlueHydra::Mgmt::EV_PIN_CODE_REQUEST, "\x01\x02".b) }.not_to raise_error
      expect(mgmt).not_to have_received(:send_command)
    end

    # The same events also maintain the set of Links the kernel reports up,
    # which Walk threads read through link_up? immediately before connecting an
    # ATT bearer: an L2CAP connect with no Link up does not fail, it creates a
    # new LE connection. The value is the CLOCK_MONOTONIC time the reader thread
    # saw Device Connected, which the walker reports as its handoff lag.
    describe "link-up tracking (dispatch_event -> link_up?)" do
      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      it "answers nil for an address with no Device Connected seen" do
        expect(mgmt.link_up?("AA:BB:CC:DD:EE:FF")).to be_nil
      end

      it "Device Connected sets the address to the monotonic time the event was seen" do
        before = monotonic
        dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, conn_params("AA:BB:CC:DD:EE:FF"))
        after = monotonic

        connected_at = mgmt.link_up?("AA:BB:CC:DD:EE:FF")
        expect(connected_at).to be_a(Float)
        expect(connected_at).to be_between(before, after)
      end

      it "matches a lowercase query against the uppercase address the event decoded to" do
        dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, conn_params("AA:BB:CC:DD:EE:FF"))
        expect(mgmt.link_up?("aa:bb:cc:dd:ee:ff")).to eq(mgmt.link_up?("AA:BB:CC:DD:EE:FF"))
        expect(mgmt.link_up?("aa:bb:cc:dd:ee:ff")).to be_a(Float)
      end

      it "a repeat Device Connected refreshes the connect time" do
        allow(Process).to receive(:clock_gettime).and_call_original
        allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(100.0, 250.0)

        dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, conn_params("AA:BB:CC:DD:EE:FF"))
        expect(mgmt.link_up?("AA:BB:CC:DD:EE:FF")).to eq(100.0)
        dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, conn_params("AA:BB:CC:DD:EE:FF"))
        expect(mgmt.link_up?("AA:BB:CC:DD:EE:FF")).to eq(250.0)
      end

      it "Device Disconnected clears the address" do
        dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, conn_params("AA:BB:CC:DD:EE:FF"))
        dispatch(BlueHydra::Mgmt::EV_DEVICE_DISCONNECTED, conn_params("AA:BB:CC:DD:EE:FF"))
        expect(mgmt.link_up?("AA:BB:CC:DD:EE:FF")).to be_nil
      end

      it "Connect Failed clears the address" do
        dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, conn_params("AA:BB:CC:DD:EE:FF"))
        dispatch(BlueHydra::Mgmt::EV_CONNECT_FAILED, conn_params("AA:BB:CC:DD:EE:FF"))
        expect(mgmt.link_up?("AA:BB:CC:DD:EE:FF")).to be_nil
      end

      it "Device Disconnected for one address leaves another's entry" do
        dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, conn_params("AA:BB:CC:DD:EE:FF"))
        dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, conn_params("11:22:33:44:55:66"))
        dispatch(BlueHydra::Mgmt::EV_DEVICE_DISCONNECTED, conn_params("AA:BB:CC:DD:EE:FF"))

        expect(mgmt.link_up?("AA:BB:CC:DD:EE:FF")).to be_nil
        expect(mgmt.link_up?("11:22:33:44:55:66")).to be_a(Float)
      end

      it "an undecodable (too-short) Device Connected sets nothing and queues nothing" do
        expect { dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, "\x01\x02".b) }.not_to raise_error
        expect(mgmt.instance_variable_get(:@link_up)).to be_empty
        expect(mgmt.connection_events.empty?).to be true
      end

      it "still queues Device Connected as {type: :connected, address:} with the Link recorded" do
        dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, conn_params("AA:BB:CC:DD:EE:FF"))

        expect(mgmt.connection_events.pop).to include(type: :connected, address: "AA:BB:CC:DD:EE:FF")
        expect(mgmt.link_up?("AA:BB:CC:DD:EE:FF")).to be_a(Float)
      end

      # The discovery thread drains :connected and hands the address to a Walk,
      # so the set must already answer at the moment the event is pushed, not
      # merely by the time dispatch_event returns.
      it "records the Link before the Device Connected event is pushed" do
        seen_at_push = :not_pushed
        allow(mgmt.connection_events).to receive(:<<).and_wrap_original do |original, event|
          seen_at_push = mgmt.link_up?(event[:address])
          original.call(event)
        end

        dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, conn_params("AA:BB:CC:DD:EE:FF"))

        expect(seen_at_push).to be_a(Float)
        expect(mgmt.connection_events.pop).to include(type: :connected, address: "AA:BB:CC:DD:EE:FF")
      end
    end

    # Device Connected also fires the on_device_connected callback the Runner
    # installs for the GATT handoff (Requirement 2.1). It runs on the reader
    # thread straight from dispatch_event, which is the point: the discovery
    # thread that drains connection_events can sit for seconds inside a
    # synchronous Add Device, longer than an unheld LE Link survives.
    describe "on_device_connected callback (dispatch_event -> Runner handoff)" do
      let(:calls) { [] }

      def drain(queue)
        events = []
        events << queue.pop(true) until queue.empty?
        events
      end

      it "is invoked once per Device Connected with the parsed (uppercase) address" do
        mgmt.on_device_connected = ->(address) { calls << address }

        dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, conn_params("aa:bb:cc:dd:ee:ff"))
        dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, conn_params("11:22:33:44:55:66"))

        expect(calls).to eq(["AA:BB:CC:DD:EE:FF", "11:22:33:44:55:66"])
      end

      it "is not invoked for Device Disconnected or Connect Failed, which still queue" do
        mgmt.on_device_connected = ->(address) { calls << address }

        dispatch(BlueHydra::Mgmt::EV_DEVICE_DISCONNECTED, conn_params("AA:BB:CC:DD:EE:FF"))
        dispatch(BlueHydra::Mgmt::EV_CONNECT_FAILED, conn_params("11:22:33:44:55:66"))

        expect(calls).to be_empty
        expect(drain(mgmt.connection_events)).to match([
          a_hash_including(type: :disconnected, address: "AA:BB:CC:DD:EE:FF"),
          a_hash_including(type: :failed,       address: "11:22:33:44:55:66")
        ])
      end

      it "is not invoked for an undecodable (too-short) Device Connected" do
        mgmt.on_device_connected = ->(address) { calls << address }

        expect { dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, "\x01\x02".b) }.not_to raise_error

        expect(calls).to be_empty
        expect(mgmt.connection_events.empty?).to be true
      end

      # Ordering is what lets the Runner's callback and the discovery thread be
      # independent: by the time the callback runs, the Link is recorded and the
      # :connected event is already on the queue, so nothing the callback does
      # can stop the discovery thread from marking the entry connected.
      it "is invoked after the Link is recorded and the event is pushed onto connection_events" do
        order = []
        allow(mgmt.connection_events).to receive(:<<).and_wrap_original do |original, event|
          order << :pushed
          original.call(event)
        end
        seen_by_callback = nil
        mgmt.on_device_connected = lambda do |address|
          order << :callback
          seen_by_callback = {
            queued:  mgmt.connection_events.size,
            link_up: mgmt.link_up?(address)
          }
        end

        dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, conn_params("AA:BB:CC:DD:EE:FF"))

        expect(order).to eq([:pushed, :callback])
        expect(seen_by_callback[:queued]).to eq(1)
        expect(seen_by_callback[:link_up]).to be_a(Float)
        expect(mgmt.connection_events.pop).to include(type: :connected, address: "AA:BB:CC:DD:EE:FF")
      end

      # Requirement 2.8: a raising handoff is one error line. The reader keeps
      # dispatching, the Device Connected it was told about stays queued for the
      # discovery thread, and the Link stays recorded.
      it "logs a raising callback at error level and keeps the event queued and the reader dispatching" do
        allow(BlueHydra.logger).to receive(:error)
        mgmt.on_device_connected = lambda do |address|
          calls << address
          raise RuntimeError, "scanner boom"
        end

        expect { dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, conn_params("AA:BB:CC:DD:EE:FF")) }
          .not_to raise_error
        expect(BlueHydra.logger).to have_received(:error)
          .with("mgmt: on_device_connected callback for AA:BB:CC:DD:EE:FF raised RuntimeError: scanner boom")

        # the next events still dispatch, and the callback is still invoked
        expect { dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, conn_params("11:22:33:44:55:66")) }
          .not_to raise_error
        dispatch(BlueHydra::Mgmt::EV_DEVICE_DISCONNECTED, conn_params("AA:BB:CC:DD:EE:FF"))

        expect(calls).to eq(["AA:BB:CC:DD:EE:FF", "11:22:33:44:55:66"])
        expect(BlueHydra.logger).to have_received(:error).twice
        expect(drain(mgmt.connection_events)).to match([
          a_hash_including(type: :connected,    address: "AA:BB:CC:DD:EE:FF"),
          a_hash_including(type: :connected,    address: "11:22:33:44:55:66"),
          a_hash_including(type: :disconnected, address: "AA:BB:CC:DD:EE:FF")
        ])
        expect(mgmt.link_up?("AA:BB:CC:DD:EE:FF")).to be_nil
        expect(mgmt.link_up?("11:22:33:44:55:66")).to be_a(Float)
      end

      # Requirement 2.13: with gatt_scan off the Runner installs nothing, and
      # connection-event handling is the pre-feature behaviour.
      it "defaults to nil and, nil, is a no-op that leaves event handling unchanged" do
        allow(BlueHydra.logger).to receive(:error)
        expect(mgmt.instance_variable_get(:@on_device_connected)).to be_nil

        dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, conn_params("AA:BB:CC:DD:EE:FF"))
        dispatch(BlueHydra::Mgmt::EV_DEVICE_DISCONNECTED, conn_params("AA:BB:CC:DD:EE:FF"))
        dispatch(BlueHydra::Mgmt::EV_CONNECT_FAILED, conn_params("11:22:33:44:55:66"))

        expect(drain(mgmt.connection_events)).to match([
          a_hash_including(type: :connected,    address: "AA:BB:CC:DD:EE:FF"),
          a_hash_including(type: :disconnected, address: "AA:BB:CC:DD:EE:FF"),
          a_hash_including(type: :failed,       address: "11:22:33:44:55:66")
        ])
        expect(mgmt.link_up?("AA:BB:CC:DD:EE:FF")).to be_nil
        expect(BlueHydra.logger).not_to have_received(:error)
      end

      it "can be uninstalled by assigning nil" do
        mgmt.on_device_connected = ->(address) { calls << address }
        dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, conn_params("AA:BB:CC:DD:EE:FF"))
        mgmt.on_device_connected = nil
        dispatch(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, conn_params("11:22:33:44:55:66"))

        expect(calls).to eq(["AA:BB:CC:DD:EE:FF"])
        expect(mgmt.connection_events.size).to eq(2)
      end
    end
  end

  describe "scanning uptime tracking" do
    let(:mgmt) { BlueHydra::Mgmt.new(0) }
    after { mgmt.close rescue nil }

    it "computes the percentage from the on/off accumulators" do
      mgmt.instance_variable_set(:@discovering, false)
      mgmt.instance_variable_set(:@discovering_since, Time.now)
      mgmt.instance_variable_set(:@scan_on_time,  3.0)
      mgmt.instance_variable_set(:@scan_off_time, 1.0)
      expect(mgmt.scanning_percentage).to be_within(1.0).of(75.0)
    end

    # A connect stopped discovery after 0.5 s in the crowd's landing; a whole
    # discovery took 10.24 s.
    it "reports the end of a discovery that ran its whole length, and no other" do
      rings  = 0
      mgmt.on_connection_event = -> { rings += 1 }
      before = mgmt.full_pass_at
      [0.5, BlueHydra::Mgmt::FULL_PASS + 0.24].each do |seconds|
        mgmt.instance_variable_set(:@discovering, true)
        mgmt.instance_variable_set(:@discovering_since, Time.now - seconds)
        mgmt.send(:record_discovering_transition, false)
        next expect([rings, mgmt.full_pass_at]).to eq([0, before]) if seconds < 1
        expect(rings).to eq(1)
        expect(mgmt.full_pass_at).to be_within(1).of(Time.now)
      end
    end

    it "returns 0 before any time has accumulated" do
      mgmt.instance_variable_set(:@discovering_since, Time.now)
      expect(mgmt.scanning_percentage).to eq(0.0)
    end

    it "folds elapsed on-time into the accumulator on a Discovering transition" do
      mgmt.instance_variable_set(:@discovering, true)
      mgmt.instance_variable_set(:@discovering_since, Time.now - 2)
      mgmt.send(:record_discovering_transition, false) # was on ~2s, now off

      expect(mgmt.instance_variable_get(:@scan_on_time)).to be >= 2.0
      expect(mgmt.instance_variable_get(:@discovering)).to eq(false)
    end

    it "a Discovering event drives the transition through dispatch_event" do
      # discovering = on
      mgmt.send(:dispatch_event, BlueHydra::Mgmt::EV_DISCOVERING, [BlueHydra::Mgmt::ADDR_TYPE_ALL, 1].pack("CC"), 0)
      expect(mgmt.instance_variable_get(:@discovering)).to eq(true)
    end
  end
end

# Mirrors the kernel's hci_is_identity_address. mgmt Add Device rejects anything
# else with INVALID_PARAMS, so getting this classification wrong means either
# wasted round-trips (false positives) or devices that never get a version read
# (false negatives).
describe "BlueHydra::Mgmt.identity_address?" do
  it "accepts any public address" do
    # public addresses are identity addresses whatever the bits look like
    ["7A:BB:CC:DD:EE:FF", "18:BB:CC:DD:EE:FF", "FF:BB:CC:DD:EE:FF"].each do |address|
      expect(BlueHydra::Mgmt.identity_address?(address, BlueHydra::Mgmt::LE_PUBLIC)).to eq(true)
    end
  end

  it "accepts a random STATIC address (top two bits of the first octet set)" do
    # 0xC0..0xFF
    ["C0:BB:CC:DD:EE:FF", "CA:BB:CC:DD:EE:FF", "FF:BB:CC:DD:EE:FF"].each do |address|
      expect(BlueHydra::Mgmt.identity_address?(address, BlueHydra::Mgmt::LE_RANDOM)).to eq(true)
    end
  end

  it "rejects a resolvable private address (top two bits 01)" do
    # 0x40..0x7F
    ["40:BB:CC:DD:EE:FF", "55:BB:CC:DD:EE:FF", "7F:BB:CC:DD:EE:FF"].each do |address|
      expect(BlueHydra::Mgmt.identity_address?(address, BlueHydra::Mgmt::LE_RANDOM)).to eq(false)
    end
  end

  it "rejects a non-resolvable private address (top two bits 00)" do
    # 0x00..0x3F
    ["00:BB:CC:DD:EE:FF", "18:BB:CC:DD:EE:FF", "3F:BB:CC:DD:EE:FF"].each do |address|
      expect(BlueHydra::Mgmt.identity_address?(address, BlueHydra::Mgmt::LE_RANDOM)).to eq(false)
    end
  end

  it "rejects the boundary just below static (0xBF) and accepts 0xC0" do
    expect(BlueHydra::Mgmt.identity_address?("BF:00:00:00:00:00", BlueHydra::Mgmt::LE_RANDOM)).to eq(false)
    expect(BlueHydra::Mgmt.identity_address?("C0:00:00:00:00:00", BlueHydra::Mgmt::LE_RANDOM)).to eq(true)
  end

  it "rejects a BR/EDR address type (Add Device auto-connect is LE only)" do
    expect(BlueHydra::Mgmt.identity_address?("CA:BB:CC:DD:EE:FF", BlueHydra::Mgmt::ADDR_TYPE_BREDR)).to eq(false)
  end
end

describe "BlueHydra::Mgmt discovery re-arms" do
  let(:sock) { instance_double("Socket") }
  let(:mgmt) { BlueHydra::Mgmt.new(0, socket: sock) }

  before do
    allow(sock).to receive(:closed?).and_return(false)
    allow(sock).to receive(:send)
    allow(BlueHydra.logger).to receive(:debug)
  end

  # a Discovering event payload: address type + discovering flag
  def discovering_event(on)
    [BlueHydra::Mgmt::ADDR_TYPE_ALL, on ? 1 : 0].pack("CC")
  end

  def deliver_stopped
    mgmt.send(:dispatch_event, BlueHydra::Mgmt::EV_DISCOVERING, discovering_event(false), 0)
  end

  it "re-arms on the first kernel stop" do
    deliver_stopped
    expect(mgmt.rearm_count).to eq(1)
    expect(mgmt.rearm_skipped_count).to eq(0)
  end

  it "rate-limits a burst of stops" do
    10.times { deliver_stopped }
    expect(mgmt.rearm_count).to eq(1)
    expect(mgmt.rearm_skipped_count).to eq(9)
  end

  it "re-arms again once the interval has passed" do
    deliver_stopped
    # pretend the last re-arm was longer ago than the interval
    mgmt.instance_variable_set(:@last_rearm_at,
                               Time.now - (BlueHydra::Mgmt::REARM_MIN_INTERVAL + 0.1))
    deliver_stopped
    expect(mgmt.rearm_count).to eq(2)
  end

  it "does not re-arm at all while discovery is deliberately suppressed" do
    mgmt.instance_variable_set(:@discovery_suppressed, true)
    5.times { deliver_stopped }
    expect(mgmt.rearm_count).to eq(0)
  end

  def deliver_started
    mgmt.send(:dispatch_event, BlueHydra::Mgmt::EV_DISCOVERING, discovering_event(true), 0)
  end

  def deliver_reply(opcode, status = BlueHydra::Mgmt::STATUS_SUCCESS)
    mgmt.send(:handle_packet, BlueHydra::Mgmt.encode_packet(BlueHydra::Mgmt::EV_CMD_COMPLETE, 0, [opcode, status].pack("S<C")))
  end

  def pending(opcode)
    mgmt.instance_variable_set(:@pending_opcode, opcode)
  end

  def age(variable, seconds)
    mgmt.instance_variable_set(variable, Time.now - seconds)
  end

  # What the reader loop does after every packet and every select timeout.
  def reader_pass
    mgmt.send(:pay_owed_rearm)
    mgmt.send(:rearm_watchdog)
  end

  def wait
    mgmt.send(:watchdog_wait)
  end

  def sent
    [mgmt.rearm_count, mgmt.rearm_owed_count, mgmt.rearm_watchdog_count]
  end

  describe "that was skipped" do
    it "goes out once the rate limit has passed, and the reader wakes for it" do
      mgmt.instance_variable_set(:@discovery_address_type, BlueHydra::Mgmt::ADDR_TYPE_ALL)
      2.times { deliver_stopped }
      reader_pass
      expect(sent).to eq([1, 0, 0])
      expect(wait).to be <= BlueHydra::Mgmt::REARM_MIN_INTERVAL
      age(:@last_rearm_at, BlueHydra::Mgmt::REARM_MIN_INTERVAL + 0.01)
      2.times { reader_pass }
      expect(sent).to eq([2, 1, 0])
    end

    it "is dropped once discovery is on again" do
      2.times { deliver_stopped }
      deliver_started
      age(:@last_rearm_at, 1)
      reader_pass
      expect(sent).to eq([1, 0, 0])
    end

    it "is not sent inside a connect window or during shutdown" do
      2.times { deliver_stopped }
      age(:@last_rearm_at, 1)
      mgmt.instance_variable_set(:@discovery_suppressed, true)
      reader_pass
      mgmt.instance_variable_set(:@discovery_suppressed, false)
      mgmt.stopping!
      reader_pass
      expect(sent).to eq([1, 0, 0])
    end

    it "goes out on the reply to the command that was in flight, not before" do
      pending(BlueHydra::Mgmt::CMD_ADD_DEVICE)
      deliver_stopped
      reader_pass
      expect(sent).to eq([0, 0, 0])
      deliver_reply(BlueHydra::Mgmt::CMD_ADD_DEVICE)
      expect(sent).to eq([1, 1, 0])
    end

    it "is not owed for a stop during Set Powered" do
      pending(BlueHydra::Mgmt::CMD_SET_POWERED)
      deliver_stopped
      deliver_reply(BlueHydra::Mgmt::CMD_SET_POWERED)
      pending(nil)
      reader_pass
      expect(sent).to eq([0, 0, 0])
    end

    it "is dropped when the command in flight was a Start Discovery the kernel took" do
      pending(BlueHydra::Mgmt::CMD_ADD_DEVICE)
      deliver_stopped
      pending(BlueHydra::Mgmt::CMD_START_DISCOVERY)
      deliver_reply(BlueHydra::Mgmt::CMD_START_DISCOVERY)
      pending(nil)
      reader_pass
      expect(sent).to eq([0, 0, 0])
    end
  end

  # The kernel holds Start Discovery until the connects ahead of it are over,
  # and answers any other one BUSY. On an MT7925 that took up to 18.5 s, and the
  # watchdog asked again every 2 s: 811 times in 14.7 h.
  describe "that the kernel holds behind a connect" do
    before do
      mgmt.instance_variable_set(:@discovery_address_type, BlueHydra::Mgmt::ADDR_TYPE_ALL)
      deliver_started
      deliver_stopped
    end

    def seconds_later(seconds)
      age(:@discovering_since, seconds)
      age(:@last_rearm_at, seconds)
      age(:@discovery_requested_at, seconds) if mgmt.instance_variable_get(:@discovery_requested_at)
    end

    it "is sent once, however long the connect lasts" do
      [1, 2.1, 6, 18.5].each { |seconds| seconds_later(seconds); reader_pass }
      expect(sent).to eq([1, 0, 0])
      expect(wait).to be_within(0.5).of(BlueHydra::Mgmt::DISCOVERY_ANSWER_TIMEOUT - 18.5)
    end

    it "is not repeated between its Success reply and Discovering" do
      seconds_later(5)
      deliver_reply(BlueHydra::Mgmt::CMD_START_DISCOVERY)
      reader_pass
      expect(sent).to eq([1, 0, 0])
      deliver_started
      reader_pass
      expect(sent).to eq([1, 0, 0])
      expect(wait).to be_nil
    end

    it "is followed by another when discovery stops again" do
      seconds_later(5)
      deliver_reply(BlueHydra::Mgmt::CMD_START_DISCOVERY)
      deliver_started
      deliver_stopped
      expect(sent).to eq([2, 0, 0])
    end

    it "is not repeated when it was answered BUSY, a request being under way already" do
      deliver_reply(BlueHydra::Mgmt::CMD_START_DISCOVERY, BlueHydra::Mgmt::STATUS_BUSY)
      seconds_later(10)
      reader_pass
      expect(sent).to eq([1, 0, 0])
    end

    it "is tried again by the watchdog after a refusal" do
      deliver_reply(BlueHydra::Mgmt::CMD_START_DISCOVERY, BlueHydra::Mgmt::STATUS_REJECTED)
      reader_pass
      expect(sent).to eq([1, 0, 0])
      expect(wait).to be_within(0.2).of(BlueHydra::Mgmt::WATCHDOG_INTERVAL)
      seconds_later(BlueHydra::Mgmt::WATCHDOG_INTERVAL + 0.1)
      reader_pass
      expect(sent).to eq([2, 0, 1])
    end

    it "is tried again by the watchdog when it never gets an outcome" do
      seconds_later(BlueHydra::Mgmt::DISCOVERY_ANSWER_TIMEOUT + 0.1)
      2.times { reader_pass }
      expect(sent).to eq([2, 0, 1])
    end

    it "is forgotten with the controller" do
      mgmt.send(:dispatch_event, BlueHydra::Mgmt::EV_INDEX_REMOVED, "", 0)
      expect(mgmt.instance_variable_get(:@discovery_requested_at)).to be_nil
    end

    # Stop Discovery is REJECTED while a Start Discovery waits in the kernel.
    it "is stopped if it turns discovery on inside a connect window" do
      mgmt.instance_variable_set(:@discovery_suppressed, true)
      deliver_started
      expect(sock).to have_received(:send)
        .with(BlueHydra::Mgmt.encode_packet(BlueHydra::Mgmt::CMD_STOP_DISCOVERY, 0, [BlueHydra::Mgmt::ADDR_TYPE_ALL].pack("C")), 0)
    end

    it "is left to the Start or Stop Discovery that is in flight, and to shutdown" do
      mgmt.instance_variable_set(:@discovery_suppressed, true)
      [BlueHydra::Mgmt::CMD_STOP_DISCOVERY, BlueHydra::Mgmt::CMD_START_DISCOVERY].each { |opcode| pending(opcode); deliver_started }
      pending(nil)
      mgmt.stopping!
      deliver_started
      expect(sock).to have_received(:send).once # the re-arm
    end
  end

  it "calls on_connection_event after each queued connection event, and survives it raising" do
    allow(BlueHydra.logger).to receive(:error)
    depths = []
    mgmt.on_connection_event = -> { depths << mgmt.connection_events.size; raise "boom" }
    params = BlueHydra::Mgmt.pack_address("02:00:00:00:00:01") + [BlueHydra::Mgmt::LE_PUBLIC, 0].pack("CC")
    mgmt.send(:dispatch_event, BlueHydra::Mgmt::EV_DEVICE_CONNECTED, params, 0)
    mgmt.send(:dispatch_event, BlueHydra::Mgmt::EV_DEVICE_DISCONNECTED, params, 0)
    expect(depths).to eq([1, 2])
    expect(BlueHydra.logger).to have_received(:error).with(/on_connection_event callback raised/).twice
  end
end

# The discovery-off budget has to be measured against the kernel's own state. A
# phase timing from its own entry cannot see time an earlier phase already spent
# with discovery off, which is how a 6s budget produced a 35s window on device.
describe "BlueHydra::Mgmt#discovery_off_for" do
  let(:mgmt) { BlueHydra::Mgmt.new(0, socket: instance_double("Socket")) }

  it "reports 0 while discovery is on" do
    mgmt.instance_variable_set(:@discovering, true)
    expect(mgmt.discovery_off_for).to eq(0.0)
    expect(mgmt.discovering?).to eq(true)
  end

  it "reports how long discovery has been off" do
    mgmt.instance_variable_set(:@discovering, false)
    mgmt.instance_variable_set(:@discovering_since, Time.now - 9.0)
    expect(mgmt.discovery_off_for).to be_within(0.5).of(9.0)
    expect(mgmt.discovering?).to eq(false)
  end
end

# Start Discovery's address-type mask is validated against the transports the
# controller has ENABLED, not the ones it supports, and a request naming a
# disabled transport fails WHOLLY (status 0x0b REJECTED) rather than partially.
# A production DART showed supported BREDR+LE / current BREDR only, so every
# interleaved Start Discovery was rejected and nothing scanned at all. So:
# enable what is capable-but-off, then ask only for what is really enabled.
describe "BlueHydra::Mgmt transport enablement" do
  let(:pair)   { Socket.pair(:UNIX, :SOCK_DGRAM, 0) }
  let(:ours)   { pair[0] }
  let(:kernel) { pair[1] }
  let(:mgmt)   { BlueHydra::Mgmt.new(0, socket: ours) }

  before do
    allow(BlueHydra.logger).to receive(:info)
    allow(BlueHydra.logger).to receive(:warn)
    allow(BlueHydra.logger).to receive(:error)
  end

  after do
    mgmt.close rescue nil
    @kernel_thread&.kill
  end

  # what the DART reports: everything capable, only BR/EDR switched on
  let(:dart_supported)    { 0x004ffeff }
  let(:powered_bredr)     { BlueHydra::Mgmt::SETTING_POWERED | BlueHydra::Mgmt::SETTING_BREDR }
  let(:powered_bredr_le)  { powered_bredr | BlueHydra::Mgmt::SETTING_LE }
  let(:bredr_supported)   { dart_supported & ~BlueHydra::Mgmt::SETTING_LE }

  # Read Controller Information response body: bdaddr(6), version(1),
  # manufacturer(2), supported_settings(4), current_settings(4), then class of
  # device / name, which we don't read (included to prove trailing data is fine).
  def controller_info(supported, current)
    BlueHydra::Mgmt.pack_address("AA:BB:CC:DD:EE:FF") +
      [0x0c].pack("C") +
      [0x000f].pack("S<") +
      [supported].pack("V") +
      [current].pack("V") +
      ("\x00" * 6).b
  end

  def reply(status, extra = "")
    { status: status, extra: extra }
  end

  def ok(extra = "")
    reply(BlueHydra::Mgmt::STATUS_SUCCESS, extra)
  end

  # Answer +replies.size+ commands in order, recording what was asked.
  def serve(*replies)
    @received = []
    @kernel_thread = Thread.new do
      replies.each do |r|
        opcode, _index, params = BlueHydra::Mgmt.decode_packet(kernel.recv(4096))
        @received << { opcode: opcode, params: params }
        body = [opcode, r.fetch(:status)].pack("S<C") + (r[:extra] || "").b
        kernel.send(BlueHydra::Mgmt.encode_packet(BlueHydra::Mgmt::EV_CMD_COMPLETE, 0, body), 0)
      end
    end
  end

  def opcodes
    @kernel_thread.join(3)
    @received.map { |r| r[:opcode] }
  end

  describe "#read_settings" do
    it "decodes supported and current settings out of Read Controller Information" do
      serve(ok(controller_info(0x004ffeff, 0x00000081))) # verbatim from the DART

      expect(mgmt.read_settings).to eq([0x004ffeff, 0x00000081])
      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
    end

    it "returns nil when the read fails" do
      serve(reply(BlueHydra::Mgmt::STATUS_BUSY))
      expect(mgmt.read_settings).to be_nil
    end

    it "returns nil on a truncated response rather than unpacking garbage" do
      serve(ok("\x00" * 8))
      expect(mgmt.read_settings).to be_nil
    end
  end

  describe ".settings_label" do
    it "names the bits that are set" do
      expect(BlueHydra::Mgmt.settings_label(0x00000081)).to eq("0x00000081 (POWERED BREDR)")
    end

    # Enabling LE on the DART moved current settings from 0x00000081 to
    # 0x004c0281: the kernel brings up the LE-dependent settings along with it.
    # An incomplete name table printed that as "POWERED BREDR LE" and silently
    # dropped three set bits.
    it "names the LE-dependent bits the kernel brings up with LE" do
      expect(BlueHydra::Mgmt.settings_label(0x004c0281)).to eq(
        "0x004c0281 (POWERED BREDR LE CIS_CENTRAL CIS_PERIPHERAL LL_PRIVACY)"
      )
    end

    # The property that matters is that the label accounts for the WHOLE mask:
    # every set bit is named, and every name maps back to a set bit. That catches
    # a missing entry without pinning a 20-name string into the spec.
    it "leaves no set bit unnamed" do
      [0x00000081,  # DART, LE off
       0x004c0281,  # DART, LE on
       0x004ffeff,  # DART supported
       0x03ffffff   # every bit the kernel defines
      ].each do |mask|
        named   = BlueHydra::Mgmt.settings_label(mask)[/\((.*)\)/, 1].split(" ")
        rebuilt = named.sum { |name| BlueHydra::Mgmt::SETTING_NAMES.key(name).to_i }
        expect(rebuilt).to eq(mask), "#{format('0x%08x', mask)} decoded as #{named.join(' ')}"
      end
    end

    it "says none rather than printing an empty list" do
      expect(BlueHydra::Mgmt.settings_label(0)).to eq("0x00000000 (none)")
    end
  end

  describe "#ensure_transports_enabled" do
    # exactly the DART: both transports capable, LE switched off
    it "enables LE when it is supported but disabled, and scans both afterwards" do
      serve(ok(controller_info(dart_supported, powered_bredr)),    # initial read
            ok,                                                   # Set LE
            ok(controller_info(dart_supported, powered_bredr_le))) # re-read

      expect(mgmt.ensure_transports_enabled).to eq(BlueHydra::Mgmt::ADDR_TYPE_ALL)
      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                             BlueHydra::Mgmt::CMD_SET_LE,
                             BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
      expect(@received[1][:params].bytes).to eq([0x01]) # enable, not disable
    end

    it "does not touch a transport that is already enabled" do
      serve(ok(controller_info(dart_supported, powered_bredr_le)),
            ok(controller_info(dart_supported, powered_bredr_le)))

      expect(mgmt.ensure_transports_enabled).to eq(BlueHydra::Mgmt::ADDR_TYPE_ALL)
      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                             BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
    end

    # The kernel rejects Set BR/EDR while LE is disabled (a dual-mode controller
    # may not be made BR/EDR-only through mgmt), so the order is not arbitrary.
    it "enables LE before BR/EDR when both are off" do
      serve(ok(controller_info(dart_supported, BlueHydra::Mgmt::SETTING_POWERED)),
            ok, # Set LE
            ok, # Set BR/EDR
            ok(controller_info(dart_supported, powered_bredr_le)))

      expect(mgmt.ensure_transports_enabled).to eq(BlueHydra::Mgmt::ADDR_TYPE_ALL)
      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                             BlueHydra::Mgmt::CMD_SET_LE,
                             BlueHydra::Mgmt::CMD_SET_BREDR,
                             BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
    end

    it "skips a transport the controller does not support and scans the other one" do
      serve(ok(controller_info(bredr_supported, powered_bredr)),
            ok(controller_info(bredr_supported, powered_bredr)))

      expect(mgmt.ensure_transports_enabled).to eq(BlueHydra::Mgmt::ADDR_TYPE_BREDR_BIT)
      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                             BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
      expect(BlueHydra.logger).to have_received(:warn).with(/does not support LE/)
    end

    it "derives LE-only on a single-mode LE controller" do
      le_only = BlueHydra::Mgmt::SETTING_POWERED | BlueHydra::Mgmt::SETTING_LE
      serve(ok(controller_info(le_only, le_only)), ok(controller_info(le_only, le_only)))

      expect(mgmt.ensure_transports_enabled).to eq(BlueHydra::Mgmt::LE_TYPE_BITS)
    end

    # The whole point of re-reading: a Set that failed (or silently did nothing)
    # must not leave us asking for that transport, or every Start Discovery after
    # it is REJECTED.
    it "excludes a transport whose enable failed" do
      serve(ok(controller_info(dart_supported, powered_bredr)),
            reply(BlueHydra::Mgmt::STATUS_REJECTED),          # Set LE refused
            ok(controller_info(dart_supported, powered_bredr))) # LE still off

      expect(mgmt.ensure_transports_enabled).to eq(BlueHydra::Mgmt::ADDR_TYPE_BREDR_BIT)
      expect(BlueHydra.logger).to have_received(:warn).with(/LE enable refused/)
      # and does NOT power cycle: LE provably takes while powered, so a refusal
      # there means something else, and a power cycle would be a shot in the dark
      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                             BlueHydra::Mgmt::CMD_SET_LE,
                             BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
    end

    it "excludes a transport whose enable reported success but did not take" do
      serve(ok(controller_info(dart_supported, powered_bredr)),
            ok,                                                 # Set LE said fine
            ok(controller_info(dart_supported, powered_bredr))) # ...but LE is still off

      expect(mgmt.ensure_transports_enabled).to eq(BlueHydra::Mgmt::ADDR_TYPE_BREDR_BIT)
    end

    # Measured on a DART: Set BR/EDR on a POWERED controller answers 0x0b
    # REJECTED in both directions. The flag is only writable with the radio down,
    # so that is the only way to bring BR/EDR up on a unit that has it capable but
    # off. LE behaves differently (it takes while powered), hence the retry is
    # BR/EDR only.
    describe "BR/EDR needing the radio powered down" do
      let(:powered_le) { BlueHydra::Mgmt::SETTING_POWERED | BlueHydra::Mgmt::SETTING_LE }

      it "powers down, enables BR/EDR, and powers back up" do
        serve(ok(controller_info(dart_supported, powered_le)), # BREDR off, LE on
              reply(BlueHydra::Mgmt::STATUS_REJECTED),        # Set BR/EDR while powered
              ok,                                             # Set Powered off
              ok,                                             # Set BR/EDR, radio down
              ok,                                             # Set Powered on
              ok(controller_info(dart_supported, powered_bredr_le)))

        expect(mgmt.ensure_transports_enabled).to eq(BlueHydra::Mgmt::ADDR_TYPE_ALL)
        expect(opcodes).to eq([BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                               BlueHydra::Mgmt::CMD_SET_BREDR,
                               BlueHydra::Mgmt::CMD_SET_POWERED,
                               BlueHydra::Mgmt::CMD_SET_BREDR,
                               BlueHydra::Mgmt::CMD_SET_POWERED,
                               BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
        expect(@received[2][:params].bytes).to eq([0x00]) # power off
        expect(@received[4][:params].bytes).to eq([0x01]) # power back on
      end

      # Leaving the radio down would take the unit off the air entirely, which is
      # far worse than the missing transport we came here to fix.
      it "powers back up even when the powered-down enable also fails" do
        serve(ok(controller_info(dart_supported, powered_le)),
              reply(BlueHydra::Mgmt::STATUS_REJECTED), # Set BR/EDR while powered
              ok,                                      # Set Powered off
              reply(BlueHydra::Mgmt::STATUS_REJECTED), # Set BR/EDR, radio down
              ok,                                      # Set Powered on
              ok(controller_info(dart_supported, powered_le)))

        expect(mgmt.ensure_transports_enabled).to eq(BlueHydra::Mgmt::LE_TYPE_BITS)
        expect(opcodes.last(2)).to eq([BlueHydra::Mgmt::CMD_SET_POWERED,
                                       BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
        expect(@received[4][:params].bytes).to eq([0x01]) # powered back up regardless
      end

      it "gives up without touching the transport if it cannot power down" do
        serve(ok(controller_info(dart_supported, powered_le)),
              reply(BlueHydra::Mgmt::STATUS_REJECTED), # Set BR/EDR while powered
              reply(BlueHydra::Mgmt::STATUS_BUSY),     # Set Powered off refused
              ok(controller_info(dart_supported, powered_le)))

        expect(mgmt.ensure_transports_enabled).to eq(BlueHydra::Mgmt::LE_TYPE_BITS)
        expect(opcodes).to eq([BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                               BlueHydra::Mgmt::CMD_SET_BREDR,
                               BlueHydra::Mgmt::CMD_SET_POWERED,
                               BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
        expect(BlueHydra.logger).to have_received(:error).with(/could not power down to enable BREDR/)
      end

      # An already-powered-down controller takes the Set directly, so a REJECTED
      # there is about something else and a power cycle would not help.
      it "does not power cycle a controller that is already powered down" do
        le_only = BlueHydra::Mgmt::SETTING_LE
        serve(ok(controller_info(dart_supported, le_only)),
              reply(BlueHydra::Mgmt::STATUS_REJECTED),
              ok(controller_info(dart_supported, le_only)))

        expect(mgmt.ensure_transports_enabled).to eq(BlueHydra::Mgmt::LE_TYPE_BITS)
        expect(opcodes).to eq([BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                               BlueHydra::Mgmt::CMD_SET_BREDR,
                               BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
      end

      # Only REJECTED means "not while the radio is up"; anything else is a real
      # failure and a power cycle is not the answer.
      it "does not power cycle on a non-REJECTED failure" do
        serve(ok(controller_info(dart_supported, powered_le)),
              reply(0x0c), # NOT_SUPPORTED
              ok(controller_info(dart_supported, powered_le)))

        expect(mgmt.ensure_transports_enabled).to eq(BlueHydra::Mgmt::LE_TYPE_BITS)
        expect(opcodes).to eq([BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                               BlueHydra::Mgmt::CMD_SET_BREDR,
                               BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
      end
    end

    # Both transports are expected to work. Either one ending up unusable halves
    # what the sensor can see and is invisible in the device data itself, so it
    # gets a warning AND a notification, not just a log line.
    describe "reporting an unusable transport" do
      before { allow(BlueHydra).to receive(:send_event) }

      it "warns and notifies when a transport is not supported at all" do
        serve(ok(controller_info(bredr_supported, powered_bredr)),
              ok(controller_info(bredr_supported, powered_bredr)))
        mgmt.ensure_transports_enabled

        expect(BlueHydra.logger).to have_received(:warn).with(/hci0 does not support LE/)
        expect(BlueHydra).to have_received(:send_event).with(
          'blue_hydra',
          hash_including(key: 'blue_hydra_transport_unsupported',
                         severity: 'WARN',
                         message: /does not support LE/)
        )
      end

      it "warns and notifies when a transport is supported but could not be enabled" do
        serve(ok(controller_info(dart_supported, powered_bredr)),
              reply(BlueHydra::Mgmt::STATUS_REJECTED),
              ok(controller_info(dart_supported, powered_bredr)))
        mgmt.ensure_transports_enabled

        expect(BlueHydra).to have_received(:send_event).with(
          'blue_hydra',
          hash_including(key: 'blue_hydra_transport_disabled',
                         severity: 'WARN',
                         message: /LE supported but disabled and it could not be enabled/)
        )
      end

      # BR/EDR and LE report under the SAME event key, and the notification path
      # keeps only the key and the dimensions -- the title and message that name
      # the transport are prose and get discarded. Without the dimension a
      # consumer can tell a transport is unusable but not which one, which is the
      # difference between "no Classic devices" and "no LE devices".
      it "tags the notification with the transport that is unusable" do
        serve(ok(controller_info(bredr_supported, powered_bredr)),
              ok(controller_info(bredr_supported, powered_bredr)))
        mgmt.ensure_transports_enabled

        expect(BlueHydra).to have_received(:send_event).with(
          'blue_hydra',
          hash_including(dimensions: [{ "name" => "transport", "value" => "LE" }])
        )
      end

      it "tags the disabled-transport notification with the transport too" do
        serve(ok(controller_info(dart_supported, powered_bredr)),
              reply(BlueHydra::Mgmt::STATUS_REJECTED),
              ok(controller_info(dart_supported, powered_bredr)))
        mgmt.ensure_transports_enabled

        expect(BlueHydra).to have_received(:send_event).with(
          'blue_hydra',
          hash_including(key: 'blue_hydra_transport_disabled',
                         dimensions: [{ "name" => "transport", "value" => "LE" }])
        )
      end

      # The two notifications must be distinguishable by dimension alone, since
      # that plus the key is all a metrics consumer gets.
      it "tags each transport separately when neither is usable" do
        powered_only = BlueHydra::Mgmt::SETTING_POWERED
        serve(ok(controller_info(powered_only, powered_only)),
              ok(controller_info(powered_only, powered_only)))
        mgmt.ensure_transports_enabled

        expect(BlueHydra).to have_received(:send_event).with(
          'blue_hydra',
          hash_including(dimensions: [{ "name" => "transport", "value" => "BREDR" }])
        )
        expect(BlueHydra).to have_received(:send_event).with(
          'blue_hydra',
          hash_including(dimensions: [{ "name" => "transport", "value" => "LE" }])
        )
      end

      # The ordinary success path: we found LE off, turned it on, and that is an
      # info line and nothing more. Notifying here would train people to ignore
      # the event.
      it "stays quiet when a disabled transport was successfully enabled" do
        serve(ok(controller_info(dart_supported, powered_bredr)),
              ok,
              ok(controller_info(dart_supported, powered_bredr_le)))
        mgmt.ensure_transports_enabled

        expect(BlueHydra.logger).to have_received(:info).with(/LE enabled/)
        expect(BlueHydra).not_to have_received(:send_event)
      end

      it "stays quiet when both transports were already enabled" do
        serve(ok(controller_info(dart_supported, powered_bredr_le)),
              ok(controller_info(dart_supported, powered_bredr_le)))
        mgmt.ensure_transports_enabled

        expect(BlueHydra).not_to have_received(:send_event)
      end

      it "reports both transports when neither is usable" do
        powered_only = BlueHydra::Mgmt::SETTING_POWERED
        serve(ok(controller_info(powered_only, powered_only)),
              ok(controller_info(powered_only, powered_only)))
        mgmt.ensure_transports_enabled

        expect(BlueHydra).to have_received(:send_event).with(
          'blue_hydra', hash_including(message: /does not support LE/)
        )
        expect(BlueHydra).to have_received(:send_event).with(
          'blue_hydra', hash_including(message: /does not support BREDR/)
        )
      end
    end

    describe "#enabled_transports" do
      it "is nil until the transports have been determined" do
        expect(mgmt.enabled_transports).to be_nil
      end

      it "names both transports when both are on" do
        serve(ok(controller_info(dart_supported, powered_bredr_le)),
              ok(controller_info(dart_supported, powered_bredr_le)))
        mgmt.ensure_transports_enabled
        expect(mgmt.enabled_transports).to eq(["BREDR", "LE"])
      end

      it "names just the one transport that is on" do
        serve(ok(controller_info(bredr_supported, powered_bredr)),
              ok(controller_info(bredr_supported, powered_bredr)))
        mgmt.ensure_transports_enabled
        expect(mgmt.enabled_transports).to eq(["BREDR"])
      end

      # Empty is meaningful and distinct from nil: determined, and nothing is on.
      it "is empty when no transport is usable" do
        powered_only = BlueHydra::Mgmt::SETTING_POWERED
        serve(ok(controller_info(powered_only, powered_only)),
              ok(controller_info(powered_only, powered_only)))
        mgmt.ensure_transports_enabled
        expect(mgmt.enabled_transports).to eq([])
      end
    end

    it "logs the controller's supported and current settings at startup" do
      # the DART's own numbers, before and after LE comes on
      serve(ok(controller_info(0x004ffeff, 0x00000081)),
            ok,
            ok(controller_info(0x004ffeff, 0x00000281)))
      mgmt.ensure_transports_enabled

      expect(BlueHydra.logger).to have_received(:info).with(/supported settings 0x004ffeff \(POWERED /)
      expect(BlueHydra.logger).to have_received(:info).with(/current settings\s+0x00000081 \(POWERED BREDR\)/)
      expect(BlueHydra.logger).to have_received(:info).with(/discovery type 0x07 \(BREDR\+LE\)/)
    end

    # Best effort, like configure_no_pairing: a controller we cannot interrogate
    # should still be asked to scan rather than not scanned at all.
    it "falls back to asking for everything when the settings read fails" do
      serve(reply(BlueHydra::Mgmt::STATUS_BUSY))

      expect(mgmt.ensure_transports_enabled).to be_nil
      expect(mgmt.discovery_type).to eq(BlueHydra::Mgmt::ADDR_TYPE_ALL)
      expect(BlueHydra.logger).to have_received(:error).with(/could not read controller settings/)
    end

    # A failed re-read is not evidence that the transports are off. Folding it to
    # zero would claim both are dead on a controller that is in fact scanning:
    # two bogus WARN events, and a CUI reading "NO TRANSPORT ENABLED" while
    # devices stream in.
    it "stays undetermined when the re-read fails rather than claiming nothing is enabled" do
      allow(BlueHydra).to receive(:send_event)
      serve(ok(controller_info(dart_supported, powered_bredr_le)), # both already on
            reply(BlueHydra::Mgmt::STATUS_BUSY))                  # re-read fails

      expect(mgmt.ensure_transports_enabled).to be_nil
      expect(mgmt.discovery_type).to eq(BlueHydra::Mgmt::ADDR_TYPE_ALL)
      expect(mgmt.enabled_transports).to be_nil # NOT [], which the CUI reads as "none"
      expect(BlueHydra.logger).to have_received(:error).with(/could not re-read controller settings/)
      expect(BlueHydra).not_to have_received(:send_event)
    end

    it "falls back to asking for everything when a command raises" do
      allow(mgmt).to receive(:read_settings).and_raise(MgmtSocketError, "boom")

      expect(mgmt.ensure_transports_enabled).to be_nil
      expect(mgmt.discovery_type).to eq(BlueHydra::Mgmt::ADDR_TYPE_ALL)
      expect(BlueHydra.logger).to have_received(:error).with(/transport setup failed/)
    end
  end

  describe "#discovery_type" do
    it "asks for everything until the transports have been determined" do
      expect(mgmt.discovery_type).to eq(BlueHydra::Mgmt::ADDR_TYPE_ALL)
    end

    it "maps enabled transports onto the kernel's discovery types" do
      bredr = BlueHydra::Mgmt::SETTING_BREDR
      le    = BlueHydra::Mgmt::SETTING_LE
      expect(mgmt.send(:discovery_type_for, bredr)).to eq(0x01)       # BR/EDR only
      expect(mgmt.send(:discovery_type_for, le)).to eq(0x06)          # LE public + random
      expect(mgmt.send(:discovery_type_for, bredr | le)).to eq(0x07)  # interleaved
    end

    # Returning 0 here would be a silent no-op; a rejected Start Discovery at
    # least names the controller in the log.
    it "still asks for everything (loudly) when no transport is enabled" do
      expect(mgmt.send(:discovery_type_for, BlueHydra::Mgmt::SETTING_POWERED))
        .to eq(BlueHydra::Mgmt::ADDR_TYPE_ALL)
      expect(BlueHydra.logger).to have_received(:error).with(/no usable transport enabled/)
    end
  end

  describe "discovery commands using the derived type" do
    before do
      # BR/EDR-capable only, so nothing needs enabling and no command is issued
      # here - the socket responder below is all about the discovery commands.
      allow(mgmt).to receive(:read_settings).and_return([bredr_supported, powered_bredr])
      mgmt.ensure_transports_enabled # settles on BR/EDR only
    end

    it "start_discovery asks only for the enabled transports" do
      serve(ok)
      expect(mgmt.start_discovery).to eq(BlueHydra::Mgmt::STATUS_SUCCESS)
      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_START_DISCOVERY])
      expect(@received.first[:params].bytes).to eq([BlueHydra::Mgmt::ADDR_TYPE_BREDR_BIT])
    end

    # The kernel answers INVALID_PARAMS when the stop type does not match the
    # type discovery was started with.
    it "stop_discovery reuses the type discovery was started with" do
      serve(ok, ok)
      mgmt.start_discovery
      expect(mgmt.stop_discovery).to eq(BlueHydra::Mgmt::STATUS_SUCCESS)
      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_START_DISCOVERY,
                             BlueHydra::Mgmt::CMD_STOP_DISCOVERY])
      expect(@received.last[:params].bytes).to eq([BlueHydra::Mgmt::ADDR_TYPE_BREDR_BIT])
    end

    it "the reader thread re-arms with the derived type too" do
      allow(mgmt).to receive(:send_command)
      mgmt.send(:dispatch_event, BlueHydra::Mgmt::EV_DISCOVERING,
                [BlueHydra::Mgmt::ADDR_TYPE_ALL, 0].pack("CC"), 0)

      expect(mgmt).to have_received(:send_command).with(
        BlueHydra::Mgmt::CMD_START_DISCOVERY,
        [BlueHydra::Mgmt::ADDR_TYPE_BREDR_BIT].pack("C")
      )
    end

    it "an explicit type still overrides the derived one" do
      serve(ok)
      mgmt.start_discovery(BlueHydra::Mgmt::ADDR_TYPE_ALL)
      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_START_DISCOVERY])
      expect(@received.first[:params].bytes).to eq([BlueHydra::Mgmt::ADDR_TYPE_ALL])
    end

    # The shutdown reset's Set Powered(off) produces this exact event. Answering it
    # restarts discovery on a controller we are shutting down - observed on device
    # 17ms after the power-off, then again from the watchdog 2s later.
    it "the reader thread does not re-arm once we are shutting down" do
      allow(mgmt).to receive(:send_command)
      mgmt.stopping!
      mgmt.send(:dispatch_event, BlueHydra::Mgmt::EV_DISCOVERING,
                [BlueHydra::Mgmt::ADDR_TYPE_ALL, 0].pack("CC"), 0)

      expect(mgmt).not_to have_received(:send_command)
    end

    # the Discovering transition itself must still be recorded, so the
    # scanning-uptime accounting does not end the run mid-window
    it "still tracks the discovery transition while shutting down" do
      allow(mgmt).to receive(:send_command)
      mgmt.instance_variable_set(:@discovering, true)
      mgmt.stopping!
      mgmt.send(:dispatch_event, BlueHydra::Mgmt::EV_DISCOVERING,
                [BlueHydra::Mgmt::ADDR_TYPE_ALL, 0].pack("CC"), 0)

      expect(mgmt.instance_variable_get(:@discovering)).to eq(false)
    end
  end
end

# Re-arming is driven by the Discovering=0 event, which has already been and gone
# when a re-arm is refused, so only a timer can try again.
describe "BlueHydra::Mgmt discovery re-arm watchdog" do
  let(:sock) { instance_double("Socket") }
  let(:mgmt) { BlueHydra::Mgmt.new(0, socket: sock) }

  before do
    allow(sock).to receive(:closed?).and_return(false)
    allow(sock).to receive(:send)
    allow(BlueHydra.logger).to receive(:debug)
  end

  # discovery started, then the kernel stopped it +ago+ seconds back and the
  # re-arm that followed was lost
  def discovery_stopped(ago, suppressed: false, last_rearm_ago: nil)
    mgmt.instance_variable_set(:@discovery_address_type, BlueHydra::Mgmt::ADDR_TYPE_ALL)
    mgmt.instance_variable_set(:@discovery_suppressed, suppressed)
    mgmt.instance_variable_set(:@discovering, false)
    mgmt.instance_variable_set(:@discovering_since, Time.now - ago)
    mgmt.instance_variable_set(:@last_rearm_at, last_rearm_ago && (Time.now - last_rearm_ago))
  end

  def watchdog
    mgmt.send(:rearm_watchdog)
  end

  it "re-arms when discovery has been off past the interval with no stop pending" do
    discovery_stopped(5)
    watchdog
    expect(mgmt.rearm_watchdog_count).to eq(1)
    expect(mgmt.rearm_count).to eq(1)
  end

  it "does not fire during a deliberate connect window" do
    discovery_stopped(30, suppressed: true)
    watchdog
    expect(mgmt.rearm_watchdog_count).to eq(0)
    expect(mgmt.rearm_count).to eq(0)
  end

  # The shutdown reset powers the controller down, which looks exactly like an
  # unexpected stop. Left uninformed, the watchdog spends the shutdown starting
  # discovery on a controller we are turning off.
  it "does not fire once we are shutting down" do
    discovery_stopped(30)
    mgmt.stopping!
    watchdog
    expect(mgmt.rearm_watchdog_count).to eq(0)
    expect(mgmt.rearm_count).to eq(0)
    expect(sock).not_to have_received(:send)
  end

  # nothing resumes after a stop, so the flag must not be clearable by the usual
  # route that clears @discovery_suppressed
  it "stays stopped even after a start_discovery clears the suppression flag" do
    discovery_stopped(30)
    mgmt.stopping!
    mgmt.instance_variable_set(:@discovery_suppressed, false)
    watchdog
    expect(mgmt.rearm_count).to eq(0)
  end

  it "does nothing while discovery is actually running" do
    discovery_stopped(30)
    mgmt.instance_variable_set(:@discovering, true)
    watchdog
    expect(mgmt.rearm_watchdog_count).to eq(0)
  end

  # nothing to restore before the first start_discovery, and firing there would
  # ask a controller that may not even be powered
  it "does nothing before discovery has ever been started" do
    discovery_stopped(30)
    mgmt.instance_variable_set(:@discovery_address_type, nil)
    watchdog
    expect(mgmt.rearm_watchdog_count).to eq(0)
  end

  it "leaves a brief off window alone" do
    discovery_stopped(BlueHydra::Mgmt::WATCHDOG_INTERVAL - 0.5)
    watchdog
    expect(mgmt.rearm_watchdog_count).to eq(0)
  end

  it "leaves a recent re-arm time to work, without counting skips" do
    discovery_stopped(30, last_rearm_ago: 0.1)
    10.times { watchdog }
    expect(mgmt.rearm_watchdog_count).to eq(0)
    expect(mgmt.rearm_skipped_count).to eq(0)
  end

  it "fires again once the interval has passed" do
    discovery_stopped(30, last_rearm_ago: BlueHydra::Mgmt::WATCHDOG_INTERVAL + 0.1)
    watchdog
    expect(mgmt.rearm_watchdog_count).to eq(1)
  end

  it "recovers discovery after a re-arm that was refused" do
    # kernel says discovery stopped; the event-driven re-arm goes out
    mgmt.instance_variable_set(:@discovery_address_type, BlueHydra::Mgmt::ADDR_TYPE_ALL)
    mgmt.send(:dispatch_event, BlueHydra::Mgmt::EV_DISCOVERING,
              [BlueHydra::Mgmt::ADDR_TYPE_ALL, 0].pack("CC"), 0)
    expect(mgmt.rearm_count).to eq(1)
    mgmt.send(:handle_packet, BlueHydra::Mgmt.encode_packet(
      BlueHydra::Mgmt::EV_CMD_COMPLETE, 0,
      [BlueHydra::Mgmt::CMD_START_DISCOVERY, BlueHydra::Mgmt::STATUS_REJECTED].pack("S<C")
    ))

    # no further Discovering event ever arrives, so without the watchdog nothing
    # would try again
    mgmt.instance_variable_set(:@discovering_since, Time.now - 30)
    mgmt.instance_variable_set(:@last_rearm_at,
                              Time.now - (BlueHydra::Mgmt::WATCHDOG_INTERVAL + 0.1))
    watchdog

    expect(mgmt.rearm_watchdog_count).to eq(1)
    expect(mgmt.rearm_count).to eq(2)
  end

  # The reader thread's select timeout.
  describe "the wait for it" do
    def wait
      mgmt.send(:watchdog_wait)
    end

    it "is until the watchdog is due" do
      discovery_stopped(0.5)
      expect(wait).to be_within(0.2).of(BlueHydra::Mgmt::WATCHDOG_INTERVAL - 0.5)
      mgmt.instance_variable_set(:@last_rearm_at, Time.now)
      expect(wait).to be_within(0.2).of(BlueHydra::Mgmt::WATCHDOG_INTERVAL)
    end

    it "never spins once it is due" do
      discovery_stopped(30)
      expect(wait).to eq(BlueHydra::Mgmt::WATCHDOG_MIN_WAIT)
      mgmt.instance_variable_set(:@pending_opcode, BlueHydra::Mgmt::CMD_ADD_DEVICE)
      expect(wait).to eq(BlueHydra::Mgmt::WATCHDOG_BUSY_WAIT)
    end

    it "has no end while the watchdog has nothing to do" do
      discovery_stopped(30, suppressed: true)
      expect(wait).to be_nil
      discovery_stopped(30)
      mgmt.instance_variable_set(:@discovering, true)
      expect(wait).to be_nil
      mgmt.instance_variable_set(:@discovering, false)
      mgmt.instance_variable_set(:@discovery_address_type, nil)
      expect(wait).to be_nil
    end
  end

  it "owes the re-arm, and does not count one, while a command is in flight" do
    discovery_stopped(30)
    mgmt.instance_variable_set(:@pending_opcode, BlueHydra::Mgmt::CMD_ADD_DEVICE)
    watchdog
    expect(mgmt.rearm_watchdog_count).to eq(0)
    expect(mgmt.instance_variable_get(:@rearm_owed)).to be(true)
  end
end

# restart_discovery cannot await its own reply - the reader thread is what
# delivers replies, so blocking there would deadlock. The completion therefore
# arrived with no pending command and was dropped, which is why a refused re-arm
# was invisible. Now it is reported.
describe "BlueHydra::Mgmt re-arm completion reporting" do
  let(:mgmt) { BlueHydra::Mgmt.new(0, socket: instance_double("Socket")) }

  before { allow(BlueHydra.logger).to receive(:debug) }

  # a Command Complete for +opcode+ with +status+, as the kernel sends it
  def completion(opcode, status)
    BlueHydra::Mgmt.encode_packet(
      BlueHydra::Mgmt::EV_CMD_COMPLETE, 0, [opcode, status].pack("S<C")
    )
  end

  def deliver(opcode, status)
    mgmt.send(:handle_packet, completion(opcode, status))
  end

  it "logs the decoded status of an accepted re-arm" do
    deliver(BlueHydra::Mgmt::CMD_START_DISCOVERY, BlueHydra::Mgmt::STATUS_SUCCESS)

    expect(mgmt.rearm_ok_count).to eq(1)
    expect(mgmt.rearm_failed_count).to eq(0)
    expect(BlueHydra.logger).to have_received(:debug)
      .with(/discovery re-arm returned 0x00 \(SUCCESS\)/)
  end

  it "logs and counts a refused re-arm" do
    deliver(BlueHydra::Mgmt::CMD_START_DISCOVERY, BlueHydra::Mgmt::STATUS_REJECTED)

    expect(mgmt.rearm_failed_count).to eq(1)
    expect(mgmt.rearm_ok_count).to eq(0)
    expect(BlueHydra.logger).to have_received(:debug)
      .with(/discovery re-arm returned 0x0b \(REJECTED\).*refused 1/)
  end

  # BUSY is not a refusal. It says discovery was already running when this re-arm
  # landed, so the re-arm was redundant - which is the opposite of the condition
  # the refused tally is there to surface.
  it "counts a BUSY re-arm as accepted, since discovery was already on" do
    deliver(BlueHydra::Mgmt::CMD_START_DISCOVERY, BlueHydra::Mgmt::STATUS_BUSY)

    expect(mgmt.rearm_ok_count).to eq(1)
    expect(mgmt.rearm_failed_count).to eq(0)
    expect(BlueHydra.logger).to have_received(:debug)
      .with(/discovery re-arm returned 0x0a \(BUSY\).*accepted 1, refused 0/)
  end

  it "carries a running tally so the log line stands alone" do
    deliver(BlueHydra::Mgmt::CMD_START_DISCOVERY, BlueHydra::Mgmt::STATUS_SUCCESS)
    deliver(BlueHydra::Mgmt::CMD_START_DISCOVERY, BlueHydra::Mgmt::STATUS_REJECTED)
    deliver(BlueHydra::Mgmt::CMD_START_DISCOVERY, BlueHydra::Mgmt::STATUS_BUSY)

    expect(mgmt.rearm_ok_count).to eq(2)
    expect(mgmt.rearm_failed_count).to eq(1)
    expect(BlueHydra.logger).to have_received(:debug).with(/accepted 2, refused 1/)
  end

  # a completion someone IS waiting for must go to that caller untouched, not be
  # mistaken for an unawaited re-arm
  it "does not report a completion a caller is waiting for" do
    mgmt.instance_variable_set(:@pending_opcode, BlueHydra::Mgmt::CMD_START_DISCOVERY)
    deliver(BlueHydra::Mgmt::CMD_START_DISCOVERY, BlueHydra::Mgmt::STATUS_SUCCESS)

    expect(mgmt.rearm_ok_count).to eq(0)
    expect(mgmt.rearm_failed_count).to eq(0)
    expect(mgmt.instance_variable_get(:@response)).not_to be_nil
  end

  # other commands are never fired and forgotten, so an unawaited one of those is
  # a late reply to a timed-out call and stays silent
  it "stays quiet about unawaited completions for other commands" do
    deliver(BlueHydra::Mgmt::CMD_STOP_DISCOVERY, BlueHydra::Mgmt::STATUS_BUSY)
    deliver(BlueHydra::Mgmt::CMD_ADD_DEVICE, BlueHydra::Mgmt::STATUS_REJECTED)

    expect(mgmt.rearm_ok_count).to eq(0)
    expect(mgmt.rearm_failed_count).to eq(0)
    expect(BlueHydra.logger).not_to have_received(:debug).with(/re-arm returned/)
  end

  it "still dispatches non-completion events normally" do
    mgmt.send(:handle_packet, BlueHydra::Mgmt.encode_packet(
      BlueHydra::Mgmt::EV_DEVICE_CONNECTED, 0,
      BlueHydra::Mgmt.pack_address("AA:BB:CC:DD:EE:FF") + ("\x00" * 9).b
    ))
    expect(mgmt.connection_events.pop).to include(type: :connected, address: "AA:BB:CC:DD:EE:FF")
  end
end

# The control socket receives events for every controller. A multi-controller
# host (internal adapter plus a dongle) must not act on the other one's events.
describe BlueHydra::Mgmt, "events from another controller" do
  let(:mgmt) { BlueHydra::Mgmt.new(0, socket: instance_double("Socket")) }
  let(:addr) { "AA:BB:CC:DD:EE:FF" }
  let(:conn) { BlueHydra::Mgmt.pack_address(addr) + [BlueHydra::Mgmt::LE_PUBLIC].pack("C") }
  let(:calls) { [] }

  before do
    allow(mgmt).to receive(:send_command)
    mgmt.on_device_connected = ->(address) { calls << address }
  end

  def event(code, index, params)
    mgmt.send(:handle_packet, BlueHydra::Mgmt.encode_packet(code, index, params))
  end

  it "ignores Discovering: no re-arm" do
    event(BlueHydra::Mgmt::EV_DISCOVERING, 1, [BlueHydra::Mgmt::ADDR_TYPE_ALL, 0].pack("CC"))

    expect(mgmt).not_to have_received(:send_command)
    expect(mgmt.rearm_count).to eq(0)
  end

  it "acts on Discovering for its own index" do
    event(BlueHydra::Mgmt::EV_DISCOVERING, 0, [BlueHydra::Mgmt::ADDR_TYPE_ALL, 0].pack("CC"))

    expect(mgmt).to have_received(:send_command).with(BlueHydra::Mgmt::CMD_START_DISCOVERY, anything)
  end

  it "ignores Device Connected: no link_up, no connection event, no callback" do
    event(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, 1, conn)

    expect(mgmt.link_up?(addr)).to be_nil
    expect(mgmt.connection_events).to be_empty
    expect(calls).to be_empty
  end

  it "handles Device Connected for its own index" do
    event(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, 0, conn)

    expect(mgmt.link_up?(addr)).not_to be_nil
    expect(mgmt.connection_events.pop).to include(type: :connected, address: addr)
    expect(calls).to eq([addr])
  end

  it "ignores Device Disconnected: the link stays up, nothing queued" do
    event(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, 0, conn)
    mgmt.connection_events.pop
    event(BlueHydra::Mgmt::EV_DEVICE_DISCONNECTED, 1, conn)

    expect(mgmt.link_up?(addr)).not_to be_nil
    expect(mgmt.connection_events).to be_empty
  end

  it "handles Device Disconnected for its own index" do
    event(BlueHydra::Mgmt::EV_DEVICE_CONNECTED, 0, conn)
    mgmt.connection_events.pop
    event(BlueHydra::Mgmt::EV_DEVICE_DISCONNECTED, 0, conn)

    expect(mgmt.link_up?(addr)).to be_nil
    expect(mgmt.connection_events.pop).to include(type: :disconnected, address: addr)
  end

  it "ignores Connect Failed: nothing queued" do
    event(BlueHydra::Mgmt::EV_CONNECT_FAILED, 1, conn + "\x00".b)

    expect(mgmt.connection_events).to be_empty
    expect(calls).to be_empty
  end

  it "handles Connect Failed for its own index" do
    event(BlueHydra::Mgmt::EV_CONNECT_FAILED, 0, conn + "\x00".b)

    expect(mgmt.connection_events.pop).to include(type: :failed, address: addr)
  end

  {
    "PIN Code Request"        => [:EV_PIN_CODE_REQUEST,     :CMD_PIN_CODE_NEG_REPLY],
    "User Confirm Request"    => [:EV_USER_CONFIRM_REQUEST, :CMD_USER_CONFIRM_NEG_REPLY],
    "User Passkey Request"    => [:EV_USER_PASSKEY_REQUEST, :CMD_USER_PASSKEY_NEG_REPLY]
  }.each do |label, (ev, cmd)|
    it "ignores #{label}: no negative reply" do
      event(BlueHydra::Mgmt.const_get(ev), 1, conn)

      expect(mgmt).not_to have_received(:send_command)
    end

    it "rejects #{label} for its own index" do
      event(BlueHydra::Mgmt.const_get(ev), 0, conn)

      expect(mgmt).to have_received(:send_command).with(BlueHydra::Mgmt.const_get(cmd), conn)
    end
  end
end

describe "BlueHydra::Mgmt.random_static_address" do
  # Feature: controller-presence, Property 2: random static addresses are
  # valid static addresses
  #
  # Every address has the two most significant bits set and its other 46
  # bits neither all 0 nor all 1 (Core Vol 6 Part B 1.3.2.1), which is what
  # the kernel's Set Static Address checks, and it round-trips through
  # pack_address and parse_address. Each case is a fresh SecureRandom draw;
  # a failing address is printed.
  it "Property 2: always returns a valid static random address" do
    property_of { range(0, 1) }.check(300) { |_|
      address = BlueHydra::Mgmt.random_static_address
      bytes = address.split(":").map { |b| b.to_i(16) }
      rest = [bytes[0] & 0x3F, *bytes[1..]]

      expect(address).to match(/\A\h\h(:\h\h){5}\z/), address
      expect(bytes[0] & 0xC0).to eq(0xC0), address
      expect(rest.all?(&:zero?)).to be(false), address
      expect(rest == [0x3F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]).to be(false), address
      expect(BlueHydra::Mgmt.parse_address(BlueHydra::Mgmt.pack_address(address))).to eq(address), address
    }
  end
end
