# frozen_string_literal: true

# Child process for spec/fake_runtime/fork_launch_spec.rb: the spec process has
# used the SDK and must not fork. Usage:
#   ruby -Ilib fork_launch.rb <home> <capability-variant> <parent-step> <name>
#
# The parent takes one step that may spawn `msb` (<parent-step>: "launched"
# boots a sandbox and keeps it running across the fork, "failed_launch" asks
# for a capability the fake runtime withholds so create fails after the
# runtime probe, "listed" only reads the catalog), then forks. The child
# launches a sandbox of its own and leaves through a normal `exit`; then the
# parent stops its sandbox. The parent does not stop a sandbox right before
# forking: the cache sweep a stop leaves running is a documented fork limit
# (DESIGN.md, Fork safety), not what this probe pins. The child writes one
# JSON line per step to a pipe, so the steps it finished survive if it dies.
# Prints one JSON line.
require "json"
require "microsandbox"
require_relative "fake_runtime"

home, variant, step, name = ARGV
FakeRuntime.setup!(home, capabilities: variant)
# The runtime is the fake one; never try to provision a real one.
Microsandbox.define_singleton_method(:ensure_runtime!) { nil }

def attempt
  yield
rescue Microsandbox::Error => e
  {"error" => e.class.name, "message" => e.message}
end

sandbox = nil
parent = case step
when "launched"
  attempt do
    sandbox = Microsandbox::Sandbox.create("#{name}-parent", image: FakeRuntime.rootfs, network: "none")
    sandbox.exec("echo", ["parent"]).stdout
  end
when "failed_launch"
  attempt { Microsandbox::Sandbox.create("#{name}-parent", image: FakeRuntime.rootfs, http: {format: "json"}) }
when "listed"
  attempt { Microsandbox::Sandbox.list.sandboxes.size }
else
  abort "unknown parent step #{step.inspect}"
end

reader, writer = IO.pipe
child = fork do
  reader.close
  writer.sync = true
  writer.puts JSON.generate("pid" => Process.pid)
  own = attempt do
    Microsandbox::Sandbox.create("#{name}-child", image: FakeRuntime.rootfs, network: "none") do |sb|
      sb.exec("echo", ["from", "the", "child"]).stdout
    end
  end
  writer.puts JSON.generate("own" => own)
  writer.close
  exit
end

writer.close
steps = reader.read.lines.map { |line| JSON.parse(line) }.reduce({}, :merge)
_, status = Process.wait2(child)
parent_stop = if sandbox
  attempt do
    sandbox.stop
    "stopped"
  end
end
FakeRuntime.kill_relays!

puts JSON.generate(
  parent: parent, parent_stop: parent_stop,
  child: steps, child_exit: status.exitstatus, child_signal: status.termsig
)
