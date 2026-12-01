# frozen_string_literal: true

# Child process for launch_contract_spec: the local backend captures the msb
# path once per process, so each capability set the fake runtime advertises
# needs a process of its own.
# Usage: ruby -Ilib launch_probe.rb <home> <capability-variant> <sandbox-name> <create-opts-json>
#
# Sets up the fake runtime under <home> advertising <capability-variant>, tries
# `Sandbox.create(<sandbox-name>, **opts)`, and prints one JSON line with what
# happened (and the argv the fake runtime was launched with).
require "json"
require "microsandbox"
require_relative "fake_runtime"

home, variant, name, opts_json = ARGV
# FAKE_FRESH_HOME=1: leave <home>/sandboxes for the SDK to create.
FakeRuntime.setup!(home, capabilities: variant, sandboxes_dir: ENV["FAKE_FRESH_HOME"] != "1")
# The runtime is the fake one; never try to provision a real one.
Microsandbox.define_singleton_method(:ensure_runtime!) { nil }

opts = JSON.parse(opts_json || "{}").transform_keys(&:to_sym)
report = {}
begin
  sandbox = Microsandbox::Sandbox.create(name, image: FakeRuntime.rootfs, **opts)
  report[:outcome] = "created"
  report[:echo] = sandbox.exec("echo", ["ok"]).stdout
  report[:local_runtime_version] = sandbox.local_runtime_version
  sandbox.stop
rescue Microsandbox::Error => e
  report[:outcome] = "error"
  report[:error_class] = e.class.name
  report[:message] = e.message
end
started = FakeRuntime.log_lines.find { |l| l.include?("started;") }
report[:relay_args] = started && JSON.parse(started[/args=(\[.*?\]) agent_sock=/, 1])
report[:lifecycle_lock_fd] = started && started[/lifecycle_lock_fd=(\w+)/, 1]
sandboxes = File.join(home, "sandboxes")
report[:sandboxes_mode] = File.directory?(sandboxes) ? File.stat(sandboxes).mode & 0o7777 : nil
FakeRuntime.kill_relays!
puts JSON.generate(report)
