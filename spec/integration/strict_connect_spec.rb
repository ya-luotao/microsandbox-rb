# frozen_string_literal: true

require "open3"
require "rbconfig"

# Real microVM coverage for the strict connection (0.22.0):
# `SandboxHandle#connect`, `Sandbox#pin_run`, `#run_pinned?`,
# `#holds_running_run?` and `#close`. A pinned sandbox must never boot a VM
# that was stopped elsewhere, and must not follow a later run. "Elsewhere" is a
# separate Ruby process here, as it is for the callers this exists for.
# Opt-in via MICROSANDBOX_INTEGRATION=1.
RSpec.describe "strict connect (pinned runs)", :integration do
  let(:image) { default_test_image }
  let(:lib) { File.expand_path("../../lib", __dir__) }
  let(:created) { [] }

  after do
    created.each do |name|
      Microsandbox::Sandbox.get(name).kill_with_timeout(15)
    rescue Microsandbox::Error
      nil
    ensure
      begin
        Microsandbox::Sandbox.remove(name)
      rescue Microsandbox::Error
        nil
      end
    end
  end

  # A detached sandbox, so no object in this process owns (or stops) it.
  def boot(name = unique_sandbox_name("rb-strict"))
    created << name
    Microsandbox::Sandbox.create(name, image: image, detached: true)
    name
  end

  def stop_in_another_process(name)
    code = 'require "microsandbox"; Microsandbox::Sandbox.get(ARGV[0]).stop_with_timeout(30)'
    _out, err, status = Open3.capture3(RbConfig.ruby, "-I", lib, "-e", code, name)
    raise "stopping #{name} elsewhere failed: #{err}" unless status.success?
  end

  def state(name)
    h = Microsandbox::Sandbox.get(name)
    [h.status, h.id]
  end

  # Every guest operation a caller could make after the stop.
  def expect_guest_operations_refused(sb)
    not_running = Microsandbox::SandboxNotRunningError
    expect { sb.exec("/bin/true", []) }.to raise_error(not_running)
    expect { sb.shell("true") }.to raise_error(not_running)
    expect { sb.exec_stream("/bin/true", []) }.to raise_error(not_running)
    expect { sb.fs.read("/etc/hostname") }.to raise_error(not_running)
    expect { sb.fs.write("/tmp/after-stop", "x") }.to raise_error(not_running)
    expect { sb.fs.exists?("/etc/hostname") }.to raise_error(not_running)
    expect { sb.fs.read_stream("/etc/hostname") }.to raise_error(not_running)
    expect { sb.ping }.to raise_error(not_running)
    expect { sb.touch }.to raise_error(not_running)
  end

  it "refuses a stopped sandbox without starting it" do
    name = boot
    handle = Microsandbox::Sandbox.get(name)
    handle.stop_with_timeout(30)
    id = handle.id

    expect { handle.connect(timeout: 5) }.to raise_error(Microsandbox::SandboxNotRunningError)
    sleep 1
    expect(state(name)).to eq([:stopped, id])
  end

  it "refuses a handle whose name was recreated, leaving the new sandbox alone" do
    name = boot
    stale = Microsandbox::Sandbox.get(name)
    Microsandbox::Sandbox.create(name, image: image, detached: true, replace: true)
    fresh_id = Microsandbox::Sandbox.get(name).id
    expect(fresh_id).not_to eq(stale.id)

    expect { stale.connect(timeout: 5) }.to raise_error(Microsandbox::SandboxReplacedError)
    expect(state(name)).to eq([:running, fresh_id])
  end

  it "connects pinned, and once the sandbox is stopped elsewhere only raises, in flight or new" do
    name = boot
    sb = Microsandbox::Sandbox.get(name).connect(timeout: 5)
    id = sb.id
    expect(sb.run_pinned?).to be(true)
    expect(sb.owns_lifecycle?).to be(false)
    expect(sb.holds_running_run?).to be(true)
    expect(sb.exec("echo", ["live"]).stdout).to include("live")

    # Operations open across the stop: a large read stream with one chunk
    # taken, a write stream, a long exec, and an exec stream being read.
    sb.shell("dd if=/dev/urandom of=/root/big bs=1M count=32 2>/dev/null")
    reader = sb.fs.read_stream("/root/big")
    first_chunk = reader.each { |chunk| break chunk }
    expect(first_chunk.bytesize).to be > 0
    writer = sb.fs.write_stream("/root/sink")
    writer.write("a" * 65_536)
    long_exec = sb.exec_stream("/bin/sleep", ["60"])
    streamed = sb.exec_stream("/bin/sh", ["-c", "echo started; sleep 60"])

    stop_in_another_process(name)
    expect(state(name)).to eq([:stopped, id])
    expect(sb.holds_running_run?).to be(false)

    not_running = Microsandbox::SandboxNotRunningError
    # Chunks already delivered may still be read; the stream must end in an
    # error, never in a quiet (truncated) end of file.
    expect { reader.each { |_chunk| nil } }.to raise_error(not_running)
    expect {
      writer.write("b" * 65_536)
      writer.close
    }.to raise_error(not_running)
    expect { long_exec.wait }.to raise_error(not_running)
    expect { streamed.each { |_event| nil } }.to raise_error(not_running)

    expect_guest_operations_refused(sb)
    sleep 1
    expect(state(name)).to eq([:stopped, id])
  end

  it "makes the creating process's own object strict with create(...).pin_run" do
    name = unique_sandbox_name("rb-strict")
    created << name
    sb = Microsandbox::Sandbox.create(name, image: image, detached: true).pin_run
    expect(sb.run_pinned?).to be(true)
    expect(sb.exec("/bin/true", []).exit_code).to eq(0)
    id = sb.id

    stop_in_another_process(name)
    expect_guest_operations_refused(sb)
    sleep 1
    expect(state(name)).to eq([:stopped, id])
  end

  # The behaviour pin_run exists to remove: without it, the next operation on
  # the same object boots the stopped sandbox again under this process.
  it "leaves an unpinned object restarting a sandbox stopped elsewhere (unchanged)" do
    name = unique_sandbox_name("rb-strict")
    created << name
    sb = Microsandbox::Sandbox.create(name, image: image, detached: true)
    expect(sb.run_pinned?).to be(false)

    stop_in_another_process(name)
    expect(sb.exec("echo", ["again"]).stdout).to include("again")
    expect(Microsandbox::Sandbox.get(name).status).to eq(:running)
  end

  it "does not follow a run started after its own; a fresh connect does" do
    name = boot
    sb = Microsandbox::Sandbox.get(name).connect(timeout: 5)
    stop_in_another_process(name)
    Microsandbox::Sandbox.get(name).connect_or_start(detached: true)

    expect { sb.exec("/bin/true", []) }.to raise_error(Microsandbox::SandboxNotRunningError)
    expect(sb.holds_running_run?).to be(false)
    fresh = Microsandbox::Sandbox.get(name).connect(timeout: 5)
    expect(fresh.exec("/bin/true", []).exit_code).to eq(0)
  end

  # The race S0 ran 90 times: a stop lands while connect and guest operations
  # are in progress. Whatever each attempt reports, the sandbox stays stopped.
  it "never boots a sandbox again when its stop races connect and guest operations" do
    rounds = Integer(ENV.fetch("STRICT_RACE_ROUNDS", "5"))
    rounds.times do
      name = boot
      handle = Microsandbox::Sandbox.get(name)
      id = handle.id
      code = 'sleep(rand * 0.3); require "microsandbox"; Microsandbox::Sandbox.get(ARGV[0]).stop_with_timeout(30)'
      stopper = Process.spawn(RbConfig.ruby, "-I", lib, "-e", code, name)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 30
      while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        begin
          sb = handle.connect(timeout: 2)
          begin
            sb.exec("/bin/true", [])
            sb.fs.exists?("/etc")
          ensure
            # Leaked connections fill the relay's client slots, and a full
            # relay also refuses the other process's graceful stop.
            sb.close
          end
        rescue Microsandbox::Error
          break if Microsandbox::Sandbox.get(name).status == :stopped
        end
      end
      Process.wait(stopper)
      expect($?).to be_success, "the stopping process failed, so the race was not exercised"
      sleep 0.5
      expect(state(name)).to eq([:stopped, id])
    end
  end

  it "close frees relay connections without garbage collection" do
    name = boot
    handle = Microsandbox::Sandbox.get(name)
    GC.disable
    begin
      # Fill the relay's client slots (128 in msb 0.8) until a connect fails.
      held = []
      refused = nil
      200.times do
        held << handle.connect(timeout: 3)
      rescue Microsandbox::Error => e
        refused = e
        break
      end
      expect(refused).not_to be_nil, "200 connections were all accepted; the relay limit is gone"

      held.each(&:close)
      again = handle.connect(timeout: 3)
      expect(again.exec("/bin/true", []).exit_code).to eq(0)
      again.close
    ensure
      GC.enable
    end

    closed = held.first
    expect(closed.run_pinned?).to be(true)
    expect(closed.holds_running_run?).to be(false)
    expect { closed.exec("/bin/true", []) }.to raise_error(Microsandbox::SandboxNotRunningError)
    expect { closed.close }.not_to raise_error
    expect(Microsandbox::Sandbox.get(name).status).to eq(:running)
  end

  it "refuses to close an object that owns its sandbox's lifecycle" do
    name = unique_sandbox_name("rb-strict")
    created << name
    owner = Microsandbox::Sandbox.create(name, image: image)
    expect(owner.owns_lifecycle?).to be(true)
    expect { owner.close }.to raise_error(Microsandbox::SandboxStillRunningError)
    expect(owner.exec("/bin/true", []).exit_code).to eq(0)
  ensure
    owner&.stop_with_timeout(30)
  end
end
