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
    # Its start and output events arrive now and stay queued, unread.
    streamed = sb.exec_stream("/bin/sh", ["-c", "echo started; sleep 60"])
    sleep 0.5

    stop_in_another_process(name)
    expect(state(name)).to eq([:stopped, id])
    expect(sb.holds_running_run?).to be(false)

    not_running = Microsandbox::SandboxNotRunningError
    # Data queued before the stop is not handed over after it: the very next
    # chunk or event raises, and the handle keeps raising.
    delivered = 0
    expect { reader.each { |chunk| delivered += chunk.bytesize } }.to raise_error(not_running)
    expect(delivered).to eq(0)
    expect { reader.each { |_chunk| nil } }.to raise_error(not_running)
    events = []
    expect { streamed.each { |event| events << event } }.to raise_error(not_running)
    expect(events).to be_empty
    # A write fails, and so does the close after it (not a filesystem error).
    expect { writer.write("b" * 65_536) }.to raise_error(not_running)
    expect { writer.close }.to raise_error(not_running)
    expect { long_exec.wait }.to raise_error(not_running)

    expect_guest_operations_refused(sb)
    sleep 1
    expect(state(name)).to eq([:stopped, id])
  end

  # No grace period: the catalog says draining, and the very next item, send
  # or control call on every open handle raises, with nothing delivered.
  it "stops every open stream and handle at a drain, from the very next call" do
    name = boot
    sb = Microsandbox::Sandbox.get(name).connect(timeout: 5)
    sb.shell("dd if=/dev/urandom of=/root/three bs=1M count=3 2>/dev/null")
    reader = sb.fs.read_stream("/root/three")
    expect(reader.each { |chunk| break chunk }.bytesize).to be > 0
    streamed = sb.exec_stream("/bin/sh", ["-c", "seq 20000; sleep 60"])
    expect(streamed.each { |event| break event }).to be_a(Microsandbox::ExecEvent)
    writer = sb.fs.write_stream("/root/sink")
    writer.write("a" * 1024)
    untouched = sb.exec_stream("/bin/sleep", ["60"])

    Microsandbox::Sandbox.get(name).request_drain
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
    while Microsandbox::Sandbox.get(name).status == :running
      break if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.001
    end
    expect(Microsandbox::Sandbox.get(name).status).not_to eq(:running)

    not_running = Microsandbox::SandboxNotRunningError
    delivered = 0
    expect { reader.each { |chunk| delivered += chunk.bytesize } }.to raise_error(not_running)
    expect(delivered).to eq(0)
    events = []
    expect { streamed.each { |event| events << event } }.to raise_error(not_running)
    expect(events).to be_empty
    expect { streamed.signal(0) }.to raise_error(not_running)
    expect { untouched.signal(0) }.to raise_error(not_running)
    expect { writer.write("b") }.to raise_error(not_running)
    expect { writer.close }.to raise_error(not_running)
  end

  # A crash records nothing in the catalog: the runtime process is just gone.
  # The checks must notice that from the process itself, not from the catalog
  # (which still says running) or the PID (which another process may reuse).
  it "stops open streams at a runtime crash nothing recorded" do
    name = boot
    sb = Microsandbox::Sandbox.get(name).connect(timeout: 5)
    sb.shell("dd if=/dev/urandom of=/root/three bs=1M count=3 2>/dev/null")
    reader = sb.fs.read_stream("/root/three")
    expect(reader.each { |chunk| break chunk }.bytesize).to be > 0
    streamed = sb.exec_stream("/bin/sh", ["-c", "seq 20000; sleep 60"])
    expect(streamed.each { |event| break event }).to be_a(Microsandbox::ExecEvent)

    # No shell: a shell left running around pgrep would match its own pattern.
    runtime = IO.popen(["pgrep", "-f", "msb machine --name #{name} "], &:read)
      .split.map { |pid| Integer(pid) }
    expect(runtime.size).to eq(1)
    Process.kill(:KILL, runtime.first)
    sleep 0.5

    not_running = Microsandbox::SandboxNotRunningError
    delivered = 0
    expect { reader.each { |chunk| delivered += chunk.bytesize } }.to raise_error(not_running)
    expect(delivered).to eq(0)
    events = []
    expect { streamed.each { |event| events << event } }.to raise_error(not_running)
    expect(events).to be_empty
    expect(sb.holds_running_run?).to be(false)
    expect { sb.exec("/bin/true", []) }.to raise_error(not_running)
    expect(Microsandbox::Sandbox.get(name).status).not_to eq(:running)
  end

  # Each pinned handle watches its run, but the process observer behind that
  # (a kqueue or pidfd) is shared per run: keeping many finished handles must
  # not cost a descriptor each.
  it "keeps one run observer however many finished handles stay referenced" do
    name = boot
    sb = Microsandbox::Sandbox.get(name).connect(timeout: 5)
    sb.shell("echo small > /root/small")
    open_fds = -> { Dir.children("/dev/fd").size }
    GC.start
    before = open_fds.call

    kept = []
    64.times do
      reader = sb.fs.read_stream("/root/small")
      expect(reader.read).to eq("small\n")
      kept << reader
    end
    64.times do
      writer = sb.fs.write_stream("/root/sink")
      writer.write("x")
      writer.close
      kept << writer
    end
    64.times do
      exec = sb.exec_stream("/bin/echo", ["x"])
      exec.each { |_event| nil }
      kept << exec
    end
    # A fresh connection to the same run shares it too (it adds its own relay
    # connection, one descriptor).
    sb.close
    again = Microsandbox::Sandbox.get(name).connect(timeout: 5)
    reader = again.fs.read_stream("/root/small")
    reader.read
    kept << reader

    expect(kept.size).to eq(193)
    expect(open_fds.call - before).to be <= 4
  end

  # A close racing an open must not strip the returned handle of its checks:
  # the run is captured before the open, not looked up again after it.
  it "keeps the checks of a handle whose sandbox object was closed while it opened" do
    name = boot
    handles = []
    rounds = 0
    # Where the close lands in the open depends on the host's speed: vary it,
    # and keep going until some opens got past the close.
    while handles.size < 5 && rounds < 200
      rounds += 1
      sb = Microsandbox::Sandbox.get(name).connect(timeout: 5)
      opener = Thread.new do
        sb.exec_stream("/bin/sh", ["-c", "echo before; sleep 45"])
      rescue Microsandbox::SandboxNotRunningError
        nil
      end
      Thread.pass while opener.status == "run"
      sleep(rand * 0.004)
      sb.close
      handle = opener.value
      handles << handle if handle
    end
    expect(handles).not_to be_empty, "no open got past a concurrent close in #{rounds} rounds"
    stop_in_another_process(name)

    handles.each do |handle|
      events = []
      expect { handle.each { |event| events << event } }
        .to raise_error(Microsandbox::SandboxNotRunningError)
      expect(events).to be_empty
      expect { handle.wait }.to raise_error(Microsandbox::SandboxNotRunningError)
    end
  end

  it "never lets a pinned or closed object adopt the run a restarting modify would start" do
    name = boot
    handle = Microsandbox::Sandbox.get(name)
    sb = handle.connect(timeout: 5)
    closed = handle.connect(timeout: 5)
    closed.close

    [sb, closed].each do |object|
      expect { object.modify(env: {"TESTPIN" => "1"}, policy: :restart) }
        .to raise_error(Microsandbox::UnsupportedError, /pinned/)
    end
    # Refused before any change: same run, nothing restarted.
    expect(sb.holds_running_run?).to be(true)
    expect(closed.holds_running_run?).to be(false)
    expect(sb.exec("/bin/sh", ["-c", "echo ${TESTPIN:-unset}"]).stdout).to include("unset")
    expect { closed.exec("/bin/true", []) }.to raise_error(Microsandbox::SandboxNotRunningError)
  end

  # An unpinned object boots the stopped sandbox while another thread pins it.
  # pin_run waits for that start, so whichever run it pins is the run the
  # object keeps: never "not holding" at return and holding a new run later.
  it "pins one run even while a start is in progress on the same object" do
    name = unique_sandbox_name("rb-strict")
    created << name
    sb = Microsandbox::Sandbox.create(name, image: image, detached: true)
    stop_in_another_process(name)

    starter = Thread.new do
      sb.exec("/bin/true", [])
    rescue Microsandbox::Error => e
      e
    end
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 30
    # Handle status is a snapshot taken at lookup, so look up each time.
    while starter.alive? && Microsandbox::Sandbox.get(name).status != :starting
      break if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.01
    end
    sb.pin_run
    held_at_pin = sb.holds_running_run?
    starter.join
    expect(sb.holds_running_run?).to eq(held_at_pin)
    if held_at_pin
      expect(sb.exec("/bin/true", []).exit_code).to eq(0)
    else
      expect { sb.exec("/bin/true", []) }.to raise_error(Microsandbox::SandboxNotRunningError)
      expect(Microsandbox::Sandbox.get(name).status).not_to eq(:running)
    end
  end

  # close releases the object's connection; it is not a stop. Work opened
  # before it keeps its own results.
  it "keeps definite results of work opened before close" do
    name = boot
    sb = Microsandbox::Sandbox.get(name).connect(timeout: 5)
    timed = sb.exec_stream("/bin/sleep", ["10"], timeout: 0.2)
    sb.close
    expect { timed.wait }.to raise_error(Microsandbox::ExecTimeoutError)
    expect(Microsandbox::Sandbox.get(name).connect(timeout: 5).exec("/bin/true", []).exit_code).to eq(0)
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
      # The limit itself was reached, not some unrelated early failure.
      expect(held.size).to be >= 127

      held.each(&:close)
      # The relay frees a slot once it sees the connection closed, which can
      # take a moment; garbage collection stays off throughout.
      again = nil
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
      until again
        begin
          again = handle.connect(timeout: 3)
        rescue Microsandbox::Error
          raise if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
          sleep 0.1
        end
      end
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

  it "refuses to close an owner until its run has ended" do
    name = unique_sandbox_name("rb-strict")
    created << name
    owner = Microsandbox::Sandbox.create(name, image: image)
    expect(owner.owns_lifecycle?).to be(true)
    expect { owner.close }.to raise_error(Microsandbox::SandboxStillRunningError)
    expect(owner.exec("/bin/true", []).exit_code).to eq(0)

    owner.stop_with_timeout(30)
    expect(owner.owns_lifecycle?).to be(true)
    expect { owner.close }.not_to raise_error
    expect(Microsandbox::Sandbox.get(name).status).to eq(:stopped)
  end
end
