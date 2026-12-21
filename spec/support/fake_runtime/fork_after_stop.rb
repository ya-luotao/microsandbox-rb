# frozen_string_literal: true

# Child process for spec/fake_runtime/fork_after_stop_spec.rb: the spec process
# has used the SDK and must not fork. Usage:
#   ruby -Ilib fork_after_stop.rb <home> <name> <rounds> <child-timeout>
#
# Each round the parent boots a sandbox, stops it and forks straight away; the
# child boots, uses and stops a sandbox of its own and leaves through a normal
# `exit`. A stop leaves the core's cache sweep registered, with a worker that
# takes the registry's lock a few times, for a moment after it returns, so the
# fork lands while that sweep is registered. A child still running after
# <child-timeout> seconds is killed and reported as hung. The child writes its
# result to a pipe. Prints one JSON line.
require "json"
require "microsandbox"
require_relative "fake_runtime"

home, name, rounds, child_timeout = ARGV
FakeRuntime.setup!(home)
# The runtime is the fake one; never try to provision a real one.
Microsandbox.define_singleton_method(:ensure_runtime!) { nil }

def attempt
  yield
rescue Microsandbox::Error => e
  {"error" => e.class.name, "message" => e.message}
end

def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

results = Integer(rounds).times.map do |round|
  parent = attempt do
    Microsandbox::Sandbox.create("#{name}-p#{round}", image: FakeRuntime.rootfs, network: "none").stop
    "stopped"
  end

  reader, writer = IO.pipe
  child = fork do
    reader.close
    writer.sync = true
    own = attempt do
      sandbox = Microsandbox::Sandbox.create("#{name}-c#{round}", image: FakeRuntime.rootfs, network: "none")
      output = sandbox.exec("echo", ["child"]).stdout
      sandbox.stop
      output
    end
    writer.puts JSON.generate("own" => own)
    writer.close
    exit
  end
  writer.close

  deadline = now + Float(child_timeout)
  until (status = Process.wait2(child, Process::WNOHANG)&.last) || now > deadline
    sleep 0.01
  end
  hung = status.nil?
  if hung
    Process.kill("KILL", child)
    _, status = Process.wait2(child)
  end
  line = reader.read.lines.last
  reader.close
  {
    "round" => round, "parent" => parent, "hung" => hung,
    "child" => line && JSON.parse(line), "child_exit" => status.exitstatus, "child_signal" => status.termsig
  }
end
FakeRuntime.kill_relays!

puts JSON.generate(
  rounds: results.size,
  hung: results.select { |result| result["hung"] }.map { |result| result["round"] },
  results: results
)
