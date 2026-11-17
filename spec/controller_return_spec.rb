require 'spec_helper'
require 'timeout'

# A controller reset can take hciN off the bus for tens of seconds (about 19 s
# measured on a device, from the reset to firmware loaded). While it is gone
# every mgmt command for the index answers INVALID_INDEX, and bin/rfkill-reset
# exits 187 with no output because the device is not in `rfkill list`. The
# kernel sends Index Added once the controller finishes setup again, and the
# controller that comes back is a new kernel device: it powers itself off
# unless told to stay on, and a dual-mode one starts with LE disabled.
#
# rfkill-reset never runs here: BlueHydra::Command.execute3 is stubbed in every
# example, and the kernel end of the control socket is a socket pair.
describe "BlueHydra::Mgmt waiting for an absent controller" do
  let(:pair)   { Socket.pair(:UNIX, :SOCK_DGRAM, 0) }
  let(:ours)   { pair[0] }
  let(:kernel) { pair[1] }
  let(:mgmt)   { BlueHydra::Mgmt.new(0, socket: ours, wait_for_controller: true) }

  let(:dual_mode_supported) { 0x004ffeff }
  let(:powered_bredr)       { BlueHydra::Mgmt::SETTING_POWERED | BlueHydra::Mgmt::SETTING_BREDR }
  let(:powered_bredr_le)    { powered_bredr | BlueHydra::Mgmt::SETTING_LE }
  let(:link_address)        { "02:00:00:00:00:01" }

  before do
    %i[debug info warn error].each { |level| allow(BlueHydra.logger).to receive(level) }
    allow(BlueHydra).to receive(:send_event)
    allow(BlueHydra::Command).to receive(:execute3).and_return({ exit_code: 0 })
    # The reader thread re-arms discovery once it has been off for 2 s. These
    # examples script every command the kernel end sees, so a re-arm landing on
    # a slow run would shift the script.
    allow(mgmt).to receive(:rearm_watchdog)
  end

  after do
    mgmt.close rescue nil
    @kernel_thread&.kill
  end

  # Read Controller Information response body: bdaddr(6), version(1),
  # manufacturer(2), supported_settings(4), current_settings(4), then data
  # Mgmt does not read.
  def controller_info(supported, current)
    BlueHydra::Mgmt.pack_address("AA:BB:CC:DD:EE:FF") +
      [0x0c].pack("C") +
      [0x000f].pack("S<") +
      [supported].pack("V") +
      [current].pack("V") +
      ("\x00" * 6).b
  end

  def receive_command
    opcode, _index, params = BlueHydra::Mgmt.decode_packet(kernel.recv(4096))
    @received << { opcode: opcode, params: params }
    opcode
  end

  def reply(event, opcode, status, extra = "")
    body = [opcode, status].pack("S<C") + extra.b
    kernel.send(BlueHydra::Mgmt.encode_packet(event, 0, body), 0)
  end

  def send_index_added_packet(index)
    kernel.send(BlueHydra::Mgmt.encode_packet(BlueHydra::Mgmt::EV_INDEX_ADDED, index, ""), 0)
  end

  # Kernel steps for run_kernel.

  # Read one command and answer it with Command Complete.
  def answer(status, extra = "")
    -> { reply(BlueHydra::Mgmt::EV_CMD_COMPLETE, receive_command, status, extra) }
  end

  # Read one command and answer it the way the kernel does for an index with
  # no controller: Command Status with INVALID_INDEX.
  def answer_absent
    -> { reply(BlueHydra::Mgmt::EV_CMD_STATUS, receive_command, BlueHydra::Mgmt::STATUS_INVALID_INDEX) }
  end

  # Read one command, announce Index Added, and only then answer the command
  # INVALID_INDEX: the controller finished setup while the read was in flight.
  def answer_absent_after_index_added
    lambda do
      opcode = receive_command
      send_index_added_packet(0)
      reply(BlueHydra::Mgmt::EV_CMD_STATUS, opcode, BlueHydra::Mgmt::STATUS_INVALID_INDEX)
    end
  end

  # Announce Index Added without reading anything.
  def send_index_added(index = 0)
    -> { send_index_added_packet(index) }
  end

  # Run the steps in order on one thread, recording every command received.
  def run_kernel(*steps)
    @received = []
    kernel
    @kernel_thread = Thread.new { steps.each(&:call) }
  end

  def opcodes
    @kernel_thread.join(3)
    @received.map { |r| r[:opcode] }
  end

  def params_of(opcode)
    @received.select { |r| r[:opcode] == opcode }.map { |r| r[:params].bytes }
  end

  # The comes-back examples block only until the reader thread sees Index
  # Added, so a wake-up that never comes fails here in 3 s instead of waiting
  # out CONTROLLER_RETURN_TIMEOUT.
  def within_three_seconds(&block)
    Timeout.timeout(3, &block)
  end

  def must_not_wait_for_index_added
    allow(mgmt).to receive(:wait_for_index_added).and_raise(RuntimeError, "unexpected wait for Index Added")
  end

  def skip_settings_reapply
    allow(mgmt).to receive(:ensure_transports_enabled)
    allow(mgmt).to receive(:configure_no_pairing)
  end

  def seed_link_up(address)
    params = BlueHydra::Mgmt.pack_address(address) + "\x01".b + ("\x00" * 8).b
    mgmt.send(:dispatch_event, BlueHydra::Mgmt::EV_DEVICE_CONNECTED, params)
  end

  # Every wait for Index Added times out at once: the stubbed clock moves on
  # by the time the wait was given, after running +before_each_wait+ if one
  # is given. @waits records each wait's length, so an example can count them.
  #
  # A run that never stops waiting raises after five waits instead of
  # spinning. Timeout cannot end that spin when it happens inside an ensure
  # that sends another command (connect_phase's), so without the limit the
  # example would hang rather than fail.
  def time_out_every_wait(&before_each_wait)
    @now   = 0.0
    @waits = []
    allow(mgmt).to receive(:monotonic_now) { @now }
    allow(mgmt).to receive(:wait_for_index_added) do |_seen, remaining|
      raise "still waiting for Index Added after #{@waits.size} waits" if @waits.size >= 5
      before_each_wait&.call
      @waits << remaining
      @now += remaining
      nil
    end
  end

  # run_kernel, then answer every further command INVALID_INDEX. A run that
  # starts more waits than expected still finishes, and then fails on its
  # wait count rather than on an unanswered command.
  def run_kernel_then_answer_absent(*steps)
    run_kernel(*steps, -> { loop { answer_absent.call } })
  end

  # The opcodes received so far. No join, because the kernel thread of
  # run_kernel_then_answer_absent never ends. Each command is recorded before
  # it is answered, so every command the code got an answer to is here.
  def commands_received
    @received.map { |r| r[:opcode] }
  end

  # Hand a kernel event straight to the packet handler. It runs on this
  # thread, so the stubbed clock reads the example's @now.
  def kernel_event(event, index = 0)
    mgmt.send(:handle_packet, BlueHydra::Mgmt.encode_packet(event, index, ""))
  end

  describe "when the controller comes back within the window" do
    it "waits for Index Added, powers the controller on, re-applies transports and pairing settings, " \
       "then retries the command" do
      seed_link_up(link_address)
      expect(mgmt.link_up?(link_address)).to be_a(Float)
      success = BlueHydra::Mgmt::STATUS_SUCCESS
      run_kernel(answer_absent,                                                   # Start Discovery
                 answer_absent,                                                   # Read Controller Information
                 send_index_added,
                 answer(success, controller_info(dual_mode_supported, powered_bredr)), # confirming read
                 answer(success),                                                 # Set Powered
                 answer(success, controller_info(dual_mode_supported, powered_bredr)), # transport read
                 answer(success),                                                 # Set LE
                 answer(success, controller_info(dual_mode_supported, powered_bredr_le)), # re-read
                 answer(success),                                                 # Set Bondable
                 answer(success),                                                 # Set IO Capability
                 answer(success))                                                 # Start Discovery retry

      expect(within_three_seconds { mgmt.start_discovery }).to eq(success)

      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_START_DISCOVERY,
                             BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                             BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                             BlueHydra::Mgmt::CMD_SET_POWERED,
                             BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                             BlueHydra::Mgmt::CMD_SET_LE,
                             BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                             BlueHydra::Mgmt::CMD_SET_BONDABLE,
                             BlueHydra::Mgmt::CMD_SET_IO_CAPABILITY,
                             BlueHydra::Mgmt::CMD_START_DISCOVERY])
      expect(params_of(BlueHydra::Mgmt::CMD_SET_POWERED)).to eq([[0x01]])
      expect(params_of(BlueHydra::Mgmt::CMD_SET_LE)).to eq([[0x01]])
      expect(params_of(BlueHydra::Mgmt::CMD_SET_BONDABLE)).to eq([[0x00]])
      expect(params_of(BlueHydra::Mgmt::CMD_SET_IO_CAPABILITY)).to eq([[BlueHydra::Mgmt::IO_CAP_NO_INPUT_NO_OUTPUT]])
      expect(params_of(BlueHydra::Mgmt::CMD_START_DISCOVERY)).to eq([[0x07], [0x07]])

      expect(BlueHydra::Command).not_to have_received(:execute3)
      expect(BlueHydra.logger).to have_received(:warn).with(/hci0 is absent, waiting up to 60s/)
      expect(BlueHydra.logger).to have_received(:info).with(/hci0 came back after \d+\.\ds/)
      expect(mgmt.link_up?(link_address)).to be_nil
      expect(mgmt.instance_variable_get(:@link_up)).to be_empty
      expect(BlueHydra).not_to have_received(:send_event)
    end

    it "does not miss an Index Added that arrives while the confirming read is in flight" do
      skip_settings_reapply
      success = BlueHydra::Mgmt::STATUS_SUCCESS
      run_kernel(answer_absent,                                                   # Start Discovery
                 answer_absent_after_index_added,                                 # Read Controller Information
                 answer(success, controller_info(dual_mode_supported, powered_bredr_le)),
                 answer(success),                                                 # Set Powered
                 answer(success))                                                 # Start Discovery retry

      expect(within_three_seconds { mgmt.start_discovery }).to eq(success)
      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_START_DISCOVERY,
                             BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                             BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                             BlueHydra::Mgmt::CMD_SET_POWERED,
                             BlueHydra::Mgmt::CMD_START_DISCOVERY])
    end

    it "waits when rfkill-reset exits 187 because the controller is not in rfkill list" do
      skip_settings_reapply
      allow(BlueHydra::Command).to receive(:execute3).and_return({ exit_code: 187 })
      success = BlueHydra::Mgmt::STATUS_SUCCESS
      run_kernel(answer(BlueHydra::Mgmt::STATUS_NOT_POWERED),                    # Start Discovery
                 answer_absent,                                                   # Read Controller Information
                 send_index_added,
                 answer(success, controller_info(dual_mode_supported, powered_bredr_le)),
                 answer(success),                                                 # Set Powered
                 answer(success))                                                 # Start Discovery retry

      expect(within_three_seconds { mgmt.start_discovery }).to eq(success)
      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_START_DISCOVERY,
                             BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                             BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                             BlueHydra::Mgmt::CMD_SET_POWERED,
                             BlueHydra::Mgmt::CMD_START_DISCOVERY])
      expect(BlueHydra::Command).to have_received(:execute3).with(%r{bin/rfkill-reset hci0\z}, 45).once
      expect(BlueHydra.logger).to have_received(:warn).with(/no hci0 in rfkill list, the controller is absent/)
    end

    it "counts Index Added only for its own controller index" do
      mgmt.send(:handle_packet, BlueHydra::Mgmt.encode_packet(BlueHydra::Mgmt::EV_INDEX_ADDED, 1, ""))
      expect(mgmt.instance_variable_get(:@index_added_count)).to eq(0)

      mgmt.send(:handle_packet, BlueHydra::Mgmt.encode_packet(BlueHydra::Mgmt::EV_INDEX_ADDED, 0, ""))
      expect(mgmt.instance_variable_get(:@index_added_count)).to eq(1)
    end

    it "reports a second not-ready answer during the recovery to it instead of starting another recovery" do
      skip_settings_reapply
      success = BlueHydra::Mgmt::STATUS_SUCCESS
      run_kernel(answer_absent,                                                   # Start Discovery
                 answer_absent,                                                   # Read Controller Information
                 send_index_added,
                 answer(success, controller_info(dual_mode_supported, powered_bredr_le)),
                 answer(BlueHydra::Mgmt::STATUS_RFKILLED),                        # Set Powered
                 answer(BlueHydra::Mgmt::STATUS_NOT_POWERED))                     # Start Discovery retry

      expect { within_three_seconds { mgmt.start_discovery } }.to raise_error(BluezNotReadyError) { |error|
        expect(error).not_to be_a(ControllerAbsentError)
      }
      expect(BlueHydra::Command).not_to have_received(:execute3)
      expect(BlueHydra.logger).to have_received(:error).with(/power on of hci0 after it came back failed.*RFKILLED/)
    end
  end

  describe "when the controller never comes back" do
    it "raises ControllerAbsentError at the deadline without powering anything on" do
      must_not_wait_for_index_added
      allow(mgmt).to receive(:monotonic_now).and_return(0.0, 61.0)
      run_kernel(answer_absent,  # Start Discovery
                 answer_absent)  # Read Controller Information

      expect { within_three_seconds { mgmt.start_discovery } }.to raise_error(ControllerAbsentError) { |error|
        expect(error).to be_a(BluezNotReadyError)
        expect(error.absent_seconds).to eq(61.0)
      }
      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_START_DISCOVERY, BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
    end

    it "re-reads the controller after each wake and waits only for the time left" do
      allow(mgmt).to receive(:monotonic_now).and_return(0.0, 10.0, 61.0)
      allow(mgmt).to receive(:wait_for_index_added).and_return(nil)
      run_kernel(answer_absent,  # Start Discovery
                 answer_absent,  # Read Controller Information
                 answer_absent)  # Read Controller Information after the wake

      expect { within_three_seconds { mgmt.start_discovery } }.to raise_error(ControllerAbsentError)
      expect(mgmt).to have_received(:wait_for_index_added).with(0, 50.0).once
      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_START_DISCOVERY,
                             BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                             BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
    end
  end

  describe "when the controller is present" do
    it "retries once right after rfkill recovers a present controller, with no wait" do
      must_not_wait_for_index_added
      run_kernel(answer(BlueHydra::Mgmt::STATUS_NOT_POWERED),
                 answer(BlueHydra::Mgmt::STATUS_SUCCESS))

      expect(within_three_seconds { mgmt.start_discovery }).to eq(BlueHydra::Mgmt::STATUS_SUCCESS)
      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_START_DISCOVERY, BlueHydra::Mgmt::CMD_START_DISCOVERY])
      expect(BlueHydra::Command).to have_received(:execute3).once
    end

    it "raises BluezNotReadyError, not ControllerAbsentError, when rfkill recovery fails on a present controller" do
      must_not_wait_for_index_added
      allow(BlueHydra::Command).to receive(:execute3)
        .and_return({ stdout: "Unable to automagically fix", exit_code: 0 })
      run_kernel(answer(BlueHydra::Mgmt::STATUS_RFKILLED))

      expect { within_three_seconds { mgmt.start_discovery } }.to raise_error(BluezNotReadyError) { |error|
        expect(error).not_to be_a(ControllerAbsentError)
      }
      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_START_DISCOVERY])
    end

    it "does not wait once shutdown has started" do
      must_not_wait_for_index_added
      allow(mgmt).to receive(:rfkill_recover).and_return(true)
      mgmt.stopping!
      run_kernel(answer_absent, answer_absent)

      expect { within_three_seconds { mgmt.start_discovery } }.to raise_error(BluezNotReadyError) { |error|
        expect(error).not_to be_a(ControllerAbsentError)
      }
      expect(mgmt).to have_received(:rfkill_recover).once
      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_START_DISCOVERY, BlueHydra::Mgmt::CMD_START_DISCOVERY])
    end
  end

  # One absence costs one wait. Once it has timed out the process is on its
  # way to the FATAL, so nothing may log the error and carry on, and nothing
  # may start a second wait.
  describe "after a wait has timed out" do
    it "fails a later command at once, with no second wait, counting from the start of the wait that timed out" do
      time_out_every_wait
      run_kernel_then_answer_absent

      expect { within_three_seconds { mgmt.start_discovery } }
        .to raise_error(ControllerAbsentError, "controller absent for 60.0s")
      @now += 5.0
      expect { within_three_seconds { mgmt.stop_discovery } }
        .to raise_error(ControllerAbsentError, "controller absent for 65.0s")

      expect(@waits).to eq([60.0])
      expect(commands_received).to eq([BlueHydra::Mgmt::CMD_START_DISCOVERY,
                                       BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                                       BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                                       BlueHydra::Mgmt::CMD_STOP_DISCOVERY])
    end

    it "runs no rfkill-reset for a later NOT_POWERED answer once a wait has timed out" do
      time_out_every_wait
      run_kernel_then_answer_absent(answer_absent,                            # Start Discovery
                                    answer_absent,                            # Read Controller Information
                                    answer_absent,                            # Read Controller Information
                                    answer(BlueHydra::Mgmt::STATUS_NOT_POWERED)) # Stop Discovery

      expect { within_three_seconds { mgmt.start_discovery } }.to raise_error(ControllerAbsentError)
      expect { within_three_seconds { mgmt.stop_discovery } }.to raise_error(ControllerAbsentError)

      expect(BlueHydra::Command).not_to have_received(:execute3)
      expect(@waits).to eq([60.0])
    end

    it "lets a timed-out wait through ensure_transports_enabled instead of falling back" do
      allow(mgmt).to receive(:read_settings).and_raise(ControllerAbsentError.new(60.0))

      expect { mgmt.ensure_transports_enabled }.to raise_error(ControllerAbsentError)
      expect(BlueHydra.logger).not_to have_received(:error).with(/transport setup failed/)
    end

    it "still falls back in ensure_transports_enabled when rfkill-reset fails on a present controller" do
      allow(mgmt).to receive(:read_settings).and_raise(BluezNotReadyError)

      expect(mgmt.ensure_transports_enabled).to be_nil
      expect(mgmt.discovery_type).to eq(BlueHydra::Mgmt::ADDR_TYPE_ALL)
      expect(BlueHydra.logger).to have_received(:error).with(/transport setup failed on hci0/)
    end

    it "lets a timed-out wait through configure_no_pairing" do
      allow(mgmt).to receive(:set_bondable).and_raise(ControllerAbsentError.new(60.0))

      expect { mgmt.configure_no_pairing }.to raise_error(ControllerAbsentError)
      expect(BlueHydra.logger).not_to have_received(:error).with(/configure_no_pairing failed/)
    end

    it "still logs and carries on in configure_no_pairing when rfkill-reset fails on a present controller" do
      allow(mgmt).to receive(:set_bondable).and_raise(BluezNotReadyError)

      expect { mgmt.configure_no_pairing }.not_to raise_error
      expect(BlueHydra.logger).to have_received(:error).with(/configure_no_pairing failed/)
    end

    # The real Runner methods on the discovery thread's paths, over the
    # scripted kernel, with the clock read at the FATAL.
    describe "in the Runner" do
      let(:runner)  { BlueHydra::Runner.new }
      let(:address) { "02:00:00:00:00:0A" }

      before do
        @saved_config = BlueHydra.config.dup
        allow(BlueHydra.logger).to receive(:fatal)
        time_out_every_wait
      end

      after do
        BlueHydra.config.replace(@saved_config)
        runner.discovery_thread&.kill
        BlueHydra::ConnectTracker.forget(address)
      end

      def track(address)
        runner.auto_connect_list = {
          address => { address_type: BlueHydra::Mgmt::LE_PUBLIC, added_at: Time.now, connected: false }
        }
      end

      # Kernel step: read Stop Discovery, report the tracked device
      # disconnected, then answer SUCCESS. The reader queues the event before
      # it delivers the reply, so the phase's first pass finds it.
      def stop_answered_after_disconnect
        lambda do
          opcode = receive_command
          params = BlueHydra::Mgmt.pack_address(address) + [BlueHydra::Mgmt::LE_PUBLIC, 0x08].pack("CC")
          kernel.send(BlueHydra::Mgmt.encode_packet(BlueHydra::Mgmt::EV_DEVICE_DISCONNECTED, 0, params), 0)
          reply(BlueHydra::Mgmt::EV_CMD_COMPLETE, opcode, BlueHydra::Mgmt::STATUS_SUCCESS)
        end
      end

      def connect_phase_within_five_seconds
        Timeout.timeout(5) { runner.connect_phase }
      end

      def expect_nothing_logged_and_swallowed
        expect(BlueHydra.logger).not_to have_received(:error)
          .with(/stop discovery before connect failed|failed to resume discovery/)
      end

      it "goes to the FATAL the moment the wait times out when the controller is absent at thread start" do
        BlueHydra.config["gatt_scan"] = false
        runner.info_scan_queue = Queue.new
        runner.l2ping_queue    = Queue.new
        allow(BlueHydra::Mgmt).to receive(:new).and_return(mgmt)
        allow(BlueHydra::HciCommand).to receive(:new).and_return(instance_double(BlueHydra::HciCommand, start: nil))
        allow(BlueHydra::L2Ping).to receive(:new).and_return(instance_double(BlueHydra::L2Ping))
        allow(BlueHydra::LeConnect).to receive(:new).and_return(instance_double(BlueHydra::LeConnect))
        allow(runner).to receive(:sleep) { |seconds| @now += seconds }
        # exit on the discovery thread would end the spec process; record it
        # and end only that thread.
        @exits = []
        allow(runner).to receive(:exit) do |status|
          @exits << [status, @now]
          Thread.current.kill
        end
        run_kernel_then_answer_absent

        runner.start_discovery_thread
        expect(runner.discovery_thread.join(5)).not_to be_nil

        expect(commands_received).to eq([BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                                         BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                                         BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
        expect(@waits).to eq([60.0])
        expect(@exits).to eq([[1, 60.0]])
        expect(BlueHydra.logger).to have_received(:fatal)
          .with(/\Ahci0 has been absent for 60s and did not come back/).once
        expect(BlueHydra).to have_received(:send_event)
          .with('blue_hydra', hash_including(key: 'blue_hydra_bluez_error', severity: 'FATAL')).once
        expect(BlueHydra).not_to have_received(:send_event)
          .with('blue_hydra', hash_including(key: 'blue_hydra_discovery_thread_error'))
      end

      it "ends the connect phase the moment the wait for Stop Discovery times out, " \
         "and its closing Start Discovery fails at once" do
        # The phase must end before its loop; a zero budget keeps a run that
        # does not end quick.
        stub_const("BlueHydra::Runner::DISCOVERY_OFF_BUDGET", 0)
        runner.mgmt = mgmt
        track(address)
        run_kernel_then_answer_absent

        error = nil
        expect { connect_phase_within_five_seconds }
          .to raise_error(ControllerAbsentError, "controller absent for 60.0s") { |e| error = e }

        expect(commands_received).to eq([BlueHydra::Mgmt::CMD_STOP_DISCOVERY,
                                         BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                                         BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                                         BlueHydra::Mgmt::CMD_START_DISCOVERY])
        expect(@waits).to eq([60.0])
        expect_nothing_logged_and_swallowed

        expect { runner.bluez_not_ready_fatal(error) }
          .to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
        expect(BlueHydra.logger).to have_received(:fatal).with(/absent for 60s/)
      end

      it "ends the connect phase after one wait when Remove Device is the first to find the controller absent" do
        runner.mgmt = mgmt
        track(address)
        run_kernel_then_answer_absent(stop_answered_after_disconnect)

        expect { connect_phase_within_five_seconds }
          .to raise_error(ControllerAbsentError, "controller absent for 60.0s")

        expect(commands_received).to eq([BlueHydra::Mgmt::CMD_STOP_DISCOVERY,
                                         BlueHydra::Mgmt::CMD_REMOVE_DEVICE,
                                         BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                                         BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                                         BlueHydra::Mgmt::CMD_START_DISCOVERY])
        expect(@waits).to eq([60.0])
        expect_nothing_logged_and_swallowed
        expect(runner.auto_connect_list).to be_empty
      end

      it "lets a timed-out wait in the connect phase's closing Start Discovery reach the FATAL" do
        runner.mgmt = mgmt
        track(address)
        run_kernel_then_answer_absent(stop_answered_after_disconnect,
                                      answer(BlueHydra::Mgmt::STATUS_SUCCESS)) # Remove Device

        expect { connect_phase_within_five_seconds }
          .to raise_error(ControllerAbsentError, "controller absent for 60.0s")

        expect(commands_received).to eq([BlueHydra::Mgmt::CMD_STOP_DISCOVERY,
                                         BlueHydra::Mgmt::CMD_REMOVE_DEVICE,
                                         BlueHydra::Mgmt::CMD_START_DISCOVERY,
                                         BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                                         BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
        expect(@waits).to eq([60.0])
      end

      it "still logs and carries on when Stop Discovery before a connect fails for another reason, " \
         "rfkill failing on a present controller included" do
        runner.mgmt = instance_double(BlueHydra::Mgmt)
        allow(runner.mgmt).to receive(:stop_discovery).and_raise(BluezNotReadyError)

        expect { runner.disable_scan_before_connect }.not_to raise_error
        expect(BlueHydra.logger).to have_received(:error).with(/mgmt stop discovery before connect failed/)
      end

      it "still logs and carries on when resuming discovery after a connect phase fails for another reason" do
        runner.mgmt = instance_double(BlueHydra::Mgmt)
        allow(runner.mgmt).to receive(:start_discovery).and_raise(BluezNotReadyError)

        expect { runner.resume_discovery_after_connects }.not_to raise_error
        expect(BlueHydra.logger).to have_received(:error).with(/failed to resume discovery after connect phase/)
      end
    end
  end

  describe "when the kernel announced the removal" do
    before do
      time_out_every_wait
      run_kernel_then_answer_absent
    end

    it "counts the wait from the kernel's Index Removed, so it ends 60 s after the controller went away" do
      kernel_event(BlueHydra::Mgmt::EV_INDEX_REMOVED)
      @now = 20.0

      expect { within_three_seconds { mgmt.start_discovery } }
        .to raise_error(ControllerAbsentError, "controller absent for 60.0s")
      expect(@waits).to eq([40.0])
      expect(BlueHydra.logger).to have_received(:warn)
        .with(/hci0 is absent \(removed 20\.0s ago\), waiting up to 40s more/)
    end

    it "gives up after one confirming read when the controller was removed more than 60 s before the command" do
      kernel_event(BlueHydra::Mgmt::EV_INDEX_REMOVED)
      @now = 70.0

      expect { within_three_seconds { mgmt.start_discovery } }
        .to raise_error(ControllerAbsentError, "controller absent for 70.0s")
      expect(@waits).to eq([])
      expect(commands_received).to eq([BlueHydra::Mgmt::CMD_START_DISCOVERY,
                                       BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
    end

    it "ignores an Index Removed for another controller index" do
      kernel_event(BlueHydra::Mgmt::EV_INDEX_REMOVED, 1)
      @now = 20.0

      expect { within_three_seconds { mgmt.start_discovery } }
        .to raise_error(ControllerAbsentError, "controller absent for 60.0s")
      expect(@waits).to eq([60.0])
    end

    it "forgets the removal once Index Added follows it" do
      kernel_event(BlueHydra::Mgmt::EV_INDEX_REMOVED)
      @now = 5.0
      kernel_event(BlueHydra::Mgmt::EV_INDEX_ADDED)
      @now = 100.0

      expect { within_three_seconds { mgmt.start_discovery } }
        .to raise_error(ControllerAbsentError, "controller absent for 60.0s")
      expect(@waits).to eq([60.0])
    end
  end

  describe "discovery re-arms while the controller is gone" do
    # The real watchdog, past the stub the outer before installs for the
    # reader thread's own calls, so nothing re-arms asynchronously.
    def run_watchdog
      BlueHydra::Mgmt.instance_method(:rearm_watchdog).bind(mgmt).call
    end

    it "sends no discovery re-arm while it waits for the controller, from the watchdog or the Discovering event" do
      # Discovery off for 10 s, so the watchdog would re-arm.
      mgmt.instance_variable_set(:@discovering_since, Time.now - 10)
      time_out_every_wait do
        # The watchdog first, because the Discovering event resets
        # @discovering_since.
        run_watchdog
        mgmt.send(:dispatch_event, BlueHydra::Mgmt::EV_DISCOVERING, [0x07, 0x00].pack("CC"))
      end
      run_kernel_then_answer_absent

      expect { within_three_seconds { mgmt.start_discovery } }.to raise_error(ControllerAbsentError)
      expect([mgmt.rearm_count, mgmt.rearm_watchdog_count, mgmt.rearm_skipped_count]).to eq([0, 0, 0])
      expect(commands_received).to eq([BlueHydra::Mgmt::CMD_START_DISCOVERY,
                                       BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                                       BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
    end

    it "sends no discovery re-arm between the kernel's Index Removed and Index Added for its controller" do
      expect(mgmt.send(:rearm_discovery?)).to be(true)
      kernel_event(BlueHydra::Mgmt::EV_INDEX_REMOVED, 1)
      expect(mgmt.send(:rearm_discovery?)).to be(true)
      kernel_event(BlueHydra::Mgmt::EV_INDEX_REMOVED)
      expect(mgmt.send(:rearm_discovery?)).to be(false)
      kernel_event(BlueHydra::Mgmt::EV_INDEX_ADDED)
      expect(mgmt.send(:rearm_discovery?)).to be(true)
    end

    # rfkill-reset runs on a controller that is still there, so discovery is
    # re-armed as before.
    it "still re-arms discovery while rfkill-reset runs on a present controller" do
      mgmt.instance_variable_set(:@discovering_since, Time.now - 10)
      allow(BlueHydra::Command).to receive(:execute3) do
        run_watchdog
        { exit_code: 0 }
      end
      success = BlueHydra::Mgmt::STATUS_SUCCESS
      run_kernel(answer(BlueHydra::Mgmt::STATUS_NOT_POWERED), # Start Discovery
                 answer(success),                             # the watchdog's re-arm
                 answer(success))                             # Start Discovery retry

      expect(within_three_seconds { mgmt.start_discovery }).to eq(success)
      expect(mgmt.rearm_watchdog_count).to eq(1)
      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_START_DISCOVERY,
                             BlueHydra::Mgmt::CMD_START_DISCOVERY,
                             BlueHydra::Mgmt::CMD_START_DISCOVERY])
    end
  end
end

describe "BlueHydra::Mgmt rfkill-reset outcomes" do
  let(:mgmt) { BlueHydra::Mgmt.new(0) }

  before do
    %i[info warn error].each { |level| allow(BlueHydra.logger).to receive(level) }
  end

  def rfkill_reset_returns(result)
    allow(BlueHydra::Command).to receive(:execute3).and_return(result)
  end

  it "reads exit 187 with no output as an absent controller" do
    rfkill_reset_returns({ exit_code: 187 })
    expect(mgmt.send(:rfkill_reset_outcome)).to eq(:controller_absent)
  end

  it "reads any output as a failed recovery" do
    rfkill_reset_returns({ stdout: "rfkill error: x", exit_code: 0 })
    expect(mgmt.send(:rfkill_reset_outcome)).to eq(:failed)
  end

  it "reads exit 0 with no output as recovered" do
    rfkill_reset_returns({ exit_code: 0 })
    expect(mgmt.send(:rfkill_reset_outcome)).to eq(:recovered)
  end

  it "reads a timed-out run with no output as recovered" do
    rfkill_reset_returns({ exit_code: nil })
    expect(mgmt.send(:rfkill_reset_outcome)).to eq(:recovered)
  end

  it "keeps rfkill_recover true for an absent controller, so a Mgmt that does not wait retries at once" do
    rfkill_reset_returns({ exit_code: 187 })
    expect(mgmt.send(:rfkill_recover)).to be(true)
  end
end

describe "BlueHydra::Runner#bluez_not_ready_fatal" do
  let(:runner) { BlueHydra::Runner.new }

  before do
    @sent_events = []
    @console     = []
    allow(BlueHydra.logger).to receive(:fatal)
    allow(BlueHydra).to receive(:send_event) { |type, hash| @sent_events << [type, hash] }
    allow(runner).to receive(:puts) { |line| @console << line }
  end

  def expect_exit_1
    expect { yield }.to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
  end

  it "exits 1 with how to fix an absent controller, under the same FATAL event" do
    expect_exit_1 { runner.bluez_not_ready_fatal(ControllerAbsentError.new(60.2)) }

    expect(BlueHydra.logger).to have_received(:fatal).with(
      a_string_matching(/hci0 has been absent for 60s and did not come back/)
        .and(a_string_matching(/kernel log/))
        .and(a_string_matching(/USB re-enumeration/))
        .and(a_string_matching(/replug the adapter or reboot/))
    )
    expect(BlueHydra).to have_received(:send_event).with(
      'blue_hydra',
      hash_including(key: 'blue_hydra_bluez_error', title: 'Blue Hydra Encountered Bluez Error',
                     severity: 'FATAL', message: /absent for 60s/)
    ).once
    # Stream Builder names the metric from the key and keeps only severity and
    # dimensions, so the alarm on this event matches only if neither changes.
    expect(@sent_events.map { |_type, hash| hash.key?(:dimensions) }).to eq([false])
  end

  it "prints the absent-controller message to the console when not in daemon mode, " \
     "and still sends the same FATAL event" do
    allow(BlueHydra).to receive(:daemon_mode).and_return(false)

    expect_exit_1 { runner.bluez_not_ready_fatal(ControllerAbsentError.new(60.2)) }

    expect(@console).to match([a_string_matching(/hci0 has been absent for 60s and did not come back/)])
    expect(BlueHydra).to have_received(:send_event)
      .with('blue_hydra', hash_including(key: 'blue_hydra_bluez_error', severity: 'FATAL')).once
  end

  it "keeps the rfkill message when recovery failed on a present controller" do
    allow(BlueHydra).to receive(:daemon_mode).and_return(false)
    message = "Bluez reported hci0 not ready and failed to reset with rfkill"

    expect_exit_1 { runner.bluez_not_ready_fatal(BluezNotReadyError.new) }

    expect(BlueHydra.logger).to have_received(:fatal).with(message).once
    expect(BlueHydra).to have_received(:send_event).with(
      'blue_hydra',
      { key: 'blue_hydra_bluez_error', title: 'Blue Hydra Encountered Bluez Error',
        message: message, severity: 'FATAL' }
    ).once
    expect(@console).to eq(["Bluez reported hci0 not ready and failed to auto-reset with rfkill",
                            "Try removing and replugging the card, or toggling rfkill on and off"])
  end
end
