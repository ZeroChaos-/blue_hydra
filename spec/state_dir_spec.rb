require 'spec_helper'
require 'open3'
require 'rbconfig'
require 'tmpdir'

describe "BlueHydra.state_dir" do
  let(:root) { File.expand_path("..", __dir__) }

  # Moving a corrupt database aside must not reach for another one.
  it "moves only the state directory's own database aside when it is corrupt" do
    Dir.mktmpdir do |dir|
      state, cwd = %w[state cwd].map { |name| File.join(dir, name).tap { |path| Dir.mkdir(path) } }
      File.write(File.join(state, "blue_hydra.yml"), "file: /dev/null\n")
      File.write(File.join(state, "blue_hydra.db"), "not a database " * 500)
      File.write(File.join(cwd, "blue_hydra.db"), "someone's devices")
      script = "module BlueHydra; @@state_dir = #{state.inspect}; end; " \
               "$:.unshift #{File.join(root, 'lib').inspect}; require 'blue_hydra'"
      output, status = Open3.capture2e(RbConfig.ruby, "-e", script, chdir: cwd)

      expect(status.exitstatus).to eq(1), output
      expect(File.exist?(File.join(state, "blue_hydra.db.corrupt"))).to be(true), output
      expect(Dir.children(cwd)).to eq(["blue_hydra.db"])
    end
  end
end
