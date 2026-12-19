# Cut spec/fixtures/btmon_vhci_e2e.log from a vhci e2e capture (the
# btmon_vhci_e2e.log.gz spec/vhci/e2e_spec.rb saves): every frame from the
# start up to the first whose header timestamp is later than <end time>, cut on
# frame boundaries (a frame starts at a line whose first character is not
# whitespace, BtmonHandler's new-message rule). Prints the invariants the
# fixture's README records.
# Usage: ruby ci/vhci/cut-fixture.rb <capture.log.gz> <HH:MM:SS.ffffff> <output>
require "zlib"
require "digest"

capture, stop, out = ARGV
abort "usage: #{$0} <capture.log.gz> <HH:MM:SS.ffffff> <output>" unless capture && stop && out

kept = []
Zlib::GzipReader.open(capture) do |gz|
  gz.each_line do |line|
    if line.match?(/\A\S/) && (time = line[/ \d{4}-\d\d-\d\d (\d\d:\d\d:\d\d\.\d+)\s*\z/, 1]) && time > stop
      break
    end
    kept << line
  end
end
File.binwrite(out, kept.join)
data = File.binread(out)
puts "#{kept.size} lines, #{data.bytesize} bytes, sha256 #{Digest::SHA256.hexdigest(data)}"
