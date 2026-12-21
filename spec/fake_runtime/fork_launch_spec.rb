# frozen_string_literal: true

require_relative "fake_runtime_helper"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"

# A forked child launches a sandbox of its own after the parent has spawned
# `msb` (a launch, or only the runtime probe of a launch that then failed).
# Runtime v0.8.6 collects `msb` children through a per-process reaper thread; a
# child inherits the parent's reaper state but not its thread, and on macOS the
# child's first launch used to die with SIGTRAP. The SDK core this gem builds
# against restarts the reaper in a forked child, so every case below must exit
# normally with the child's own sandbox working.
RSpec.describe "launching a sandbox in a forked child", :fake_runtime do
  def run_probe(variant, step)
    Dir.mktmpdir("msb-rb-", "/tmp") do |home|
      script = File.expand_path("../support/fake_runtime/fork_launch.rb", __dir__)
      env = {"MSB_HOME" => home, "MSB_PATH" => nil, "MSB_LIBKRUNFW_PATH" => nil, "FAKE_RELAY_LOG" => nil}
      out, err, status = Open3.popen3(env, RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__),
        script, home, variant, step, unique_sandbox_name("fr-fl"), pgroup: true) do |stdin, stdout, stderr, waiter|
        stdin.close
        streams = [stdout, stderr].map { |io| Thread.new { io.read } }
        unless waiter.join(60)
          Process.kill("KILL", -waiter.pid) # the probe and its forked child
          waiter.join
          raise "fork probe did not finish within 60s (killed): #{streams.last.value}"
        end
        [*streams.map(&:value), waiter.value]
      end
      expect(status).to be_success, "probe failed: #{err}\n#{out}"
      [JSON.parse(out.lines.last), "#{out}\n#{err}"]
    end
  end

  it "works while the parent has a sandbox running" do
    report, log = run_probe("default", "launched")
    expect(report["parent"]).to eq("parent\n"), log
    expect(report).to include("child_exit" => 0, "child_signal" => nil), log
    expect(report["child"]["own"]).to eq("from the child\n"), log
    expect(report["parent_stop"]).to eq("stopped"), log
  end

  it "works after a parent launch failed once the runtime was probed" do
    report, log = run_probe("no_http_json", "failed_launch")
    expect(report["parent"]).to include("error" => "Microsandbox::UnsupportedError"), log
    expect(report).to include("child_exit" => 0, "child_signal" => nil), log
    expect(report["child"]["own"]).to eq("from the child\n"), log
  end

  it "works when the parent only read the catalog" do
    report, log = run_probe("default", "listed")
    expect(report["parent"]).to eq(0), log
    expect(report).to include("child_exit" => 0, "child_signal" => nil), log
    expect(report["child"]["own"]).to eq("from the child\n"), log
  end
end
