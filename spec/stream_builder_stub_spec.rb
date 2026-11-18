require 'spec_helper'
require 'open3'
require 'rbconfig'

# The open source build ships only the stub, and Runner#start registers the
# GATT metrics with whichever StreamBuilder is loaded. The stub is loaded in a
# child process of its own, because the spec process may already have the
# full Stream Builder add-on as BlueHydra::StreamBuilder.
describe "BlueHydra::StreamBuilder stub" do
  it "the open source stub accepts register_timed_metrics and never calls the source" do
    stub = File.expand_path("../lib/blue_hydra/stream_builder_stub.rb", __dir__)
    script = <<~RUBY
      module BlueHydra
        def self.stream_builder_debug = false
      end
      require ARGV.fetch(0)
      stream_builder = BlueHydra::StreamBuilder
      p [stream_builder.respond_to?(:register_timed_metrics),
         stream_builder.register_timed_metrics("gatt", -> { raise "called" }),
         stream_builder.flush_device_sync_counts!]
    RUBY

    output, status = Open3.capture2e({ "RUBYOPT" => nil }, RbConfig.ruby, "-e", script, stub)

    expect(status).to be_success, output
    expect(output).to eq("[true, nil, nil]\n")
  end
end
