# frozen_string_literal: true

require_relative "fake_runtime_helper"

# Runtime v0.8.6 (upstream #2244) checks every per-exec and per-attach `env:`
# pair the way sandbox-level `env:` is checked at create: an empty key, a key
# containing `=` or NUL, or a value containing NUL raises InvalidConfigError
# before any request reaches the guest. Empty values and values containing `=`
# stay accepted.
RSpec.describe "exec and attach env: validation", :fake_runtime do
  # Each example boots its own sandbox: the fake-runtime hooks kill every relay
  # after each example.
  let(:sandbox) { Microsandbox::Sandbox.create(unique_sandbox_name("fr-env"), image: FakeRuntime.rootfs) }

  after { sandbox.stop }

  {
    "an empty key" => {"" => "x"},
    "a key containing =" => {"A=B" => "x"},
    "a key containing NUL" => {"A\0B" => "x"},
    "a value containing NUL" => {"K" => "a\0b"},
    "one bad pair among good ones" => {"OK" => "1", "BAD=KEY" => "2"}
  }.each do |label, env|
    it "refuses #{label} on every exec and attach entry point" do
      calls = {
        exec: -> { sandbox.exec("echo", ["x"], env:) },
        shell: -> { sandbox.shell("echo x", env:) },
        exec_default: -> { sandbox.exec_default(env:) },
        exec_stream: -> { sandbox.exec_stream("echo", ["x"], env:) },
        shell_stream: -> { sandbox.shell_stream("echo x", env:) },
        exec_default_stream: -> { sandbox.exec_default_stream(env:) },
        attach: -> { sandbox.attach("sh", env:) },
        attach_default: -> { sandbox.attach_default(env:) }
      }
      aggregate_failures do
        calls.each do |name, call|
          expect { call.call }.to raise_error(Microsandbox::InvalidConfigError, /env (key|value)/),
            "#{name} did not refuse #{env.inspect}"
        end
      end
      # Nothing reached the guest: the sandbox still runs a plain exec.
      expect(sandbox.exec("echo", ["after"]).stdout).to eq("after\n")
    end
  end

  it "still accepts an empty value and a value containing =" do
    output = sandbox.exec("echo", ["ok"], env: {"EMPTY" => "", "EQ" => "v=x"})
    expect(output.exit_code).to eq(0)
    expect(output.stdout).to eq("ok\n")
  end
end
