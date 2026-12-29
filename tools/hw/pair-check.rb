# blue_hydra with one adapter against two, on a pair of real adapters. Run
# through tools/hw-docker with bluetoothd stopped:
#
#   pair-check.rb OUT FIRST SECOND [SECONDS [ROUNDS]]
#
# Each round has three runs, in a random order: FIRST does everything, FIRST
# listens while SECOND connects, and the other way round. A run's capture,
# <label>.snoop, has what every adapter sent and received.
require_relative "lib"

out, first, second, seconds, rounds = ARGV
seconds = Integer(seconds || 180)
rounds  = Integer(rounds || 3)
Hw.setup(out, tag: "pair")

RUNS = { "one" => [first, nil], "two" => [second, first], "swapped" => [first, second] }.freeze

begin
  rounds.times do |round|
    RUNS.keys.shuffle.each do |name|
      connects, listens = RUNS[name]
      label = "#{name}-#{round + 1}"
      [first, second].each { |hci| Hw.power(false, on: hci) }
      Hw.use(connects)
      capture = spawn({ "PATH" => Hw::PATH }, "btmon", "-w", File.join(Hw.out, "#{label}.snoop"),
                      out: File::NULL)
      run = Hw::BlueHydraRun.new(label, { "gatt_scan" => true, "btmon_rawlog" => false, "bt_device" => listens || connects,
                                           "bt_connect_device" => (connects if listens) }.compact).start
      Hw.wait_until([seconds - run.elapsed, 0].max, step: 1) { run.exited? }
      run.stop
      Process.kill("INT", capture)
      Process.wait(capture)
      rows = run.devices
      Hw.log("#{label}: exit #{run.status&.exitstatus.inspect}, #{rows.size} devices, " \
             "#{rows.count { |r| r['lmp_version'].to_s != '' }} with a version, " \
             "#{rows.count { |r| r.any? { |key, value| key.start_with?('gatt_') && value.to_s != '' } }} with GATT values, " \
             "#{rows.count { |r| r['classic_mode'].to_s =~ /\A(1|t)/ }} classic, " \
             "#{run.frame[/Scanning uptime: \d+%/]}, ERROR #{run.log_count(/ERROR/)}, FATAL #{run.log_count(/FATAL/)}")
      Hw.log("#{label}: #{run.counter_line('Direct LE')}")
      run.log_text.lines.grep(/ADAPTER|came back as| listens, /).first(4).each { |line| Hw.log("#{label}:   #{line.strip[0, 400]}") }
      run.log_text.lines.grep(/ERROR|FATAL/).first(4).each { |line| Hw.log("#{label}:   #{line.strip[0, 200]}") }
      run.cleanup
    end
  end
rescue Interrupt
  run&.stop
  Hw.log("interrupted")
ensure
  [first, second].each { |hci| Hw.power(false, on: hci) }
  Hw.finish
end
