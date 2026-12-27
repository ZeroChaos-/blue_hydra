require 'spec_helper'
require 'timeout'

# A controller reset can take hciN off the bus for tens of seconds (about 19 s
# measured on a device, from the reset to firmware loaded). While it is gone
# every mgmt command for the index answers INVALID_INDEX, and bin/rfkill-reset
# exits 187 with no output because the device is not in `rfkill list`. The
# kernel sends Index Removed when it unregisters a controller that had finished
# setup and Index Added once one finishes setup again, and the controller that
# comes back is a new kernel device: it powers itself off unless told to stay
# on, and a dual-mode one starts with LE disabled.
#
# Mgmt's presence watcher thread handles a drop from those events, whether or
# not a command is in flight, and holds commands until the controller is back
# and restored.
#
# rfkill-reset never runs here: BlueHydra::Command.execute3 is stubbed in every
# example, and the kernel end of the control socket is a socket pair.
describe "BlueHydra::Mgmt tracking the controller's presence" do
  let(:pair)   { Socket.pair(:UNIX, :SOCK_DGRAM, 0) }
  let(:ours)   { pair[0] }
  let(:kernel) { pair[1] }
  let(:mgmt)   { BlueHydra::Mgmt.new(0, socket: ours, wait_for_controller: true) }

  let(:dual_mode_supported) { 0x004ffeff }
  let(:powered_bredr)       { BlueHydra::Mgmt::SETTING_POWERED | BlueHydra::Mgmt::SETTING_BREDR }
  let(:powered_bredr_le)    { powered_bredr | BlueHydra::Mgmt::SETTING_LE }
  let(:link_address)        { "02:00:00:00:00:01" }
  let(:success)             { BlueHydra::Mgmt::STATUS_SUCCESS }

  before do
    %i[debug info warn error].each { |level| allow(BlueHydra.logger).to receive(level) }
    allow(BlueHydra).to receive(:send_event)
    allow(BlueHydra::Command).to receive(:execute3).and_return({ exit_code: 0 })
    # The reader thread re-arms discovery once it has been off for 2 s. These
    # examples script every command the kernel end sees, so a re-arm landing on
    # a slow run would shift the script.
    allow(mgmt).to receive(:rearm_watchdog)
    @received = []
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
    opcode, index, params = BlueHydra::Mgmt.decode_packet(kernel.recv(4096))
    @received << { opcode: opcode, params: params, index: index }
    opcode
  end

  def reply(event, opcode, status, extra = "")
    body = [opcode, status].pack("S<C") + extra.b
    kernel.send(BlueHydra::Mgmt.encode_packet(event, 0, body), 0)
  end

  def send_index_packet(event, index)
    kernel.send(BlueHydra::Mgmt.encode_packet(event, index, ""), 0)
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
      send_index_packet(BlueHydra::Mgmt::EV_INDEX_ADDED, 0)
      reply(BlueHydra::Mgmt::EV_CMD_STATUS, opcode, BlueHydra::Mgmt::STATUS_INVALID_INDEX)
    end
  end

  # Announce Index Added or Index Removed through the socket, to the reader
  # thread, without reading anything.
  def send_index_added(index = 0)
    -> { send_index_packet(BlueHydra::Mgmt::EV_INDEX_ADDED, index) }
  end

  def send_index_removed(index = 0)
    -> { send_index_packet(BlueHydra::Mgmt::EV_INDEX_REMOVED, index) }
  end

  # Block the kernel script until the example pushes onto +gate+.
  def wait_on(gate)
    -> { gate.pop }
  end

  # The Read Controller Information, Set Powered, Set LE, re-read, Set
  # Bondable and Set IO Capability of a full restore of a dual-mode controller
  # that came back with LE disabled, starting with the read that confirms it
  # is back.
  def full_restore
    [answer(success, controller_info(dual_mode_supported, powered_bredr)),    # confirming read
     answer(success),                                                         # Set Powered
     answer(success, controller_info(dual_mode_supported, powered_bredr)),    # transport read
     answer(success),                                                         # Set LE
     answer(success, controller_info(dual_mode_supported, powered_bredr_le)), # re-read
     answer(success),                                                         # Set Bondable
     answer(success)]                                                         # Set IO Capability
  end

  def full_restore_opcodes
    [BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
     BlueHydra::Mgmt::CMD_SET_POWERED,
     BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
     BlueHydra::Mgmt::CMD_SET_LE,
     BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
     BlueHydra::Mgmt::CMD_SET_BONDABLE,
     BlueHydra::Mgmt::CMD_SET_IO_CAPABILITY]
  end

  # The confirming read and Set Powered of a restore with the transport and
  # pairing setup stubbed out (skip_settings_reapply).
  def short_restore
    [answer(success, controller_info(dual_mode_supported, powered_bredr_le)), answer(success)]
  end

  def short_restore_opcodes
    [BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO, BlueHydra::Mgmt::CMD_SET_POWERED]
  end

  # Run the steps in order on one thread, recording every command received.
  def run_kernel(*steps)
    kernel
    @kernel_thread = Thread.new { steps.flatten.each(&:call) }
  end

  def opcodes
    @kernel_thread.join(3)
    @received.map { |r| r[:opcode] }
  end

  def params_of(opcode)
    @received.select { |r| r[:opcode] == opcode }.map { |r| r[:params].bytes }
  end

  # Start the reader and presence watcher threads without sending a command,
  # the state a Mgmt is in between commands.
  def start_tracking
    mgmt.send(:ensure_running)
  end

  # The comes-back examples block only until the watcher has done its work, so
  # one that never finishes fails here in 3 s instead of waiting out
  # CONTROLLER_RETURN_TIMEOUT.
  def within_three_seconds(&block)
    Timeout.timeout(3, &block)
  end

  def eventually(&condition)
    within_three_seconds { sleep 0.01 until condition.call }
  end

  def skip_settings_reapply
    allow(mgmt).to receive(:ensure_transports_enabled)
    allow(mgmt).to receive(:configure_no_pairing)
  end

  def seed_link_up(address)
    params = BlueHydra::Mgmt.pack_address(address) + "\x01".b + ("\x00" * 8).b
    mgmt.send(:dispatch_event, BlueHydra::Mgmt::EV_DEVICE_CONNECTED, params, 0)
  end

  # Every wait for Index Added times out at once: the stubbed clock moves on
  # by the time the wait was given, after running +before_each_wait+ if one
  # is given. @waits records each wait's length, so an example can count them.
  #
  # A run that never stops waiting raises after five waits instead of
  # spinning.
  def time_out_every_wait(&before_each_wait)
    @now   = 0.0
    @waits = []
    allow(mgmt).to receive(:monotonic_now) { @now }
    allow(mgmt).to receive(:wait_for_index_added) do |_seen, _others, remaining|
      raise "still waiting for Index Added after #{@waits.size} waits" if @waits.size >= 5
      before_each_wait&.call
      @waits << remaining
      @now += remaining
      nil
    end
  end

  # Record what on_controller_gone is handed, and return like a callback
  # that does not exit.
  def record_gone
    @gone = []
    mgmt.on_controller_gone = ->(error) { @gone << error.absent_seconds }
  end

  # run_kernel, then answer every further command INVALID_INDEX.
  def run_kernel_then_answer_absent(*steps)
    run_kernel(*steps, -> { loop { answer_absent.call } })
  end

  # The opcodes received so far. No join, because the kernel thread of
  # run_kernel_then_answer_absent never ends. Each command is recorded before
  # it is answered, so every command the code got an answer to is here.
  def commands_received
    @received.map { |r| r[:opcode] }
  end

  # Hand a kernel event straight to the packet handler, as the reader thread
  # would. It runs on this thread, so the stubbed clock reads the example's
  # @now.
  def kernel_event(event, index = 0)
    mgmt.send(:handle_packet, BlueHydra::Mgmt.encode_packet(event, index, ""))
  end

  describe "a controller that drops and comes back while no command is in flight" do
    it "is restored as soon as it is back: confirmed, powered on, LE and pairing settings re-applied" do
      seed_link_up(link_address)
      start_tracking
      run_kernel(send_index_removed,
                 answer_absent,     # the watcher's first read
                 send_index_added,
                 full_restore)

      eventually { mgmt.controller_generation == 1 }

      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO] + full_restore_opcodes)
      expect(params_of(BlueHydra::Mgmt::CMD_SET_POWERED)).to eq([[0x01]])
      expect(params_of(BlueHydra::Mgmt::CMD_SET_LE)).to eq([[0x01]])
      expect(params_of(BlueHydra::Mgmt::CMD_SET_BONDABLE)).to eq([[0x00]])
      expect(params_of(BlueHydra::Mgmt::CMD_SET_IO_CAPABILITY)).to eq([[BlueHydra::Mgmt::IO_CAP_NO_INPUT_NO_OUTPUT]])
      expect(mgmt.controller_ready?).to be(true)
      expect(mgmt.controller_drop_count).to eq(1)
      expect(mgmt.link_up?(link_address)).to be_nil
      expect(BlueHydra.logger).to have_received(:warn).with(/hci0 is absent \(removed \d+\.\ds ago\)/)
      expect(BlueHydra.logger).to have_received(:info).with(/hci0 came back after \d+\.\ds/)
      expect(BlueHydra::Command).not_to have_received(:execute3)
      expect(BlueHydra).not_to have_received(:send_event)
    end

    it "is restored when its Index Removed and Index Added both arrived before the watcher looked" do
      skip_settings_reapply
      kernel_event(BlueHydra::Mgmt::EV_INDEX_REMOVED)
      kernel_event(BlueHydra::Mgmt::EV_INDEX_ADDED)
      run_kernel(short_restore)
      start_tracking

      eventually { mgmt.controller_generation == 1 }
      expect(opcodes).to eq(short_restore_opcodes)
      expect(BlueHydra.logger).to have_received(:warn).with(/hci0 is absent, waiting up to 60s/)
    end

    it "keeps watching when on_controller_restored raises" do
      skip_settings_reapply
      mgmt.on_controller_restored = ->(_index) { raise "callback broke" }
      kernel_event(BlueHydra::Mgmt::EV_INDEX_REMOVED)
      run_kernel(short_restore, short_restore)
      start_tracking

      eventually { mgmt.controller_generation == 1 }
      kernel_event(BlueHydra::Mgmt::EV_INDEX_REMOVED)

      eventually { mgmt.controller_generation == 2 }
      expect(BlueHydra.logger).to have_received(:error)
        .with("mgmt: on_controller_restored callback raised RuntimeError: callback broke").twice
    end

    it "is restored again when it drops during its restore, with a second wait" do
      skip_settings_reapply
      removals = 0
      allow(mgmt).to receive(:configure_no_pairing) do
        kernel_event(BlueHydra::Mgmt::EV_INDEX_REMOVED) if (removals += 1) == 1
      end
      kernel_event(BlueHydra::Mgmt::EV_INDEX_REMOVED)
      run_kernel(short_restore, short_restore)
      start_tracking

      eventually { mgmt.controller_generation == 2 }
      expect(opcodes).to eq(short_restore_opcodes + short_restore_opcodes)
      expect(mgmt.controller_drop_count).to eq(2)
      expect(mgmt.controller_ready?).to be(true)
    end

    # Measured on an MT7925: a drop while it was hci1 brought it back as hci0
    # (the lowest free index), and the wait for hci1 ended in the FATAL.
    describe "under another index" do
      let(:mgmt) { BlueHydra::Mgmt.new(1, socket: ours, wait_for_controller: true, address: "AA:BB:CC:DD:EE:FF") }

      def index_list(*indexes)
        [indexes.size].pack("v") + indexes.pack("v*")
      end

      it "follows it there by its address and restores it at the new index" do
        start_tracking
        run_kernel(send_index_removed(1),
                   answer_absent,                    # the watcher's first read, hci1
                   answer(success, index_list),      # Read Index List: nothing yet
                   send_index_added(0),
                   answer_absent,                    # hci1 again
                   answer(success, index_list(0)),
                   full_restore)                     # its read of hci0 confirms it

        eventually { mgmt.controller_generation == 1 }

        expect(opcodes).to eq([BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO, BlueHydra::Mgmt::CMD_READ_INDEX_LIST,
                               BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO, BlueHydra::Mgmt::CMD_READ_INDEX_LIST] +
                              full_restore_opcodes)
        expect(@received.map { |r| r[:index] })
          .to eq([1, BlueHydra::Mgmt::INDEX_NONE, 1, BlueHydra::Mgmt::INDEX_NONE] + [0] * full_restore_opcodes.size)
        expect([mgmt.index, mgmt.index_move_count, mgmt.controller_drop_count]).to eq([0, 1, 1])
        expect(mgmt.controller_ready?).to be(true)
        expect(BlueHydra.logger).to have_received(:warn).with("mgmt: hci1 came back as hci0")
      end

      it "tells on_controller_restored the new index once the controller is ready" do
        calls = []
        mgmt.on_controller_restored = ->(index) { calls << [index, mgmt.controller_ready?, mgmt.controller_generation] }
        start_tracking
        run_kernel(send_index_removed(1),
                   answer_absent,
                   answer(success, index_list(0)),
                   full_restore)

        eventually { calls.any? }

        expect(calls).to eq([[0, true, 1]])
      end

      describe "when the address does not tell controllers apart" do
        let(:zero)  { "00:00:00:00:00:00" }
        # Mgmt reads its own key when it is built, which the file's before
        # block does, so an example's keys come in as metadata.
        let(:keys)  { |example| example.metadata.fetch(:keys, {}) }
        let(:mgmt)  do
          BlueHydra::Mgmt.new(1, socket: ours, wait_for_controller: true, address: address,
                                 identify: ->(index) { keys[index] })
        end
        let(:address) { zero }

        def key(path, identity = nil)
          BlueHydra::ControllerKey::Key.new(path: path, identity: identity)
        end

        def info_for(addr)
          BlueHydra::Mgmt.pack_address(addr) + ("\x00" * 14).b
        end

        # hci1 drops; the index list then shows +indexes+, each answering with
        # +addr+; whatever is followed gets Set Powered.
        def drop_and_list(addr, indexes)
          [send_index_removed(1), answer_absent, answer(success, index_list(*indexes))] +
            indexes.map { answer(success, info_for(addr)) }
        end

        before { skip_settings_reapply }

        # LE-only dongles with no public address all report 00:00:00:00:00:00.
        it "follows the one with its sysfs path among controllers with no public address",
           keys: { 1 => BlueHydra::ControllerKey::Key.new(path: "/usb3/3-5/3-5:1.0", identity: nil),
                   0 => BlueHydra::ControllerKey::Key.new(path: "/usb3/3-6/3-6:1.0", identity: nil),
                   2 => BlueHydra::ControllerKey::Key.new(path: "/usb3/3-5/3-5:1.0", identity: nil) } do
          start_tracking
          run_kernel(drop_and_list(zero, [0, 2]), answer(success)) # Set Powered on hci2

          eventually { mgmt.controller_generation == 1 }
          expect([mgmt.index, @received.last[:index]]).to eq([2, 2])
        end

        it "falls back to the debugfs identity when the path cannot be read",
           keys: { 1 => BlueHydra::ControllerKey::Key.new(path: nil, identity: ["C0:00:00:00:00:01", 2]),
                   0 => BlueHydra::ControllerKey::Key.new(path: nil, identity: ["C0:00:00:00:00:02", 2]),
                   2 => BlueHydra::ControllerKey::Key.new(path: nil, identity: ["C0:00:00:00:00:01", 2]) } do
          start_tracking
          run_kernel(drop_and_list(zero, [0, 2]), answer(success))

          eventually { mgmt.controller_generation == 1 }
          expect(mgmt.index).to eq(2)
        end

        it "follows nobody when neither path nor identity tells it apart, and waits at its own index" do
          start_tracking
          run_kernel(drop_and_list(zero, [0]), send_index_added(1),
                     answer(success, info_for(zero)), answer(success)) # ours back at hci1

          eventually { mgmt.controller_generation == 1 }
          expect([mgmt.index, mgmt.index_move_count]).to eq([1, 0])
          expect(BlueHydra.logger).to have_received(:debug).with(/1 controllers answer with hci1's address/)
        end

        it "does not take a zero-address controller on another path that got its old index",
           keys: { 1 => BlueHydra::ControllerKey::Key.new(path: "/usb3/3-5/3-5:1.0", identity: nil),
                   2 => BlueHydra::ControllerKey::Key.new(path: "/usb3/3-5/3-5:1.0", identity: nil) } do
          mgmt
          keys[1] = key("/usb3/3-6/3-6:1.0") # what now sits at hci1
          start_tracking
          run_kernel(send_index_removed(1),
                     answer_absent,                       # hci1
                     answer(success, index_list),
                     send_index_added(1),
                     answer(success, info_for(zero)),     # hci1: another dongle
                     answer(success, index_list(1, 2)),
                     answer(success, info_for(zero)),     # hci2: ours, by path
                     answer(success))

          eventually { mgmt.controller_generation == 1 }
          expect(mgmt.index).to eq(2)
        end

        context "with a public address that clones share" do
          let(:address) { "AA:BB:CC:DD:EE:FF" }

          it "tells the clones apart by path",
             keys: { 1 => BlueHydra::ControllerKey::Key.new(path: "/usb1/1-1/1-1:1.0", identity: nil),
                     0 => BlueHydra::ControllerKey::Key.new(path: "/usb1/1-2/1-2:1.0", identity: nil),
                     2 => BlueHydra::ControllerKey::Key.new(path: "/usb1/1-1/1-1:1.0", identity: nil) } do
            start_tracking
            run_kernel(drop_and_list(address, [0, 2]), answer(success))

            eventually { mgmt.controller_generation == 1 }
            expect(mgmt.index).to eq(2)
          end

          it "still follows a unique address to another port, as when it was replugged",
             keys: { 1 => BlueHydra::ControllerKey::Key.new(path: "/usb1/1-1/1-1:1.0", identity: nil),
                     0 => BlueHydra::ControllerKey::Key.new(path: "/usb1/1-4/1-4:1.0", identity: nil) } do
            start_tracking
            run_kernel(drop_and_list(address, [0]), answer(success))

            eventually { mgmt.controller_generation == 1 }
            expect(mgmt.index).to eq(0)
          end
        end
      end

      it "does not take another controller that got its old index for its own" do
        skip_settings_reapply
        other = BlueHydra::Mgmt.pack_address("02:00:00:00:00:99") + ("\x00" * 14).b
        start_tracking
        run_kernel(send_index_removed(1),
                   answer_absent,                     # hci1
                   answer(success, index_list),
                   send_index_added(1),
                   answer(success, other),            # hci1 is someone else now
                   answer(success, index_list(1, 0)),
                   short_restore)                     # its read of hci0 confirms it

        eventually { mgmt.controller_generation == 1 }
        expect([mgmt.index, mgmt.index_move_count]).to eq([0, 1])
        expect(@received.last(2).map { |r| r[:index] }).to eq([0, 0])
      end

      it "does not follow another controller, and keeps waiting at its own index" do
        skip_settings_reapply
        other = BlueHydra::Mgmt.pack_address("02:00:00:00:00:99") + ("\x00" * 14).b
        start_tracking
        run_kernel(send_index_removed(1),
                   answer_absent,                    # hci1
                   answer(success, index_list(0)),
                   answer(success, other),           # hci0 is someone else
                   send_index_added(1),
                   short_restore)

        eventually { mgmt.controller_generation == 1 }
        expect(@received.map { |r| [r[:opcode], r[:index]] }).to eq(
          [[BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO, 1], [BlueHydra::Mgmt::CMD_READ_INDEX_LIST, BlueHydra::Mgmt::INDEX_NONE],
           [BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO, 0]] + short_restore_opcodes.map { |o| [o, 1] }
        )
        expect([mgmt.index, mgmt.index_move_count]).to eq([1, 0])
      end
    end

    it "clears the link-up set and records discovery off the moment the controller is removed" do
      seed_link_up(link_address)
      mgmt.send(:record_discovering_transition, true)

      kernel_event(BlueHydra::Mgmt::EV_INDEX_REMOVED)

      expect(mgmt.link_up?(link_address)).to be_nil
      expect(mgmt.discovering?).to be(false)
    end

    it "counts Index Added and Index Removed only for its own controller index" do
      kernel_event(BlueHydra::Mgmt::EV_INDEX_REMOVED, 1)
      kernel_event(BlueHydra::Mgmt::EV_INDEX_ADDED, 1)
      expect(mgmt.instance_variable_get(:@index_removed_count)).to eq(0)
      expect(mgmt.instance_variable_get(:@index_added_count)).to eq(0)
      expect(mgmt.controller_ready?).to be(true)

      kernel_event(BlueHydra::Mgmt::EV_INDEX_REMOVED, 0)
      expect(mgmt.controller_ready?).to be(false)
    end
  end

  describe "commands while the controller is absent" do
    it "holds a command until the restore has run, then sends it once" do
      skip_settings_reapply
      go = Queue.new
      start_tracking
      run_kernel(send_index_removed,
                 answer_absent,      # the watcher's first read
                 wait_on(go),
                 send_index_added,
                 short_restore,
                 answer(success))    # Start Discovery

      eventually { mgmt.controller_drop_count == 1 && @received.size == 1 }
      command = Thread.new { mgmt.start_discovery }
      sleep 0.3
      expect(commands_received).to eq([BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
      expect(command).to be_alive

      go << :back
      expect(command.join(3)&.value).to eq(success)
      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO] + short_restore_opcodes +
                            [BlueHydra::Mgmt::CMD_START_DISCOVERY])
    end

    it "reports a command that finds the controller absent with no Index Removed, " \
       "then retries it once the controller is back and restored" do
      seed_link_up(link_address)
      run_kernel(answer_absent,      # Start Discovery
                 answer_absent,      # the watcher's first read
                 send_index_added,
                 full_restore,
                 answer(success))    # Start Discovery retry

      expect(within_three_seconds { mgmt.start_discovery }).to eq(success)

      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_START_DISCOVERY, BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO] +
                            full_restore_opcodes + [BlueHydra::Mgmt::CMD_START_DISCOVERY])
      expect(params_of(BlueHydra::Mgmt::CMD_START_DISCOVERY)).to eq([[0x07], [0x07]])
      expect(mgmt.controller_generation).to eq(1)
      expect(mgmt.link_up?(link_address)).to be_nil
      expect(BlueHydra::Command).not_to have_received(:execute3)
      expect(BlueHydra.logger).to have_received(:warn).with(/hci0 is absent, waiting up to 60s/)
    end

    # Measured on an MT7925 dropped in a connect phase: Stop Discovery got
    # INVALID_INDEX 0.13 s before Index Removed, and that removal was counted
    # as a second drop with a second restore once the first had finished.
    it "counts an Index Removed that arrives after a command's report as the same drop" do
      skip_settings_reapply
      run_kernel(answer_absent,      # Start Discovery
                 answer_absent,      # the watcher's first read
                 send_index_removed,
                 send_index_added,
                 short_restore,
                 answer(success))    # Start Discovery retry

      expect(within_three_seconds { mgmt.start_discovery }).to eq(success)
      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_START_DISCOVERY, BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO] +
                            short_restore_opcodes + [BlueHydra::Mgmt::CMD_START_DISCOVERY])
      sleep 0.3
      expect([mgmt.controller_drop_count, mgmt.controller_generation]).to eq([1, 1])
      expect(mgmt.controller_ready?).to be(true)
    end

    it "does not miss an Index Added that arrives while the confirming read is in flight" do
      skip_settings_reapply
      run_kernel(answer_absent,                    # Start Discovery
                 answer_absent_after_index_added,  # the watcher's first read
                 short_restore,
                 answer(success))                  # Start Discovery retry

      expect(within_three_seconds { mgmt.start_discovery }).to eq(success)
      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_START_DISCOVERY, BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO] +
                            short_restore_opcodes + [BlueHydra::Mgmt::CMD_START_DISCOVERY])
    end

    it "waits when rfkill-reset exits 187 because the controller is not in rfkill list" do
      skip_settings_reapply
      allow(BlueHydra::Command).to receive(:execute3).and_return({ exit_code: 187 })
      run_kernel(answer(BlueHydra::Mgmt::STATUS_NOT_POWERED), # Start Discovery
                 answer(BlueHydra::Mgmt::STATUS_FAILED),      # Set Powered
                 answer_absent,                               # the watcher's first read
                 send_index_added,
                 short_restore,
                 answer(success))                             # Start Discovery retry

      expect(within_three_seconds { mgmt.start_discovery }).to eq(success)
      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_START_DISCOVERY, BlueHydra::Mgmt::CMD_SET_POWERED,
                             BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO] +
                            short_restore_opcodes + [BlueHydra::Mgmt::CMD_START_DISCOVERY])
      expect(BlueHydra::Command).to have_received(:execute3).with(%r{bin/rfkill-reset hci0\z}, 45).once
      expect(BlueHydra.logger).to have_received(:warn).with(/no hci0 in rfkill list, the controller is absent/)
    end

    it "holds a command that finds the controller gone again after its return for the next return too" do
      skip_settings_reapply
      run_kernel(answer_absent,      # Start Discovery
                 short_restore,      # back at the first read
                 answer_absent,      # Start Discovery retry
                 short_restore,
                 answer(success))    # Start Discovery second retry

      expect(within_three_seconds { mgmt.start_discovery }).to eq(success)
      start = [BlueHydra::Mgmt::CMD_START_DISCOVERY]
      expect(opcodes).to eq(start + short_restore_opcodes + start + short_restore_opcodes + start)
      expect([mgmt.controller_drop_count, mgmt.controller_generation]).to eq([2, 2])
    end

    it "gives up on a command the controller keeps refusing with INVALID_INDEX after coming back" do
      skip_settings_reapply
      steps = Array.new(BlueHydra::Mgmt::MAX_RETURNS_PER_COMMAND) { [answer_absent, short_restore] }
      run_kernel(steps, answer_absent)

      expect { within_three_seconds { mgmt.start_discovery } }.to raise_error(BluezNotReadyError) { |error|
        expect(error).not_to be_a(ControllerAbsentError)
      }
      expect(mgmt.controller_generation).to eq(BlueHydra::Mgmt::MAX_RETURNS_PER_COMMAND)
      expect(BlueHydra.logger).to have_received(:error).with(/still answers opcode 0x0023 .*INVALID_INDEX.* after coming back 3 times/)
    end

    it "logs a failed power-on during the restore and still releases the held command" do
      skip_settings_reapply
      run_kernel(answer_absent,                                      # Start Discovery
                 answer(success, controller_info(dual_mode_supported, powered_bredr_le)),
                 answer(BlueHydra::Mgmt::STATUS_RFKILLED),           # Set Powered
                 answer(success))                                    # Start Discovery retry

      expect(within_three_seconds { mgmt.start_discovery }).to eq(success)
      expect(BlueHydra::Command).not_to have_received(:execute3)
      expect(BlueHydra.logger).to have_received(:error).with(/power on of hci0 after it came back failed.*RFKILLED/)
    end
  end

  describe "when the controller never comes back" do
    it "hands one ControllerAbsentError to on_controller_gone, then fails held and later commands " \
       "at once without sending them" do
      record_gone
      time_out_every_wait
      run_kernel_then_answer_absent

      expect { within_three_seconds { mgmt.start_discovery } }
        .to raise_error(ControllerAbsentError, "controller absent for 60.0s") { |error|
          expect(error).not_to be_a(StandardError)
        }
      @now += 5.0
      expect { within_three_seconds { mgmt.stop_discovery } }
        .to raise_error(ControllerAbsentError, "controller absent for 65.0s")

      expect(@gone).to eq([60.0])
      expect(@waits).to eq([60.0])
      expect(commands_received).to eq([BlueHydra::Mgmt::CMD_START_DISCOVERY,
                                       BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                                       BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
      expect(BlueHydra::Command).not_to have_received(:execute3)
    end

    it "re-reads the controller after each wake and waits only for the time left" do
      record_gone
      @now   = 0.0
      @waits = []
      allow(mgmt).to receive(:monotonic_now) { @now }
      allow(mgmt).to receive(:wait_for_index_added) do |_seen, _others, remaining|
        @waits << remaining
        @now += 25.0
      end
      run_kernel_then_answer_absent

      expect { within_three_seconds { mgmt.start_discovery } }.to raise_error(ControllerAbsentError)
      expect(@waits).to eq([60.0, 35.0, 10.0])
      expect(@gone).to eq([75.0])
      expect(commands_received.count(BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO)).to eq(4)
    end

    it "logs that the controller did not come back when no on_controller_gone is installed" do
      time_out_every_wait
      run_kernel_then_answer_absent

      expect { within_three_seconds { mgmt.start_discovery } }.to raise_error(ControllerAbsentError)
      expect(BlueHydra.logger).to have_received(:error).with(/hci0 did not come back \(controller absent for 60\.0s\)/)
    end

    it "starts no second wait: the watcher has ended and a new command does not restart it" do
      record_gone
      time_out_every_wait
      run_kernel_then_answer_absent

      expect { within_three_seconds { mgmt.start_discovery } }.to raise_error(ControllerAbsentError)
      eventually { !mgmt.instance_variable_get(:@presence_thread)&.alive? }
      mgmt.send(:ensure_running)
      expect(mgmt.instance_variable_get(:@presence_thread)).not_to be_alive
      expect { within_three_seconds { mgmt.set_powered(true) } }.to raise_error(ControllerAbsentError)
      expect(@waits).to eq([60.0])
      expect(@gone.size).to eq(1)
    end

    it "is not caught by a best-effort rescue" do
      expect {
        begin
          raise ControllerAbsentError.new(60.0)
        rescue => e
          e
        end
      }.to raise_error(ControllerAbsentError)
    end

    it "passes through ensure_transports_enabled and configure_no_pairing instead of being logged" do
      allow(mgmt).to receive(:read_settings).and_raise(ControllerAbsentError.new(60.0))
      allow(mgmt).to receive(:set_bondable).and_raise(ControllerAbsentError.new(60.0))

      expect { mgmt.ensure_transports_enabled }.to raise_error(ControllerAbsentError)
      expect { mgmt.configure_no_pairing }.to raise_error(ControllerAbsentError)
      expect(BlueHydra.logger).not_to have_received(:error)
    end

    it "still falls back in ensure_transports_enabled when rfkill-reset fails on a present controller" do
      allow(mgmt).to receive(:read_settings).and_raise(BluezNotReadyError)

      expect(mgmt.ensure_transports_enabled).to be_nil
      expect(mgmt.discovery_type).to eq(BlueHydra::Mgmt::ADDR_TYPE_ALL)
      expect(BlueHydra.logger).to have_received(:error).with(/transport setup failed on hci0/)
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

      it "logs one FATAL from the presence watcher when the controller is absent at thread start, " \
         "and the discovery thread ends quietly" do
        BlueHydra.config["gatt_scan"] = false
        runner.info_scan_queue = Queue.new
        runner.l2ping_queue    = Queue.new
        allow(BlueHydra::Mgmt).to receive(:new).and_return(mgmt)
        allow(BlueHydra::HciCommand).to receive(:new).and_return(instance_double(BlueHydra::HciCommand, start: nil))
        allow(BlueHydra::L2Ping).to receive(:new).and_return(instance_double(BlueHydra::L2Ping))
        allow(BlueHydra::LeConnect).to receive(:new).and_return(instance_double(BlueHydra::LeConnect))
        allow(BlueHydra::Command).to receive(:which).with("hcitool").and_return("/usr/bin/hcitool")
        allow(runner).to receive(:sleep) { |seconds| @now += seconds }
        # exit would end the spec process; record it and end only the thread
        # that called it.
        @exits = []
        allow(runner).to receive(:exit) do |status|
          @exits << [status, @now, Thread.current]
          Thread.current.kill
        end
        run_kernel_then_answer_absent

        runner.start_discovery_thread
        expect(runner.discovery_thread.join(5)).not_to be_nil

        expect(commands_received).to eq([BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                                         BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                                         BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
        expect(@waits).to eq([60.0])
        expect(@exits.map { |status, at, _thread| [status, at] }).to eq([[1, 60.0]])
        expect(@exits.first.last).not_to eq(runner.discovery_thread)
        expect(BlueHydra.logger).to have_received(:fatal)
          .with(/\Ahci0 has been absent for 60s and did not come back/).once
        expect(BlueHydra).to have_received(:send_event)
          .with('blue_hydra', hash_including(key: 'blue_hydra_bluez_error', severity: 'FATAL')).once
        expect(BlueHydra).not_to have_received(:send_event)
          .with('blue_hydra', hash_including(key: 'blue_hydra_discovery_thread_error'))
        expect(BlueHydra.logger).to have_received(:debug).with(/Discovery thread ending: controller absent for 60\.0s/)
      end

      it "ends the connect phase the moment the wait for Stop Discovery times out, " \
         "and its closing Start Discovery fails without being sent" do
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
                                         BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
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
                                         BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
        expect(@waits).to eq([60.0])
        expect_nothing_logged_and_swallowed
        expect(runner.auto_connect_list).to be_empty
      end

      it "lets a timed-out wait in the connect phase's closing Start Discovery out of the phase" do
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

  # The controller that comes back is a new kernel device whose auto-connect
  # list starts empty (hci_release_dev -> hci_conn_params_clear_all frees the
  # old one's), so entries added before the drop are neither removed from the
  # kernel nor held against the device.
  describe "auto-connect entries the controller took with it" do
    let(:runner) { BlueHydra::Runner.new }
    let(:lost)      { "02:00:00:00:00:21" }
    let(:connected) { "02:00:00:00:00:22" }
    let(:current)   { "02:00:00:00:00:23" }

    def entry(generation, connected: false)
      { address_type: BlueHydra::Mgmt::LE_PUBLIC, added_at: Time.now, connected: connected, generation: generation }
    end

    before do
      @counters = %i[auto_connect_lost_count auto_connect_timeout_count].to_h do |name|
        [name, BlueHydra::CliUserInterfaceTracker.public_send(name)]
      end
      allow(BlueHydra::ConnectTracker).to receive(:failed)
      allow(BlueHydra::ConnectTracker).to receive(:dropped)
      runner.mgmt = instance_double(BlueHydra::Mgmt, controller_generation: 1, connection_event_seq: 0)
      allow(runner.mgmt).to receive(:remove_device).and_return(BlueHydra::Mgmt::STATUS_SUCCESS)
    end

    def counted(name)
      BlueHydra::CliUserInterfaceTracker.public_send(name) - @counters.fetch(name)
    end

    it "drops them without Remove Device, counts the unconnected ones lost and strikes nobody" do
      runner.auto_connect_list = { lost => entry(0), connected => entry(0, connected: true), current => entry(1) }

      runner.clear_auto_connect

      expect(runner.auto_connect_list).to be_empty
      expect(runner.mgmt).to have_received(:remove_device).once
      expect(runner.mgmt).to have_received(:remove_device).with(current, BlueHydra::Mgmt::LE_PUBLIC)
      expect([counted(:auto_connect_lost_count), counted(:auto_connect_timeout_count)]).to eq([1, 1])
      expect(BlueHydra::ConnectTracker).to have_received(:failed).with(current).once
      expect(BlueHydra::ConnectTracker).not_to have_received(:failed).with(lost)
      expect(BlueHydra::ConnectTracker).to have_received(:dropped).with(lost).once
    end

    it "records the generation an entry was added in" do
      allow(runner.mgmt).to receive(:add_device).and_return(BlueHydra::Mgmt::STATUS_SUCCESS)
      runner.auto_connect_list = {}

      runner.add_to_auto_connect(current, "Public")

      expect(runner.auto_connect_list.fetch(current)).to include(generation: 1)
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
      record_gone
      time_out_every_wait do
        # The watchdog first, because the Discovering event resets
        # @discovering_since.
        run_watchdog
        mgmt.send(:dispatch_event, BlueHydra::Mgmt::EV_DISCOVERING, [0x07, 0x00].pack("CC"), 0)
      end
      run_kernel_then_answer_absent

      expect { within_three_seconds { mgmt.start_discovery } }.to raise_error(ControllerAbsentError)
      expect([mgmt.rearm_count, mgmt.rearm_watchdog_count, mgmt.rearm_skipped_count]).to eq([0, 0, 0])
      expect(commands_received).to eq([BlueHydra::Mgmt::CMD_START_DISCOVERY,
                                       BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                                       BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
    end

    it "sends none from its controller's Index Removed until the restore has run, which starts discovery itself" do
      skip_settings_reapply
      mgmt.instance_variable_set(:@discovery_address_type, BlueHydra::Mgmt::ADDR_TYPE_ALL)
      go = Queue.new
      expect(mgmt.send(:rearm_discovery?)).to be(true)
      kernel_event(BlueHydra::Mgmt::EV_INDEX_REMOVED, 1)
      expect(mgmt.send(:rearm_discovery?)).to be(true)
      kernel_event(BlueHydra::Mgmt::EV_INDEX_REMOVED)
      expect(mgmt.send(:rearm_discovery?)).to be(false)
      kernel_event(BlueHydra::Mgmt::EV_INDEX_ADDED)
      expect(mgmt.send(:rearm_discovery?)).to be(false)

      run_kernel(wait_on(go), short_restore, answer(success)) # Start Discovery
      start_tracking
      expect(mgmt.send(:rearm_discovery?)).to be(false)
      go << :restore
      eventually { mgmt.controller_generation == 1 }
      expect(mgmt.send(:rearm_discovery?)).to be(true)

      expect(opcodes).to eq(short_restore_opcodes + [BlueHydra::Mgmt::CMD_START_DISCOVERY])
      expect([mgmt.rearm_count, mgmt.rearm_watchdog_count]).to eq([0, 0])
    end

    it "leaves discovery off after a restore inside a connect window" do
      skip_settings_reapply
      mgmt.instance_variable_set(:@discovery_address_type, BlueHydra::Mgmt::ADDR_TYPE_ALL)
      mgmt.instance_variable_set(:@discovery_suppressed, true)
      kernel_event(BlueHydra::Mgmt::EV_INDEX_REMOVED)
      run_kernel(short_restore)
      start_tracking
      eventually { mgmt.controller_generation == 1 }
      expect(opcodes).to eq(short_restore_opcodes)
    end

    it "logs a Start Discovery the restored controller refuses and finishes the restore" do
      skip_settings_reapply
      mgmt.instance_variable_set(:@discovery_address_type, BlueHydra::Mgmt::ADDR_TYPE_ALL)
      kernel_event(BlueHydra::Mgmt::EV_INDEX_REMOVED)
      run_kernel(short_restore, answer(BlueHydra::Mgmt::STATUS_REJECTED))
      start_tracking
      eventually { mgmt.controller_generation == 1 }
      expect(BlueHydra.logger).to have_received(:warn).with(/restarting discovery on hci0 .* failed \(status 0x0b/)
    end

    # rfkill-reset runs on a controller that is still there, so discovery is
    # re-armed as before.
    it "still re-arms discovery while rfkill-reset runs on a present controller" do
      mgmt.instance_variable_set(:@discovering_since, Time.now - 10)
      allow(BlueHydra::Command).to receive(:execute3) do
        run_watchdog
        { exit_code: 0 }
      end
      run_kernel(answer(BlueHydra::Mgmt::STATUS_NOT_POWERED), # Start Discovery
                 answer(BlueHydra::Mgmt::STATUS_RFKILLED),    # Set Powered
                 answer(success),                             # the watchdog's re-arm
                 answer(success),                             # Set Powered
                 answer(success))                             # Start Discovery retry

      expect(within_three_seconds { mgmt.start_discovery }).to eq(success)
      expect(mgmt.rearm_watchdog_count).to eq(1)
      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_START_DISCOVERY,
                             BlueHydra::Mgmt::CMD_SET_POWERED,
                             BlueHydra::Mgmt::CMD_START_DISCOVERY,
                             BlueHydra::Mgmt::CMD_SET_POWERED,
                             BlueHydra::Mgmt::CMD_START_DISCOVERY])
    end
  end

  describe "when the kernel announced the removal" do
    before do
      record_gone
      time_out_every_wait
      run_kernel_then_answer_absent
    end

    it "counts the wait from the kernel's Index Removed, so it ends 60 s after the controller went away" do
      kernel_event(BlueHydra::Mgmt::EV_INDEX_REMOVED)
      @now = 20.0
      start_tracking

      eventually { @gone.any? }
      expect(@gone).to eq([60.0])
      expect(@waits).to eq([40.0])
      expect(BlueHydra.logger).to have_received(:warn)
        .with(/hci0 is absent \(removed 20\.0s ago\), waiting up to 40s more/)
      expect { within_three_seconds { mgmt.start_discovery } }
        .to raise_error(ControllerAbsentError, "controller absent for 60.0s")
      expect(commands_received).to eq([BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO,
                                       BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
    end

    it "gives up after one confirming read when the controller was removed more than 60 s before the watcher looked" do
      kernel_event(BlueHydra::Mgmt::EV_INDEX_REMOVED)
      @now = 70.0
      start_tracking

      eventually { @gone.any? }
      expect(@gone).to eq([70.0])
      expect(@waits).to eq([])
      expect(commands_received).to eq([BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
    end
  end

  # The readiness every held command and every discovery re-arm asks about,
  # driven through the real reader-thread handler and the real watcher steps
  # (next_absence, handle_absence) with the wait and the restore stubbed.
  describe "readiness" do
    # Feature: controller-presence, Property 1: controller_ready? matches a
    # reference model
    #
    # For any sequence of Index Removed and Index Added events for this
    # controller index or another one, absences reported by commands, and
    # watcher passes, the controller is ready exactly when every Index Removed
    # for this index and every report has been followed by a watcher pass;
    # each pass that finds one counts one drop and one restore, and events for
    # other indexes change nothing. rearm_discovery? agrees with it.
    #
    # The input is the list of steps. A plain Array is not shrinkable in
    # rantly, so a failing case is printed as generated.
    it "Property 1: matches its reference model for any sequence of index events, reports and watcher passes" do
      steps = %i[removed_ours removed_other added_ours added_other report pass]
      property_of {
        array(range(1, 40)) { freq([3, :literal, :removed_ours], [1, :literal, :removed_other],
                                   [3, :literal, :added_ours], [1, :literal, :added_other],
                                   [2, :literal, :report], [4, :literal, :pass]) }
      }.check(300) { |sequence|
        watched = BlueHydra::Mgmt.new(0, socket: ours, wait_for_controller: true)
        watched.instance_variable_set(:@running, true)
        allow(watched).to receive(:wait_for_controller_return).and_return(0.0)
        allow(watched).to receive(:restore_controller_after_return)

        pending = false
        drops   = 0
        sequence.each do |step|
          raise "unknown step #{step}" unless steps.include?(step)
          case step
          when :removed_ours  then watched.send(:handle_packet, BlueHydra::Mgmt.encode_packet(BlueHydra::Mgmt::EV_INDEX_REMOVED, 0, ""))
          when :removed_other then watched.send(:handle_packet, BlueHydra::Mgmt.encode_packet(BlueHydra::Mgmt::EV_INDEX_REMOVED, 1, ""))
          when :added_ours    then watched.send(:handle_packet, BlueHydra::Mgmt.encode_packet(BlueHydra::Mgmt::EV_INDEX_ADDED, 0, ""))
          when :added_other   then watched.send(:handle_packet, BlueHydra::Mgmt.encode_packet(BlueHydra::Mgmt::EV_INDEX_ADDED, 1, ""))
          when :report        then watched.send(:report_absence, watched.controller_generation)
          when :pass
            # next_absence blocks when there is nothing to handle, so the
            # watcher only takes a pass the model says has work.
            if pending
              watched.send(:handle_absence, *watched.send(:next_absence))
              drops += 1
            end
          end
          pending = true if %i[removed_ours report].include?(step)
          pending = false if step == :pass

          expect(watched.controller_ready?).to eq(!pending), "after #{step} in #{sequence.inspect}"
          expect(watched.send(:rearm_discovery?)).to eq(!pending), "rearm after #{step} in #{sequence.inspect}"
          expect([watched.controller_drop_count, watched.controller_generation])
            .to eq([drops, drops]), "counts after #{step} in #{sequence.inspect}"
        end
      }
    end
  end

  describe "when the controller is present" do
    it "powers a present controller on and retries once, with no wait and no rfkill" do
      allow(mgmt).to receive(:wait_for_index_added).and_raise(RuntimeError, "unexpected wait for Index Added")
      run_kernel(answer(BlueHydra::Mgmt::STATUS_NOT_POWERED),
                 answer(success),
                 answer(success))

      expect(within_three_seconds { mgmt.start_discovery }).to eq(success)
      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_START_DISCOVERY, BlueHydra::Mgmt::CMD_SET_POWERED,
                             BlueHydra::Mgmt::CMD_START_DISCOVERY])
      expect(BlueHydra::Command).not_to have_received(:execute3)
      expect(mgmt.controller_drop_count).to eq(0)
    end

    it "raises BluezNotReadyError, not ControllerAbsentError, when rfkill recovery fails on a present controller" do
      allow(BlueHydra::Command).to receive(:execute3)
        .and_return({ stdout: "Unable to automagically fix", exit_code: 0 })
      run_kernel(answer(BlueHydra::Mgmt::STATUS_RFKILLED))

      expect { within_three_seconds { mgmt.start_discovery } }.to raise_error(BluezNotReadyError) { |error|
        expect(error).not_to be_a(ControllerAbsentError)
      }
      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_START_DISCOVERY])
    end

    it "raises BluezNotReadyError when the retry after an rfkill-reset and a power on is still not ready" do
      run_kernel(answer(BlueHydra::Mgmt::STATUS_NOT_POWERED),
                 answer(BlueHydra::Mgmt::STATUS_RFKILLED),
                 answer(success),
                 answer(BlueHydra::Mgmt::STATUS_NOT_POWERED))

      expect { within_three_seconds { mgmt.start_discovery } }.to raise_error(BluezNotReadyError)
      expect(BlueHydra::Command).to have_received(:execute3).once
    end

    it "waits for a controller that is gone by the time it is powered on" do
      skip_settings_reapply
      run_kernel(answer(BlueHydra::Mgmt::STATUS_NOT_POWERED),
                 answer_absent,      # Set Powered
                 short_restore,
                 answer(success))

      expect(within_three_seconds { mgmt.start_discovery }).to eq(success)
      expect(mgmt.controller_generation).to eq(1)
      expect(BlueHydra::Command).not_to have_received(:execute3)
    end

  end

  # The shutdown reset in Runner#stop runs after stopping!. A not-ready
  # controller then has no auto-connect list worth clearing, so the status is
  # handed back for the caller to log, with no wait, no retry and no
  # rfkill-reset.
  describe "once shutdown has started" do
    before do
      allow(mgmt).to receive(:wait_for_index_added).and_raise(RuntimeError, "unexpected wait for Index Added")
      mgmt.stopping!
    end

    [BlueHydra::Mgmt::STATUS_NOT_POWERED, BlueHydra::Mgmt::STATUS_INVALID_INDEX,
     BlueHydra::Mgmt::STATUS_RFKILLED].each do |status|
      it "hands #{BlueHydra::Mgmt.status_label(status)} back once, with no rfkill-reset" do
        run_kernel(answer(status))

        expect(within_three_seconds { mgmt.set_powered(false) }).to eq(status)
        expect(opcodes).to eq([BlueHydra::Mgmt::CMD_SET_POWERED])
        expect(BlueHydra::Command).not_to have_received(:execute3)
        expect(mgmt.controller_drop_count).to eq(0)
      end
    end

    it "sends the shutdown reset after a wait has timed out, and the Runner logs its statuses " \
       "with no rfkill-reset" do
      runner = BlueHydra::Runner.new
      runner.mgmt = mgmt
      allow(runner).to receive(:sleep)
      mgmt.instance_variable_set(:@presence, :gone)
      mgmt.instance_variable_set(:@absent_since, 0.0)
      run_kernel(answer_absent, answer_absent)

      within_three_seconds { runner.hci_reset(defer_for_walks: false) }

      expect(opcodes).to eq([BlueHydra::Mgmt::CMD_SET_POWERED, BlueHydra::Mgmt::CMD_SET_POWERED])
      expect(BlueHydra.logger).to have_received(:error).with("mgmt power off failed (status 0x11 (INVALID_INDEX))")
      expect(BlueHydra.logger).to have_received(:error).with("mgmt power on failed (status 0x11 (INVALID_INDEX))")
      expect(BlueHydra::Command).not_to have_received(:execute3)
    end
  end
end

# The load-time address read in lib/blue_hydra.rb uses a Mgmt with no
# presence tracking. A controller still in setup at boot answers
# INVALID_INDEX, and rfkill-blocking it then makes the kernel close it when
# setup ends (hci_power_on_sync in net/bluetooth/hci_sync.c).
describe "BlueHydra::Mgmt without presence tracking" do
  let(:pair)   { Socket.pair(:UNIX, :SOCK_DGRAM, 0) }
  let(:ours)   { pair[0] }
  let(:kernel) { pair[1] }
  let(:mgmt)   { BlueHydra::Mgmt.new(0, socket: ours) }

  before do
    %i[debug info warn error].each { |level| allow(BlueHydra.logger).to receive(level) }
    allow(BlueHydra::Command).to receive(:execute3).and_return({ exit_code: 0 })
  end

  after { mgmt.close rescue nil }

  def answer_next(event, status, extra = "")
    Thread.new do
      opcode, = BlueHydra::Mgmt.decode_packet(kernel.recv(4096))
      kernel.send(BlueHydra::Mgmt.encode_packet(event, 0, [opcode, status].pack("S<C") + extra.b), 0)
    end
  end

  it "hands INVALID_INDEX back at once, with no rfkill-reset and no watcher" do
    answer_next(BlueHydra::Mgmt::EV_CMD_STATUS, BlueHydra::Mgmt::STATUS_INVALID_INDEX)

    expect(Timeout.timeout(3) { mgmt.read_address }).to be_nil
    expect(BlueHydra::Command).not_to have_received(:execute3)
    expect(BlueHydra.logger).to have_received(:warn).with(/hci0 is absent \(status 0x11 \(INVALID_INDEX\)\)/)
    expect(mgmt.instance_variable_get(:@presence_thread)).to be_nil
  end

  it "powers on for NOT_POWERED and retries once, with rfkill-reset only for a block" do
    info  = BlueHydra::Mgmt.pack_address("AA:BB:CC:DD:EE:FF") + ("\x00" * 11).b
    steps = [[BlueHydra::Mgmt::STATUS_NOT_POWERED, ""], [BlueHydra::Mgmt::STATUS_RFKILLED, ""],
             [BlueHydra::Mgmt::STATUS_SUCCESS, ""], [BlueHydra::Mgmt::STATUS_SUCCESS, info]]
    sent  = []
    Thread.new do
      steps.each do |status, extra|
        opcode, = BlueHydra::Mgmt.decode_packet(kernel.recv(4096))
        sent << opcode
        body = [opcode, status].pack("S<C") + extra
        kernel.send(BlueHydra::Mgmt.encode_packet(BlueHydra::Mgmt::EV_CMD_COMPLETE, 0, body), 0)
      end
    end

    expect(Timeout.timeout(3) { mgmt.read_address }).to eq("AA:BB:CC:DD:EE:FF")
    expect(sent).to eq([BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO, BlueHydra::Mgmt::CMD_SET_POWERED,
                        BlueHydra::Mgmt::CMD_SET_POWERED, BlueHydra::Mgmt::CMD_READ_CONTROLLER_INFO])
    expect(BlueHydra::Command).to have_received(:execute3).once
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

  # execute3 reports a script it could not run as the shell would, with no
  # stdout, which this used to read as a completed reset.
  it "reads a script that could not be run as a failed recovery, not as success" do
    rfkill_reset_returns({ stderr: "bin/rfkill-reset hci0: No such file or directory", exit_code: 127 })
    expect(mgmt.send(:rfkill_reset_outcome)).to eq(:failed)
    expect(BlueHydra.logger).to have_received(:error).with(/rfkill recovery for hci0 could not run: .*No such file/)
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

  it "says the radio could not be powered on when recovery failed on a present controller" do
    allow(BlueHydra).to receive(:daemon_mode).and_return(false)
    message = "Bluez reported hci0 not ready and failed to power it back on"

    expect_exit_1 { runner.bluez_not_ready_fatal(BluezNotReadyError.new) }

    expect(BlueHydra.logger).to have_received(:fatal).with(message).once
    expect(BlueHydra).to have_received(:send_event).with(
      'blue_hydra',
      { key: 'blue_hydra_bluez_error', title: 'Blue Hydra Encountered Bluez Error',
        message: message, severity: 'FATAL' }
    ).once
    expect(@console).to eq(["Bluez reported hci0 not ready and failed to power it back on",
                            "Try removing and replugging the card, or toggling rfkill on and off"])
  end
end
