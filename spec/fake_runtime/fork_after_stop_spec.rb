# frozen_string_literal: true

require_relative "fake_runtime_helper"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"

# A forked child boots and stops a sandbox of its own right after its parent
# stopped one. A stop leaves the core's cache sweep running for a moment after
# it returns; the child inherits the sweep registry (and its lock, if the
# parent's worker held it at the fork) but not the worker. The core this gem
# builds against keeps that registry per process (DESIGN.md "Core patches",
# 3), so the child's stop never waits on its parent's sweep. Against the
# unpatched core about one round in three hangs on macOS (15 of 40 in one
# run), so 25 rounds catch a regression on practically every run; the core's
# own unit tests stage the held lock and the registered sweep deterministically.
RSpec.describe "forking right after a stop", :fake_runtime do
  it "lets the child boot and stop its own sandbox every time" do
    rounds = 25
    Dir.mktmpdir("msb-rb-", "/tmp") do |home|
      script = File.expand_path("../support/fake_runtime/fork_after_stop.rb", __dir__)
      env = {"MSB_HOME" => home, "MSB_PATH" => nil, "MSB_LIBKRUNFW_PATH" => nil, "FAKE_RELAY_LOG" => nil}
      out, err, status = Open3.popen3(env, RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__),
        script, home, unique_sandbox_name("fr-fs"), rounds.to_s, "10", pgroup: true) do |stdin, stdout, stderr, waiter|
        stdin.close
        streams = [stdout, stderr].map { |io| Thread.new { io.read } }
        unless waiter.join(240)
          Process.kill("KILL", -waiter.pid) # the probe and its forked child
          waiter.join
          raise "fork probe did not finish within 240s (killed): #{streams.last.value}"
        end
        [*streams.map(&:value), waiter.value]
      end
      expect(status).to be_success, "probe failed: #{err}\n#{out}"
      report = JSON.parse(out.lines.last)
      log = "#{out}\n#{err}"

      expect(report["rounds"]).to eq(rounds)
      expect(report["hung"]).to eq([]), log
      report["results"].each do |result|
        expect(result["parent"]).to eq("stopped"), log
        expect(result).to include("child_exit" => 0, "child_signal" => nil), log
        expect(result["child"]).to eq("own" => "child\n"), log
      end
    end
  end
end
