# Run a VhciProxy (spec/support/vhci_proxy.rb) by hand: a new controller whose
# HCI traffic goes to a spare btvirt controller, reporting the address given
# (all-zero by default). Needs root (CAP_NET_ADMIN) and /dev/vhci; use the
# backend indexes ci/vhci/start.rb records as proxy_backends.
# Usage: ruby ci/vhci/proxy.rb [--address XX:XX:XX:XX:XX:XX] [--le-only] <backend index>
# Prints the proxy's index, then reads commands from stdin:
#   m  move: remove it, hold its index with a dummy controller, bring it back
#   r  remove it and bring it back (it may get the same index)
#   f  free the dummy's index
#   q  stop (also on EOF or Ctrl-C), which gives the backend back to mgmt
require "optparse"
require_relative "../../spec/support/vhci_proxy"

options = { address: VhciProxy::NO_ADDRESS, le_only: false }
OptionParser.new do |opts|
  opts.banner = "usage: #{$0} [--address XX:XX:XX:XX:XX:XX] [--le-only] <backend index>"
  opts.on("--address ADDRESS", /\A\h\h(:\h\h){5}\z/) { |a| options[:address] = a }
  opts.on("--le-only") { options[:le_only] = true }
end.parse!
abort "usage: #{$0} [--address XX:XX:XX:XX:XX:XX] [--le-only] <backend index>" unless ARGV.size == 1

proxy = VhciProxy.new(Integer(ARGV[0]), **options).start
puts "hci#{proxy.index}: #{proxy.address}#{' LE only' if options[:le_only]}, over hci#{proxy.backend}"
begin
  $stdin.each_line do |line|
    case line.strip
    when "m"
      proxy.reopen(occupy_old_index: true)
      puts "hci#{proxy.index} (dummy on hci#{proxy.dummy_index})"
    when "r"
      proxy.reopen(occupy_old_index: false)
      puts "hci#{proxy.index}"
    when "f"
      proxy.release_dummy
      puts "dummy released"
    when "q"
      break
    end
  end
rescue Interrupt
  nil
ensure
  proxy.stop
end
