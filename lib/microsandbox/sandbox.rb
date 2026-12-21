# frozen_string_literal: true

require "json"
require "pathname"

module Microsandbox
  # A controllable handle to a sandbox, returned by {Sandbox.get}, {Sandbox.list},
  # and {Sandbox.list_with}. Carries a metadata snapshot (captured when fetched)
  # plus the fine-grained lifecycle surface — `stop_with_timeout`, `request_stop`,
  # `request_kill`, `request_drain`, `wait_until_stopped` — that mirrors the
  # official SDKs' `SandboxHandle`. (The live {Sandbox} from {Sandbox.create}/
  # {Sandbox.start} carries only the high-level `stop`/`kill`/`drain`/`wait`.)
  #
  # As of v0.5.8 this replaces the old read-only `SandboxInfo` (kept as a
  # deprecated constant alias); `#status` here is a synchronous snapshot.
  class SandboxHandle
    def initialize(native)
      @native = native
    end

    # @return [String]
    def name = @native.name

    # The opaque, backend-assigned identity of the persisted sandbox this handle
    # is bound to (runtime v0.6.16). Unlike {#name} — a reusable label — it is
    # stable for the sandbox's lifetime and changes once the same name is
    # removed and recreated; the convergent operations below compare against it
    # before acting.
    # @return [String]
    def id = @native.id

    # @return [Symbol] :created, :starting, :running, :draining, :paused,
    #   :stopped, or :crashed (a snapshot, captured when this handle was fetched)
    def status = @native.status.to_sym

    # Whether the fetch-time {#status} snapshot is `:running` / `:stopped`.
    # Like {#status}, these do NOT refresh: to observe a state change after
    # {#request_stop}/{#request_kill}/{#request_drain}, use {#wait_until_stopped}
    # or re-fetch the handle with {Sandbox.get}.
    def running? = status == :running
    def stopped? = status == :stopped

    # @return [Time, nil]
    def created_at
      ms = @native.created_at_ms
      Microsandbox.time_from_ms(ms)
    end

    # @return [Time, nil]
    def updated_at
      ms = @native.updated_at_ms
      Microsandbox.time_from_ms(ms)
    end

    # Request a graceful shutdown and wait, without a deadline, until the
    # runtime has released the sandbox. Since runtime v0.7 nothing escalates to
    # a kill: bound the wait with {#stop_with_timeout}, force it with {#kill}.
    # @return [nil]
    def stop
      @native.stop
      nil
    end

    # Request a graceful shutdown and wait at most `timeout` seconds (one
    # budget for dispatch and the runtime's release). Expiry raises
    # {StopTimeoutError} and kills nothing — the shutdown may still complete
    # later; call {#kill} if it must end now. A zero budget times out before
    # the request is sent.
    # @param timeout [Numeric] seconds
    # @raise [StopTimeoutError] when the budget runs out
    # @return [nil]
    def stop_with_timeout(timeout)
      @native.stop_with_timeout(Sandbox.send(:coerce_duration, timeout, "timeout"))
      nil
    end

    # Force-kill the sandbox, then wait up to 5 seconds to observe it stopped.
    # Taking the name's transition lock first has no deadline: while another
    # lifecycle operation holds it, this waits. Use {#kill_with_timeout} for
    # one bound over the whole call.
    # @return [nil]
    def kill
      @native.kill
      nil
    end

    # Force-kill under one budget of `timeout` seconds that covers the
    # transition lock, the kill request and observing the stop. Expiry raises
    # {Error}; the sandbox may then still be running.
    # @param timeout [Numeric]
    # @return [nil]
    def kill_with_timeout(timeout)
      @native.kill_with_timeout(Sandbox.send(:coerce_duration, timeout, "timeout"))
      nil
    end

    # Send the graceful-shutdown request and return immediately, without waiting.
    # Pair with {#wait_until_stopped}.
    # @return [nil]
    def request_stop
      @native.request_stop
      nil
    end

    # Send the force-kill request and return immediately, without waiting.
    # @return [nil]
    def request_kill
      @native.request_kill
      nil
    end

    # Request a graceful drain (SIGUSR1) and return immediately, without waiting.
    # @return [nil]
    def request_drain
      @native.request_drain
      nil
    end

    # Converge on a live sandbox for this handle (runtime v0.6.16): connect
    # when it is already running, wait while it is starting, or start it when it
    # is created/stopped/crashed. A draining or paused sandbox is rejected
    # rather than raced.
    # @param detached [Boolean] applies only when a start is actually required
    # @raise [SandboxReplacedError] if the name now refers to a different sandbox
    # @return [Sandbox] the live sandbox
    def connect_or_start(detached: false)
      # May boot a microVM (the start arm), so it needs a provisioned runtime
      # just like {Sandbox.create}/{Sandbox.start}. Memoized after the first
      # call, so the extra check costs nothing on the connect arm.
      Microsandbox.ensure_runtime!
      opts = detached ? {"detached" => true} : {}
      Sandbox.new(@native.connect_or_start(opts))
    end

    # Connect to *this exact* sandbox only while it is running; never starts
    # it (contrast {#connect_or_start}). The returned sandbox is pinned to the
    # run it connected to (see {Sandbox#pin_run}): once that run stops,
    # crashes, drains or is followed by a restart, every guest operation on it
    # and on the streams and exec handles opened from it raises
    # {SandboxNotRunningError} instead of booting the VM again. It never owns
    # the run's lifecycle; release its agent connection with {Sandbox#close}.
    # Local sandboxes only.
    # @param timeout [Numeric, nil] local agent handshake timeout in seconds
    #   (the core's default is 10)
    # @raise [SandboxNotRunningError] if the sandbox is not running (including
    #   one that is draining)
    # @raise [SandboxReplacedError] if the name now refers to a different sandbox
    # @raise [UnsupportedError] for a remote (cloud) sandbox, whose run cannot
    #   be verified
    # @return [Sandbox] the pinned, live sandbox
    def connect(timeout: nil)
      opts = timeout.nil? ? {} : {"timeout" => Sandbox.send(:coerce_duration, timeout, "timeout")}
      Sandbox.new(@native.connect(opts))
    end

    # Block until *this exact* sandbox reaches +status+ (runtime v0.6.16).
    #
    # The wait is uninterruptible from Ruby: the native call blocks with the GVL
    # released and no unblock function, so Ctrl-C (and any other signal) only
    # lands once it returns. There is no built-in timeout either — the core
    # polls every 100ms forever, by design, leaving the deadline to the caller.
    # So wait only for a state this *backend* can actually reach (`:created` and
    # `:paused` are cloud-side states, unreachable locally), and if you need a
    # deadline, run this on a Thread of its own and enforce the timeout there
    # (`Timeout.timeout` around it would not fire).
    # @param status [Symbol, String] :created, :starting, :running, :draining,
    #   :paused, :stopped, or :crashed
    # @raise [ArgumentError] on an unknown status name
    # @raise [SandboxReplacedError] if the name now refers to a different sandbox
    # @return [SandboxHandle] a fresh handle observed in that state
    def wait_for_status(status)
      SandboxHandle.new(@native.wait_for_status(Sandbox.send(:coerce_status, status)))
    end

    # Stop and start *this exact* sandbox, returning the new live sandbox
    # (runtime v0.6.16). A created/stopped/crashed sandbox is started directly.
    # @param force [Boolean] force-kill instead of requesting a graceful shutdown
    # @param timeout [Numeric, nil] graceful-shutdown budget in seconds (the
    #   core's default is 10); expiry raises {StopTimeoutError} and kills
    #   nothing (runtime v0.7)
    # @param detached [Boolean] start the replacement detached
    # @raise [SandboxReplacedError] if the name now refers to a different sandbox
    # @return [Sandbox]
    def restart(force: false, timeout: nil, detached: false)
      Microsandbox.ensure_runtime!
      opts = Sandbox.send(:build_restart_opts, force: force, timeout: timeout, detached: detached)
      Sandbox.new(@native.restart(opts))
    end

    # Stop and remove *this exact* sandbox (runtime v0.6.16) — {#stop} plus
    # {Sandbox.remove} in one convergent step, with an identity check that
    # refuses to remove a same-name replacement.
    # @param force [Boolean] force-kill instead of requesting a graceful shutdown
    # @param timeout [Numeric, nil] graceful-shutdown budget in seconds (the
    #   core's default is 10); expiry raises {StopTimeoutError} and kills
    #   nothing (runtime v0.7)
    # @raise [SandboxReplacedError] if the name now refers to a different sandbox
    # @return [nil]
    def destroy(force: false, timeout: nil)
      @native.destroy(Sandbox.send(:build_destroy_opts, force: force, timeout: timeout))
      nil
    end

    # Block until the sandbox is observed in a terminal (non-running) state.
    # @return [SandboxStopResult]
    def wait_until_stopped
      SandboxStopResult.new(@native.wait_until_stopped)
    end

    # The sandbox's stored configuration as a raw JSON string (synchronous — the
    # handle already carries it, no runtime round-trip). Mirrors the Python/Node
    # `config_json`.
    # @return [String]
    def config_json
      @native.config_json
    end

    # The sandbox's stored configuration, parsed into a Hash (image, cpus,
    # memory, mounts, …). Mirrors the Python/Node `config`.
    # @return [Hash]
    def config
      JSON.parse(@native.config_json)
    end

    # Health-check the guest agent without refreshing the idle timer. Connects
    # to the running sandbox and sends `core.ping`; a stopped sandbox raises
    # {SandboxNotRunningError} (it is not started implicitly). Mirrors the
    # official SDKs' `ping`.
    # @return [PingResult]
    def ping
      PingResult.new(@native.ping)
    end

    # Explicitly refresh this sandbox's idle-activity timer. A stopped sandbox
    # raises {SandboxNotRunningError}. Mirrors the official SDKs' `touch`.
    # @return [TouchResult]
    def touch
      TouchResult.new(@native.touch)
    end

    # Plan or apply a live modification of this sandbox. See {Sandbox#modify} for
    # the full option set.
    # @return [ModificationPlan]
    def modify(**kwargs)
      opts = Sandbox.send(:build_modify_opts, **kwargs)
      ModificationPlan.new(JSON.parse(@native.modify(opts)))
    end

    # Snapshot this (stopped) sandbox. Convenience equivalent of
    # `Snapshot.create(<snapshot-name>, from_sandbox: <this sandbox>)`: the
    # artifact joins the snapshot group named after this sandbox as member
    # `name` and becomes its head (see {Snapshot} for selectors — keep the
    # returned {SnapshotInfo#id}). (`snapshot_to(path)` was removed in 0.11.0
    # with runtime v0.6.7 — for explicit placement use
    # `Snapshot.create(name, from_sandbox:, dest_dir:)`; the core picks the
    # directory beneath `dest_dir`, read it from {SnapshotInfo#path}.)
    # @param name [String] member name alias inside the snapshot group
    # @return [SnapshotInfo]
    def snapshot(name)
      SnapshotInfo.new(@native.snapshot(name.to_s))
    end

    def inspect
      "#<Microsandbox::SandboxHandle name=#{name.inspect} status=#{status}>"
    end
  end

  # @deprecated since v0.5.8. {Sandbox.get}/{Sandbox.list} now return a
  #   controllable {SandboxHandle}; this constant remains as an alias so code
  #   that referenced the old read-only metadata type by name (e.g. `is_a?`
  #   checks) still resolves. Note it is now the same class as {SandboxHandle},
  #   whose constructor takes a native handle, not the metadata Hash the old
  #   `SandboxInfo.new` accepted — construct via {Sandbox.get}/{Sandbox.list}.
  SandboxInfo = SandboxHandle

  # The terminal observation of a stopped sandbox, returned by
  # {SandboxHandle#wait_until_stopped}. Mirrors the official SDKs' `SandboxStopResult`.
  class SandboxStopResult
    # @return [String]
    attr_reader :name
    # @return [Symbol] :running, :draining, :paused, :stopped, or :crashed
    attr_reader :status
    # @return [Integer, nil] process exit code, when observed from an owned child
    attr_reader :exit_code
    # @return [Integer, nil] terminating signal, when observed from an owned child
    attr_reader :signal
    # @return [String, nil] human description of the observation source
    attr_reader :source

    def initialize(data)
      @name = data["name"]
      @status = data["status"].to_sym
      @exit_code = data["exit_code"]
      @signal = data["signal"]
      @source = data["source"]
      @observed_at_ms = data["observed_at_ms"]
    end

    def stopped? = @status == :stopped
    def crashed? = @status == :crashed

    # @return [Time] when the stopped state was observed
    def observed_at
      Microsandbox.time_from_ms(@observed_at_ms)
    end

    def inspect
      "#<Microsandbox::SandboxStopResult name=#{@name.inspect} status=#{@status}" \
        "#{" exit_code=#{@exit_code}" if @exit_code}#{" signal=#{@signal}" if @signal}>"
    end
  end

  # One page of sandbox handles, returned by {Sandbox.list} and
  # {Sandbox.list_with} — sandbox listing is cursor-paginated as of runtime
  # v0.6.8. Enumerable over its {SandboxHandle}s; fetch the following page by
  # passing {#next_cursor} to {Sandbox.list_with}.
  #
  # @example Walk every page
  #   page = Microsandbox::Sandbox.list
  #   loop do
  #     page.each { |h| puts h.name }
  #     break if page.last_page?
  #     page = Microsandbox::Sandbox.list_with(cursor: page.next_cursor)
  #   end
  class SandboxPage
    include Enumerable

    # @return [Array<SandboxHandle>] the sandboxes in this page
    attr_reader :sandboxes
    # @return [String, nil] opaque cursor for the next page; nil on the final page
    attr_reader :next_cursor

    # @api private — construct via {Sandbox.list}/{Sandbox.list_with}.
    def initialize(sandboxes, next_cursor)
      @sandboxes = sandboxes
      @next_cursor = next_cursor
    end

    def each(&) = @sandboxes.each(&)

    # @return [Integer]
    def size = @sandboxes.size
    alias_method :length, :size

    def empty? = @sandboxes.empty?

    # Whether this is the final page (no cursor to continue from).
    def last_page? = @next_cursor.nil?

    def inspect
      "#<Microsandbox::SandboxPage size=#{size} next_cursor=#{@next_cursor.inspect}>"
    end
  end

  # A running sandbox (microVM) — the primary entry point of the SDK.
  #
  # @example Block form (auto-stops on exit)
  #   Microsandbox::Sandbox.create("hello", image: "python") do |sb|
  #     out = sb.exec("python", ["-c", "print('hi')"])
  #     puts out.stdout
  #   end
  #
  # @example Manual lifecycle
  #   sb = Microsandbox::Sandbox.create("hello", image: "python")
  #   begin
  #     sb.shell("echo hi")
  #   ensure
  #     sb.stop
  #   end
  class Sandbox
    # Recognized disk-image rootfs extensions, mirroring the upstream
    # `DiskImageFormat::from_extension`/`FromStr` set. Used by {disk_image_rootfs?}
    # to gate the `fstype:`-vs-OCI check; keep in sync on a runtime-tag bump.
    DISK_IMAGE_EXTENSIONS = %w[raw qcow2 vmdk].freeze

    # The seven lifecycle states a sandbox can be observed in — the spelling
    # {Sandbox#status} / {SandboxHandle#status} return, and the accepted
    # arguments of {Sandbox#wait_for_status} / {SandboxHandle#wait_for_status}.
    STATUSES = %i[created starting running draining paused stopped crashed].freeze

    # Seconds the block forms of {create}, {connect_or_create} and {restore}
    # give the graceful stop on exit before they kill the sandbox (runtime
    # v0.7's own default graceful-stop budget). The public {#stop} still waits
    # without a deadline.
    BLOCK_STOP_TIMEOUT = 10

    # Seconds the same cleanup gives the kill that follows an expired
    # {BLOCK_STOP_TIMEOUT}, transition lock and dispatch included. Upstream's
    # kill itself waits up to 5 s for the process to exit and up to 5 s more
    # for its lifecycle lock, so a slow but successful kill needs headroom
    # above 10 s.
    BLOCK_KILL_TIMEOUT = 15
    private_constant :BLOCK_KILL_TIMEOUT

    class << self
      # Create and boot a sandbox.
      #
      # When a block is given the sandbox is yielded and stopped automatically
      # when the block returns (the block's value is returned): a graceful stop
      # with a {BLOCK_STOP_TIMEOUT} budget, then a kill with its own 15-second
      # budget, both covering the name's transition lock, so leaving the block
      # never hangs (a kill that cannot finish is reported with a warning and
      # the sandbox may still be running). Otherwise the live {Sandbox} is returned and you are
      # responsible for calling {#stop}.
      #
      # @param name [String] sandbox name (max 128 UTF-8 bytes)
      # @param image [String, nil] OCI image reference (e.g. "python")
      # @param cpus [Integer, nil] number of vCPUs
      # @param max_cpus [Integer, nil] boot-time maximum vCPU ceiling a later live
      #   {Sandbox#modify} can grow up to (defaults to `cpus`; must be >= `cpus`)
      # @param memory [Integer, nil] memory in MiB
      # @param max_memory [Integer, nil] boot-time maximum memory ceiling (MiB) a
      #   later live {Sandbox#modify} can grow up to (defaults to `memory`; must
      #   be >= `memory`)
      # @param env [Hash, nil] environment variables
      # @param workdir [String, nil] working directory inside the guest
      # @param shell [String, nil] default shell (for {#shell})
      # @param user [String, nil] default user
      # @param hostname [String, nil] guest hostname
      # @param labels [Hash, nil] metadata labels
      # @param scripts [Hash, nil] named scripts to install
      # @param entrypoint [Array<String>, nil] image ENTRYPOINT override. An
      #   explicit `[]` clears the image's ENTRYPOINT (so `exec_default` runs
      #   the CMD alone); `nil` (the default) inherits it.
      # @param cmd [Array<String>, nil] image CMD override used by
      #   default-workload execution ({Sandbox#exec_default} et al., runtime
      #   v0.6.9). Durable configuration — it does **not** execute anything at
      #   create time (`create` boots the VM only). An explicit `[]` clears the
      #   image CMD; `nil` (the default) inherits it.
      # @param ports [Hash, nil] host_port => guest_port TCP publications
      # @param ports_udp [Hash, nil] host_port => guest_port UDP publications
      # @param volumes [Hash, nil] guest_path => mount spec. Each value is a host
      #   path String (a bind mount), or a Hash: `{ bind: "/host" }`,
      #   `{ named: "vol" }`, `{ tmpfs: true, size_mib: 64 }`, or
      #   `{ disk: "/img.raw", format: "raw", fstype: "ext4" }`. Any mount may add
      #   flags `ro:`/`readonly:`, `noexec:`, `nosuid:`, `nodev:`, and (bind/named
      #   only) `stat_virtualization:` (:strict/:relaxed/:off) and
      #   `host_permissions:` (:private/:mirror). A bind mount accepts
      #   `quota_mib:` to override the runtime's default guest-write budget
      #   (4 GiB as of `v0.5.10`); the core rejects it on tmpfs/disk/named (for a
      #   named volume, set its quota via {Volume.create}). Bind/named mounts
      #   also accept `follow_root_symlinks: true` to opt out of the default-on
      #   mount-root symlink protection (runtime v0.6.7), and `uid:`/`gid:`
      #   (runtime v0.6.15) to pin the guest owner presented for host files that
      #   carry no per-file stat override — both must be given together, each an
      #   Integer in 0..4294967295, and they conflict with
      #   `stat_virtualization: :off`.
      # @param network [Array, String, Symbol, NetworkPolicy, Hash, nil] network
      #   policy. Composable profiles (`[:public]` (the default), `[:public,
      #   :private]`, `:host`, …), a terminal preset (:none, :allow_all), a
      #   {NetworkPolicy} (e.g. {NetworkPolicy.from_profiles},
      #   {NetworkPolicy.custom}), or a Hash describing a custom policy
      #   (`profiles:`, `default_egress:`, `default_ingress:`, `rules:`,
      #   `deny_domains:`, `deny_domain_suffixes:`). See {NetworkPolicy} and
      #   {Rule}. The v0.6.6 `public_only`/`non_local` presets were removed in
      #   runtime v0.6.7 — use `[:public]` / `[:public, :private]`.
      # @param dns [Hash, nil] custom DNS: `{ nameservers: [...],
      #   rebind_protection: true, query_timeout_ms: 2000 }`
      # @param tls [Hash, nil] TLS-interception tuning: `{ bypass: [...patterns],
      #   verify_upstream: true, intercepted_ports: [443, 8443], block_quic: true,
      #   upstream_ca_cert:, intercept_ca_cert:, intercept_ca_key: }` (paths). Use
      #   this to inject `secrets:` on non-443 ports or to trust a private CA.
      # @param ipv4_pool [String, nil] guest IPv4 address pool CIDR (e.g. "10.0.0.0/24")
      # @param ipv6_pool [String, nil] guest IPv6 address pool CIDR
      # @param max_tcp_connections [Integer, nil] cap on concurrent proxied TCP
      #   connections; 0 means unlimited, nil leaves the runtime default
      # @param max_udp_connections [Integer, nil] cap on concurrent UDP relay
      #   sessions; 0 means unlimited, nil leaves the runtime default
      # @param max_connections [Integer, nil] deprecated alias of
      #   `max_tcp_connections:` (warns); passing both raises ArgumentError
      # @param trust_host_cas [Boolean, nil] trust the host's CA bundle for upstream TLS
      # @param strict [Boolean, nil] strict hostname-policy mode (runtime
      #   v0.6.18; ON by default since runtime v0.7 — pass `false` to opt
      #   out): a hostname-rule allow must be backed by an
      #   inspectable request authority — plain-HTTP `Host`, or SNI/authority
      #   under TLS interception. Without that visibility (e.g. bypassed or
      #   non-intercepted HTTPS) a flow allowed only by a hostname rule is
      #   denied before the upstream dial. Create-only; `modify` cannot change it.
      # @param http [Hash, nil] how a request the network policy denies is
      #   answered (runtime v0.7). By default a denied plain-HTTP request — or
      #   an HTTPS one under TLS interception — gets a JSON `403`. Keys:
      #   `deny_response:` (Boolean; `false` closes the connection instead),
      #   `format:` (`:json`, the default, or `:text`), `network_message:` and
      #   `secret_message:` (the JSON `message` for a network-policy or a
      #   secret-policy denial; JSON format only). Create-only and local-only:
      #   a cloud create accepts only the defaults or `deny_response: false`.
      # @param rate_limiter [Hash, nil] per-sandbox egress/ingress token-bucket
      #   limits (runtime v0.6.9, local backend):
      #   `{ egress: { bandwidth: { size: 1_048_576, refill_time_ms: 1000,
      #   one_time_burst: 0 }, ops: { size: 1000, refill_time_ms: 1000 } },
      #   ingress: { ... } }`. `bandwidth` buckets meter bytes, `ops` buckets
      #   meter network frames; an omitted bucket or direction is unlimited.
      # @param proxy [OutboundProxy, Hash, nil] outbound SOCKS proxy for the
      #   sandbox's egress traffic (runtime v0.6.17, local backend):
      #   {OutboundProxy.socks4}(address, user_id:) or {OutboundProxy.socks5}
      #   (address), optionally `.credentials(username, SecretSource.env("VAR"))`
      #   — or the equivalent Hash `{ protocol: :socks5, address: "IP:port",
      #   credentials: { username:, password: { env: "VAR" } } }`. The address is
      #   dialed from the host; only the password's env var *name* is sent. The
      #   cloud backend rejects it with {UnsupportedError}. An unparseable
      #   address is rejected by the core at create time with
      #   {InvalidConfigError}, before any boot.
      # @param vsock [Hash, Array, nil] host sockets exposed on guest-to-host
      #   vsock ports (runtime v0.6.9): `{ "/host/api.sock" => 5000 }` (stream
      #   sockets), or an Array of
      #   `{ host_socket:, port:, socket_type: :stream|:dgram }` Hashes. Guests
      #   connect to host CID 2 on the given port; no in-guest proxy required.
      # @param from_snapshot [nil] removed in 0.18.0 — use {Sandbox.restore};
      #   passing it raises ArgumentError
      # @param fstype [String, nil] inner filesystem type (e.g. "ext4") when
      #   `image:` is a disk-image rootfs path whose filesystem can't be
      #   auto-probed; ignored for OCI images
      # @param init [String, Hash, nil] hand guest PID 1 to an init system: a
      #   command path (e.g. "/lib/systemd/systemd" or "auto"), or a Hash
      #   `{ cmd:, args:, env: }` when the init binary takes argv/extra env
      # @param ephemeral [Boolean] auto-remove the sandbox's stored state (DB
      #   row, disk, logs, captured output) once it reaches a terminal state
      #   (default: state is persisted until {.remove})
      # @param patches [Array<Hash>, nil] rootfs patches applied before boot, each
      #   built with the {Patch} factory (e.g. `Patch.text(...)`, `Patch.mkdir(...)`).
      #   Not compatible with disk-image roots.
      # @param log_level ["error","warn","info","debug","trace", nil] guest log verbosity
      # @param quiet_logs [Boolean] suppress sandbox process logs
      # @param security ["default", "restricted", nil] exec security profile
      # @param root_disk [Integer, Hash, nil] the OCI sandbox's writable root
      #   disk (runtime v0.6.7). An Integer is the managed ext4 upper's size cap
      #   in MiB (default kind, 4 GiB when unset); a Hash picks a kind via the
      #   {RootDisk} factory — `RootDisk.managed(8192)`, `RootDisk.tmpfs(2048)`
      #   (RAM-backed, pristine on every boot),
      #   `RootDisk.disk("./scratch.img", format: "raw", fstype: "ext4")`
      #   (user-supplied image attached writable), or
      #   `RootDisk.flat(8192, clone: :auto)` (a single complete ext4 root disk
      #   materialized from the OCI image, runtime v0.6.9 — skips the overlay
      #   stack; content-addressed and cached across sandboxes).
      # @param oci_upper_size [Integer, nil] deprecated alias for
      #   `root_disk: <Integer>` (the managed kind); warns, and conflicts with
      #   `root_disk:`
      # @param max_duration [Integer, nil] hard wall-clock lifetime, in seconds
      # @param idle_timeout [Integer, nil] stop after this many idle seconds
      # @param rlimits [Hash, nil] resource limits: { resource => limit } or
      #   { resource => [soft, hard] } (e.g. { nofile: 65_535 })
      # @param pull_policy ["always","if-missing","never", nil] image pull behavior
      # @param registry_auth [Hash, nil] credentials for a private/authenticated
      #   registry: { username:, password: } (the password may be a token).
      #   Without this the core's default resolution chain still applies (OS
      #   keyring, global config, `~/.docker/config.json`).
      # @param registry_insecure [Boolean] reach the registry over plain HTTP
      #   instead of HTTPS (for local/self-hosted registries)
      # @param registry_ca_certs [String, Array<String>, nil] extra PEM-encoded CA
      #   root certificate(s) to trust (for a registry with a private CA)
      # @param secrets [Array<Hash>, nil] placeholder-protected secrets substituted
      #   by the TLS proxy (auto-enables TLS interception). Each Hash needs `env:`,
      #   `value:`, and a non-empty `allow:` list of hosts that may receive the
      #   real value (`"*.example.com"` wildcards; `"*"` allows ANY host).
      #   Optional per-secret: `allow_placeholder_for:` (hosts that may receive
      #   the unchanged placeholder; `passthrough:` is a deprecated alias),
      #   `placeholder:`, `require_tls_identity:` (default true),
      #   `violation_action:` (:block, :block_and_log, :block_and_terminate), and
      #   `substitution: { headers:, header_fields:, query:, body: }` (default:
      #   headers only). The 0.17 keys (`host:`/`hosts:`/`host_patterns:`,
      #   `inject_*:`, `require_tls:`, `on_violation:`) raise ArgumentError.
      # @param secret_violation_action [String, Symbol, nil] sandbox-wide
      #   secret-leak action: :block, :block_and_log, or :block_and_terminate
      #   (kebab-case spellings accepted)
      # @param on_secret_violation [nil] removed in 0.18.0 — use
      #   `secret_violation_action:`; passing it raises ArgumentError
      # @param detached [Boolean] keep running after this process exits
      # @param replace [Boolean] replace an existing sandbox with the same name
      # @param replace_with_timeout [Numeric, nil] replace, waiting up to N seconds
      # @yieldparam sandbox [Sandbox]
      # @return [Sandbox, Object] the sandbox, or the block's return value
      def create(name, **kwargs, &block)
        opts = build_create_opts(**kwargs)
        Microsandbox.ensure_runtime!
        # Everything Ruby-level happens BEFORE `acquire`: its interrupt mask must
        # cover only the native call, never caller-supplied code.
        sandbox_name = name.to_s
        sandbox = acquire { Native::Sandbox.create(sandbox_name, opts) }
        return sandbox unless block_given?

        begin
          yield sandbox
        ensure
          teardown(sandbox)
        end
      end

      # Converge on a live sandbox called +name+ (runtime v0.6.16, upstream
      # #1462): connect to the persisted sandbox with that name — starting it
      # when it is created/stopped/crashed, waiting when it is already starting
      # — or create it when none exists. Concurrent callers converge on the
      # winning identity instead of one of them losing to a name clash.
      #
      # The keyword options are exactly {create}'s and are used **only when a
      # create actually happens**: an existing sandbox keeps its persisted
      # configuration, so passing `memory:` here will not resize one that is
      # already there. `replace:`/`replace_with_timeout:` are accepted for
      # kwargs parity with {create} but are rejected by the core — replacing a
      # sandbox is the opposite of converging on it — and raise
      # {InvalidConfigError}.
      #
      # The block form yields the sandbox and then stops it **only when this
      # call owns its lifecycle** ({Sandbox#owns_lifecycle?}). That is a
      # deliberate divergence from {create}, whose block form always stops:
      # `connect_or_create` may hand back a sandbox this process did not start,
      # and tearing down someone else's long-lived service on the way out of a
      # block is never what the caller meant. Concretely:
      #
      # - created here (the common case) — yielded, then stopped, exactly like
      #   {create};
      # - *connected* to a sandbox that was already running — left running;
      # - created here with `detached: true` — left running, which is what
      #   `detached:` asks for (this is where the divergence from {create} bites:
      #   `create(..., detached: true) { }` still stops on block exit).
      #
      # Either way, stop it yourself with {Sandbox#stop}/{Sandbox#destroy} when
      # you do want it gone.
      #
      # The teardown is safe against name reuse from either side: it skips the
      # stop entirely for a sandbox this call did not start, and the stop it does
      # issue is scoped to this sandbox's {Sandbox#id} (runtime v0.6.16), so a
      # name removed and recreated while the block ran raises inside the ensure
      # — swallowed as a best-effort teardown failure — rather than taking the
      # replacement down.
      # @param name [String]
      # @yieldparam sandbox [Sandbox]
      # @return [Sandbox, Object] the live sandbox, or the block's return value
      def connect_or_create(name, **kwargs, &block)
        opts = build_create_opts(**kwargs)
        Microsandbox.ensure_runtime!
        sandbox_name = name.to_s # outside the interrupt mask, like in {create}
        sandbox = acquire { Native::Sandbox.connect_or_create(sandbox_name, opts) }
        return sandbox unless block_given?

        begin
          yield sandbox
        ensure
          teardown(sandbox, only_if_owned: true)
        end
      end

      # Create a sandbox while streaming image-pull progress. Accepts the same
      # options as {create}; returns a {PullSession} — iterate it (an
      # {Enumerable} of progress-event Hashes, each with a "kind"), then call
      # {PullSession#sandbox} for the booted {Sandbox}. Mirrors the Python
      # `create_with_progress` / Node `createWithPullProgress`.
      # @return [PullSession]
      def create_with_progress(name, **kwargs)
        # Unlike {create}, this has no block form: the booted sandbox is reached
        # via {PullSession#sandbox} (after iterating progress) and stopped by the
        # caller. A block would be silently dropped — and the sandbox leaked — so
        # reject it loudly rather than let a `create`-style block call misfire.
        if block_given?
          raise ArgumentError,
            "create_with_progress takes no block; iterate the returned PullSession " \
            "for progress, then call #sandbox and stop it when done"
        end
        opts = build_create_opts(**kwargs)
        Microsandbox.ensure_runtime!
        PullSession.new(Native::Sandbox.create_with_progress(name.to_s, opts))
      end

      # @api private
      # Wrap the native sandbox the block acquires, and stop it again if an
      # interrupt cuts in before the caller has it.
      #
      # A native call cannot be interrupted while it runs, so a `Thread#raise`
      # (what `Timeout.timeout` uses) or a `Thread#kill` that arrives during the
      # block is delivered after it — at the next interrupt checkpoint, which is
      # still in here, before the caller ever sees the object. Left alone the
      # sandbox would be garbage and only GC would stop it, "eventually"; for
      # `Timeout.timeout { Sandbox.create(...) }` that is not good enough. So:
      #
      # - the native call runs under `Thread.handle_interrupt(Object => :never)`,
      #   which holds a queued exception (or kill) back until the bare
      #   {Native::Sandbox} is assigned to a local. The mask covers only that
      #   uninterruptible call, so it changes no observable timing; runtime
      #   provisioning ({Microsandbox.ensure_runtime!}), the wrapper's
      #   construction and the block forms' `yield` stay outside it, with
      #   normal interrupt handling. For the same reason the block passed here
      #   must contain NOTHING but the native call: argument conversion
      #   (`name.to_s`, option Hashes) is the caller's own code and has to run
      #   before `acquire`, where it stays interruptible;
      # - the wrapper is built after the mask (`new` may run a subclass's
      #   `initialize`, which must not hold a `Timeout`/`Thread#kill` back), so
      #   a held-back interrupt is delivered as the mask ends, before `new`.
      #   Until `new` has returned, the cleanup therefore works on the bare
      #   native handle, never on the wrapper: an interrupt at that point, one
      #   that lands inside a subclass's `initialize`, and an exception that
      #   `initialize` raises itself all leave the caller without a reference,
      #   so all three stop the sandbox (when owned, see below);
      # - the `ensure` plus the `handed_off` flag — not `rescue Exception;
      #   raise` — is what also covers `Thread#kill`, which no `rescue` can
      #   catch.
      #
      # The protected window is the native handle's assignment through the
      # wrapper's construction, and the cleanup in it is best-effort: a
      # *further* interrupt that lands during the cleanup, before the native
      # `stop` has started, or one delivered at this method's return boundary
      # (after `handed_off` is set, before the caller has assigned the result),
      # leaves the teardown to GC.
      #
      # A SIGINT (Ctrl-C on the main thread) is the exception: it is not queued
      # like those two and cannot be masked. One that lands during the native
      # call is raised the moment the call returns — the VM checks interrupts
      # as it pops the native method's frame, before any Ruby code here can
      # hold the result — so no assignment order would catch it; the sandbox
      # is then torn down when the unreferenced object is garbage-collected.
      #
      # Ownership: {connect_or_create} can hand back a sandbox that was already
      # running for someone else, and {start} restarts a persisted one. The
      # cleanup therefore applies EXACTLY the predicate the block form of
      # {connect_or_create} uses — the lifecycle ownership behind
      # {Sandbox#owns_lifecycle?}, read from the native handle — in all three
      # callers, {create} included: a sandbox this call does not own is never
      # stopped here. Its reference is just let go (GC closes the handle, the
      # sandbox keeps running).
      #
      # {restore} passes `always_stop: true`: its sandbox is always new, but
      # upstream starts it detached, so it never reports lifecycle ownership.
      # @param always_stop [Boolean] stop even a sandbox this call does not own
      # @yieldreturn [Native::Sandbox]
      # @return [Sandbox]
      def acquire(always_stop: false)
        native = nil
        handed_off = false
        begin
          Thread.handle_interrupt(Object => :never) do
            native = yield
          end
          sandbox = new(native)
          handed_off = true
          sandbox
        ensure
          if native && !handed_off
            begin
              bounded_stop(native) if always_stop || native.owns_lifecycle
            rescue Microsandbox::Error
              # best-effort cleanup; the interrupt is what the caller must see
            end
          end
        end
      end

      # @api private
      # Shared keyword-option builder for {create}/{connect_or_create}/
      # {create_with_progress}. Pure validation and normalization: the callers
      # provision the runtime ({Microsandbox.ensure_runtime!}) only after this
      # returns, so a rejected option never triggers a runtime download.
      def build_create_opts(image: nil, cpus: nil, max_cpus: nil, memory: nil, max_memory: nil,
        env: nil, workdir: nil,
        shell: nil, user: nil, hostname: nil, labels: nil, scripts: nil,
        entrypoint: nil, cmd: nil, ports: nil, ports_udp: nil, volumes: nil, network: nil,
        dns: nil, tls: nil, ipv4_pool: nil, ipv6_pool: nil,
        max_connections: nil, max_tcp_connections: nil, max_udp_connections: nil,
        trust_host_cas: nil, strict: nil, http: nil, rate_limiter: nil, proxy: nil,
        vsock: nil,
        patches: nil,
        from_snapshot: nil, fstype: nil, init: nil, ephemeral: false,
        log_level: nil, quiet_logs: false, security: nil,
        root_disk: nil, oci_upper_size: nil, max_duration: nil, idle_timeout: nil, rlimits: nil,
        pull_policy: nil, registry_auth: nil, registry_insecure: false,
        registry_ca_certs: nil, secrets: nil, secret_violation_action: nil,
        on_secret_violation: nil,
        detached: false, replace: false, replace_with_timeout: nil)
        # Removed in 0.18.0 (runtime v0.7). Kept as keywords so the old
        # spelling fails with directions instead of "unknown keyword".
        unless from_snapshot.nil?
          raise ArgumentError,
            "from_snapshot: was removed in 0.18.0 (runtime v0.7); boot from a snapshot with " \
            "Sandbox.restore(snapshot, name: ...), selecting it by id or path"
        end
        unless on_secret_violation.nil?
          raise ArgumentError,
            "on_secret_violation: was removed in 0.18.0 (runtime v0.7); use secret_violation_action: " \
            "(:block, :block_and_log, or :block_and_terminate) — a passthrough is now each secret's " \
            "allow_placeholder_for: host list"
        end
        if root_disk && oci_upper_size
          raise ArgumentError, "pass either root_disk: or oci_upper_size:, not both"
        end
        # `fstype:` names the inner filesystem of a disk-image rootfs, so it only
        # applies when `image:` is a disk-image path (a local path ending in
        # .raw/.qcow2/.vmdk). Routing an OCI ref (e.g. "python") through the
        # disk-image builder would make the core treat it as a host disk path and
        # fail at boot, so reject the combination up front instead of forwarding a
        # value the native layer can't honour.
        if fstype && !disk_image_rootfs?(image)
          raise ArgumentError,
            "fstype: only applies to a disk-image rootfs; image: must be a local " \
            "path ending in .raw, .qcow2, or .vmdk (got #{image.inspect}). " \
            "OCI references auto-detect their filesystem — drop fstype:."
        end
        opts = {}
        opts["image"] = image.to_s if image
        opts["fstype"] = fstype.to_s if fstype
        opts["cpus"] = Integer(cpus) if cpus
        opts["max_cpus"] = Integer(max_cpus) if max_cpus
        opts["memory"] = Integer(memory) if memory
        opts["max_memory"] = Integer(max_memory) if max_memory
        opts["workdir"] = workdir.to_s if workdir
        opts["shell"] = shell.to_s if shell
        opts["user"] = user.to_s if user
        opts["hostname"] = hostname.to_s if hostname
        opts["env"] = stringify(env) if env
        opts["labels"] = stringify(labels) if labels
        opts["scripts"] = stringify(scripts) if scripts
        # entrypoint/cmd: an explicit empty Array clears the image's value
        # (blocking the image-config merge), so presence is keyed on the kwarg
        # itself — nil (the default) inherits from the image.
        opts["entrypoint"] = Array(entrypoint).map(&:to_s) unless entrypoint.nil?
        opts["cmd"] = Array(cmd).map(&:to_s) unless cmd.nil?
        opts["ports"] = intify_ports(ports) if ports
        opts["ports_udp"] = intify_ports(ports_udp) if ports_udp
        opts["volumes"] = normalize_volumes(volumes) if volumes
        opts["patches"] = normalize_patches(patches) if patches
        apply_network_opts(opts, network) unless network.nil?
        opts["dns"] = normalize_dns(dns) if dns
        opts["tls"] = normalize_tls(tls) if tls
        opts["ipv4_pool"] = ipv4_pool.to_s if ipv4_pool
        opts["ipv6_pool"] = ipv6_pool.to_s if ipv6_pool
        apply_connection_limits(opts, max_connections, max_tcp_connections, max_udp_connections)
        set_bool(opts, "trust_host_cas", trust_host_cas)
        set_bool(opts, "strict", strict)
        opts["http"] = normalize_http(http) unless http.nil?
        opts["rate_limiter"] = normalize_rate_limiter(rate_limiter) if rate_limiter
        opts["proxy"] = OutboundProxy.coerce(proxy) unless proxy.nil?
        opts["vsock"] = normalize_vsock(vsock) if vsock
        opts["log_level"] = log_level.to_s if log_level
        opts["quiet_logs"] = true if quiet_logs
        opts["security"] = security.to_s if security
        if oci_upper_size
          warn "Microsandbox: oci_upper_size: is deprecated; use root_disk: " \
               "(an Integer size in MiB, or RootDisk.managed/tmpfs/disk)",
            uplevel: 2
          opts["root_disk"] = coerce_root_disk_size(oci_upper_size, "oci_upper_size:")
        elsif root_disk
          opts["root_disk"] = normalize_root_disk(root_disk)
        end
        opts["max_duration"] = Integer(max_duration) if max_duration
        opts["idle_timeout"] = Integer(idle_timeout) if idle_timeout
        opts["rlimits"] = normalize_rlimits(rlimits) if rlimits
        opts["pull_policy"] = pull_policy.to_s if pull_policy
        apply_registry_opts(opts, registry_auth, registry_insecure, registry_ca_certs)
        opts["secrets"] = normalize_secrets(secrets) if secrets
        unless secret_violation_action.nil?
          opts["secret_violation_action"] = normalize_violation_action(secret_violation_action, "secret_violation_action")
        end
        opts["init"] = normalize_init(init) unless init.nil?
        opts["ephemeral"] = true if ephemeral
        opts["detached"] = true if detached
        if replace_with_timeout
          opts["replace_with_timeout"] = coerce_duration(replace_with_timeout, "replace_with_timeout")
        elsif replace
          opts["replace"] = true
        end

        opts
      end

      # Boot a new sandbox from a snapshot (runtime v0.7; replaces 0.17's
      # `create(from_snapshot:)`). A disk snapshot cold-boots its captured
      # disk; a full snapshot ({Snapshot.create}'s `full:`) resumes the
      # captured execution unless `disk_only: true`.
      #
      # The snapshot keeps its image, command, environment and network
      # configuration; restore takes only destination choices. The network
      # policy, security profile, vsock routes and connection caps of the
      # source are not overridable here (planned for a later release).
      #
      # Upstream restores **detached**: without a block the sandbox keeps
      # running after this process exits, until {Sandbox#stop}/{Sandbox#destroy}
      # (or `max_duration:`/`idle_timeout:`). The block form stops it on exit,
      # like {create}'s.
      #
      # @param snapshot [String, Pathname, SnapshotInfo] the snapshot: an id,
      #   `"<group>:<member>"`, a digest, or an artifact path (a relative path
      #   is anchored to the current directory now); a bare name selects a
      #   group head. A {SnapshotInfo} restores by its {SnapshotInfo#reference}.
      # @param name [String] the new sandbox's name
      # @param cpus [Integer, nil] guest vCPUs (disk boot; a full restore takes
      #   only the captured count)
      # @param memory [Integer, nil] guest memory in MiB (same rule as `cpus:`)
      # @param user [String, nil] default user for new execs
      # @param log_level [String, Symbol, nil] host runtime log level
      # @param max_duration [Integer, nil] maximum lifetime in seconds
      # @param idle_timeout [Integer, nil] auto-stop after this many idle seconds
      # @param volumes [Hash, nil] destination backing for captured mounts,
      #   in {create}'s `volumes:` shape, keyed by the captured guest path. By
      #   default every captured bind/named mount must be given one.
      # @param ports [Hash, nil] new published TCP ports (host => guest)
      # @param disable_network [Boolean] no network device (disk boot only)
      # @param cow_memory [Boolean] map captured RAM copy-on-write (full restore)
      # @param forked [Boolean, nil] deprecated alias of `cow_memory:`
      # @param disk_only [Boolean] cold-boot a full snapshot's disk instead of
      #   resuming it
      # @param snapshot_base [String, nil] the exact base snapshot for a
      #   dependent snapshot archive
      # @param allow_missing_resources [Boolean] restore even when captured
      #   external resources have no destination backing (they stay unavailable)
      # @param external_mount_policy [Symbol, String, nil] `:strict` (default)
      #   or `:relaxed` validation of supplied mount mappings
      # @yieldparam sandbox [Sandbox]
      # @return [Sandbox, Object] the sandbox, or the block's return value
      def restore(snapshot, name:, **kwargs, &block)
        reference, kind = snapshot_reference(snapshot)
        opts = build_restore_opts(name: name, **kwargs)
        opts["snapshot_kind"] = kind
        Microsandbox.ensure_runtime!
        # Upstream restores detached, so the restored sandbox never reports
        # lifecycle ownership; it is always new, so the interrupt cleanup stops
        # it regardless.
        sandbox = acquire(always_stop: true) { Native::Sandbox.restore(reference, opts) }
        return sandbox unless block_given?

        begin
          yield sandbox
        ensure
          teardown(sandbox)
        end
      end

      # Restart a previously-defined sandbox by name.
      # @return [Sandbox]
      def start(name, detached: false)
        Microsandbox.ensure_runtime!
        sandbox_name = name.to_s # outside the interrupt mask, like in {create}
        opts = {"detached" => detached}
        acquire { Native::Sandbox.start(sandbox_name, opts) }
      end

      # Fetch a controllable handle for a sandbox by name (running or not).
      # @return [SandboxHandle]
      def get(name)
        SandboxHandle.new(Native::Sandbox.get(name.to_s))
      end

      # List the first page of sandboxes (default page size 20) as controllable
      # handles. Cursor-paginated as of runtime v0.6.8 — follow
      # {SandboxPage#next_cursor} via {.list_with} for subsequent pages.
      # @return [SandboxPage]
      def list
        build_page(Native::Sandbox.list)
      end

      # List one configured page of sandboxes.
      # @param labels [Hash] required key => value labels (AND-matched)
      # @param limit [Integer, nil] page size, 1..100 (upstream default 20)
      # @param cursor [String, nil] opaque cursor from a previous page's
      #   {SandboxPage#next_cursor}
      # @return [SandboxPage]
      def list_with(labels: {}, limit: nil, cursor: nil)
        opts = {"labels" => stringify(labels)}
        opts["limit"] = Integer(limit) if limit
        opts["cursor"] = cursor.to_s if cursor
        build_page(Native::Sandbox.list_with(opts))
      end

      # Remove a (stopped) sandbox by name.
      # @return [nil]
      def remove(name)
        Native::Sandbox.remove(name.to_s)
        nil
      end

      private

      # max_tcp_connections: / max_udp_connections: (runtime v0.7), with the
      # deprecated max_connections: alias of the TCP cap, as in the Python SDK.
      # 0 selects unlimited; nil leaves the runtime default.
      def apply_connection_limits(opts, legacy, tcp, udp)
        unless legacy.nil?
          raise ArgumentError, "max_connections: and max_tcp_connections: are mutually exclusive" unless tcp.nil?
          warn "Microsandbox: max_connections: is deprecated; use max_tcp_connections:", uplevel: 3
          tcp = legacy
        end
        {"max_tcp_connections" => tcp, "max_udp_connections" => udp}.each do |key, value|
          next if value.nil?
          limit = Integer(value)
          raise ArgumentError, "#{key}: must be >= 0 (0 means unlimited), got #{value.inspect}" if limit.negative?
          opts[key] = limit
        end
      end

      # Coerce a seconds value to a finite, non-negative Float. Rejects negatives,
      # NaN, and infinities *here* (a clean ArgumentError) rather than letting them
      # reach the native layer, where `Duration::from_secs_f64` panics across the
      # FFI boundary on exactly those inputs. Shared by every duration option.
      def coerce_duration(value, label)
        seconds = Float(value)
        unless seconds.finite? && seconds >= 0
          raise ArgumentError,
            "#{label} must be a finite, non-negative number of seconds (got #{value.inspect})"
        end
        seconds
      end

      # Validate a `wait_for_status` target and lower it to the wire name.
      # Accepts a Symbol or String in the {STATUSES} spelling; anything else is
      # an ArgumentError (an unreachable typo would otherwise block forever —
      # `wait_for_status` has no built-in timeout).
      def coerce_status(status)
        name = status.to_s
        unless STATUSES.include?(name.to_sym)
          raise ArgumentError,
            "unknown sandbox status #{status.inspect} " \
            "(expected one of: #{STATUSES.join(", ")})"
        end
        name
      end

      # Shared option builder for `restart`, on both {Sandbox} and
      # {SandboxHandle}. An omitted `timeout:` keeps the core's ten-second
      # graceful-shutdown default.
      def build_restart_opts(force:, timeout:, detached:)
        opts = {}
        opts["force"] = true if force
        opts["detached"] = true if detached
        opts["timeout"] = coerce_duration(timeout, "timeout") if timeout
        opts
      end

      # Shared option builder for `destroy`, on both {Sandbox} and
      # {SandboxHandle}.
      def build_destroy_opts(force:, timeout:)
        opts = {}
        opts["force"] = true if force
        opts["timeout"] = coerce_duration(timeout, "timeout") if timeout
        opts
      end

      # Block-form teardown shared by {create}, {connect_or_create} and
      # {restore}: a bounded stop (see {bounded_stop}) — only when this call
      # owns the lifecycle, for {connect_or_create} — best-effort.
      def teardown(sandbox, only_if_owned: false)
        bounded_stop(sandbox) if !only_if_owned || sandbox.owns_lifecycle?
      rescue Microsandbox::Error
        # best-effort cleanup; ignore stop failures during teardown
      end

      # Stop `target` (a {Sandbox} or its native object) without hanging: a
      # graceful stop with a {BLOCK_STOP_TIMEOUT} budget, then a kill with a
      # BLOCK_KILL_TIMEOUT budget. Both budgets are enforced natively and
      # cover the name's transition lock too: since runtime v0.7 a plain stop
      # waits forever and never escalates, and a plain kill waits for that
      # lock without a deadline. A kill that fails or runs out of time is
      # reported with a warning, never raised: the caller's own result or
      # exception must win.
      def bounded_stop(target)
        target.stop_with_timeout(BLOCK_STOP_TIMEOUT.to_f)
      rescue StopTimeoutError
        begin
          target.kill_with_timeout(BLOCK_KILL_TIMEOUT.to_f)
        rescue Microsandbox::Error => e
          cleanup_warning(target, e)
        end
      end

      # Report a cleanup that gave up. Best-effort from end to end: building
      # or writing the warning (a closed `$stderr`, a broken logging pipe)
      # must never replace the caller's own result or exception, and a failed
      # warning is not reported through another one.
      def cleanup_warning(target, error)
        warn "microsandbox: cleanup gave up on sandbox #{cleanup_name(target).inspect}, which " \
          "may still be running: the graceful stop timed out and the kill failed (#{error.class}: #{error.message})"
      rescue
        nil
      end

      # The name for a cleanup warning; never raises over the caller's exception.
      def cleanup_name(target)
        target.name
      rescue => e
        "<unknown: #{e.class}>"
      end

      # The `[value, kind]` pair {restore} hands the native layer: a String is
      # read by the backend ("auto"), a Pathname is a path, and a
      # {SnapshotInfo} keeps the kind of its reference.
      def snapshot_reference(snapshot)
        case snapshot
        when SnapshotInfo
          if snapshot.reference
            [snapshot.reference, snapshot.reference_kind || "auto"]
          elsif snapshot.path
            [snapshot.path, "path"]
          elsif snapshot.id
            [snapshot.id, "id"]
          else
            [snapshot.digest, "auto"]
          end
        when Pathname
          [snapshot.to_s, "path"]
        when String, Symbol
          [snapshot.to_s, "auto"]
        else
          raise ArgumentError,
            "snapshot must be an id, \"<group>:<member>\", digest or path String, a Pathname, " \
            "or a SnapshotInfo (got #{snapshot.class})"
        end
      end

      RESTORE_MOUNT_POLICIES = %w[strict relaxed].freeze
      private_constant :RESTORE_MOUNT_POLICIES

      # Validation and normalization for {restore} (pure, like
      # {build_create_opts}: a rejected option never provisions the runtime).
      def build_restore_opts(name:, cpus: nil, memory: nil, user: nil, log_level: nil,
        max_duration: nil, idle_timeout: nil, volumes: nil, ports: nil, disable_network: false,
        cow_memory: false, forked: nil, disk_only: false, snapshot_base: nil,
        allow_missing_resources: false, external_mount_policy: nil)
        opts = {"name" => name.to_s}
        opts["cpus"] = Integer(cpus) if cpus
        opts["memory"] = Integer(memory) if memory
        opts["user"] = user.to_s if user
        opts["log_level"] = log_level.to_s if log_level
        opts["max_duration"] = Integer(max_duration) if max_duration
        opts["idle_timeout"] = Integer(idle_timeout) if idle_timeout
        opts["volumes"] = normalize_volumes(volumes) if volumes
        opts["ports"] = intify_ports(ports) if ports
        opts["disable_network"] = true if disable_network
        unless forked.nil?
          warn "Microsandbox: Sandbox.restore(forked:) is deprecated; use cow_memory:", uplevel: 2
        end
        opts["cow_memory"] = true if cow_memory || forked
        opts["disk_only"] = true if disk_only
        opts["snapshot_base"] = snapshot_base.to_s if snapshot_base
        opts["allow_missing_resources"] = true if allow_missing_resources
        unless external_mount_policy.nil?
          policy = external_mount_policy.to_s
          unless RESTORE_MOUNT_POLICIES.include?(policy)
            raise ArgumentError, "external_mount_policy: must be :strict or :relaxed, got #{external_mount_policy.inspect}"
          end
          opts["external_mount_policy"] = policy
        end
        opts
      end

      def stringify(hash)
        # Anything that converts to pairs is fine (a Hash, ENV, an Array of
        # pairs). For the rest, name the type, not the value: env values are
        # often credentials.
        pairs = begin
          hash.to_h if hash.respond_to?(:to_h)
        rescue TypeError
          nil
        end
        raise ArgumentError, "expected a Hash of names to values (got #{hash.class})" unless pairs
        pairs.each_with_object({}) { |(k, v), acc| acc[k.to_s] = v.to_s }
      end

      # Wrap a native page Hash ({"sandboxes" => [...], "next_cursor" => ...})
      # into a {SandboxPage} of {SandboxHandle}s.
      def build_page(data)
        SandboxPage.new(
          data["sandboxes"].map { |h| SandboxHandle.new(h) },
          data["next_cursor"]
        )
      end

      def intify_ports(ports)
        ports.each_with_object({}) { |(k, v), acc| acc[Integer(k)] = Integer(v) }
      end

      # Normalize the `init:` option into the native { "cmd" =>, "args" =>,
      # "env" => } shape. Accepts a bare command (String/Symbol — an init binary
      # path or the literal "auto") or a Hash { cmd:, args:, env: }, mirroring the
      # Python InitConfig / Node init options.
      def normalize_init(init)
        case init
        when String, Symbol
          {"cmd" => init.to_s}
        when Hash
          cmd = init[:cmd] || init["cmd"]
          raise ArgumentError, "init: requires a :cmd" unless cmd
          spec = {"cmd" => cmd.to_s}
          args = init[:args] || init["args"]
          spec["args"] = Array(args).map(&:to_s) if args
          env = init[:env] || init["env"]
          spec["env"] = stringify(env) if env
          spec
        else
          raise ArgumentError, "init: must be a String command or a Hash {cmd:, args:, env:}"
        end
      end

      # Flatten the registry options into the native layer's `registry_*` keys.
      # `auth` is a Hash { username:, password: } (string or symbol keys); both
      # are required when given. `ca_certs` accepts one PEM string or an Array.
      def apply_registry_opts(opts, auth, insecure, ca_certs)
        if auth
          username = auth[:username] || auth["username"]
          password = auth[:password] || auth["password"]
          unless username && password
            # Report only the keys given, never the values — auth carries secrets.
            raise ArgumentError,
              "registry_auth needs :username and :password (got keys: #{auth.keys.inspect})"
          end
          opts["registry_username"] = username.to_s
          opts["registry_password"] = password.to_s
        end
        opts["registry_insecure"] = true if insecure
        opts["registry_ca_certs"] = Array(ca_certs).map(&:to_s) if ca_certs
      end

      # Normalize secrets into per-secret string-keyed Hashes for the native
      # layer. Each entry is a Hash (string or symbol keys) in the runtime v0.7
      # vocabulary (see {#normalize_secret}).
      def normalize_secrets(secrets)
        if secrets.is_a?(Hash)
          # One spec given bare is fine. A Hash keyed by variable name is the
          # shape {Sandbox#modify} takes, where `env:` also means something
          # else (the HOST variable to read); it is not a create-time spec.
          unless secrets.key?(:env) || secrets.key?("env")
            raise ArgumentError,
              "secrets: takes an Array of Hashes like { env:, value:, allow: [...] } at create time; " \
              "the { \"NAME\" => { ... } } form belongs to #modify"
          end
          secrets = [secrets]
        end
        Array(secrets).map do |spec|
          raise ArgumentError, "secret spec must be a Hash (got #{spec.class})" unless spec.is_a?(Hash)
          normalize_secret(spec)
        end
      end

      # @api private
      # Shared keyword-option builder for {Sandbox#modify}/{SandboxHandle#modify}.
      # Produces the string-keyed Hash the native `modify` reads. `policy` is
      # always set (defaulting to "no_restart"); everything else is included only
      # when provided so an unset option means "leave unchanged".
      def build_modify_opts(cpus: nil, max_cpus: nil, memory: nil, max_memory: nil,
        root_disk_size: nil,
        env: nil, remove_env: nil, labels: nil, remove_labels: nil, workdir: nil,
        secrets: nil, remove_secrets: nil, policy: nil, dry_run: false)
        opts = {}
        opts["cpus"] = Integer(cpus) if cpus
        opts["max_cpus"] = Integer(max_cpus) if max_cpus
        opts["memory"] = Integer(memory) if memory
        opts["max_memory"] = Integer(max_memory) if max_memory
        opts["root_disk_size"] = Integer(root_disk_size) if root_disk_size
        opts["env"] = stringify(env) if env
        opts["remove_env"] = Array(remove_env).map(&:to_s) if remove_env
        opts["labels"] = stringify(labels) if labels
        opts["remove_labels"] = Array(remove_labels).map(&:to_s) if remove_labels
        opts["workdir"] = workdir.to_s if workdir
        opts["secrets"] = normalize_modify_secrets(secrets) if secrets
        opts["remove_secrets"] = Array(remove_secrets).map(&:to_s) if remove_secrets
        opts["policy"] = normalize_modify_policy(policy)
        opts["dry_run"] = true if dry_run
        opts
      end

      # Normalize the `secrets:` modify option — a Hash of `{ name => spec }` —
      # into the native array of specs, sorted by name for deterministic patch
      # (and plan) ordering. The modify secret vocabulary differs from create's
      # (source-or-value with `env:`/`store:`/`value:` mutually exclusive, keyed
      # by secret name), mirroring the upstream `SecretModifySpec`.
      def normalize_modify_secrets(secrets)
        unless secrets.is_a?(Hash)
          raise ArgumentError, "secrets: must be a Hash of { name => spec } (got #{secrets.class})"
        end
        out = secrets.map { |name, spec| normalize_modify_secret(name, spec) }
          .sort_by { |h| h["name"] }
        # A Symbol and a String key stringify to the same secret name, yielding
        # two same-name specs. Upstream's fluent API dedupes those; the patch
        # path we drive does not, and duplicates make the live value and the
        # persisted config diverge nondeterministically — reject them loudly.
        dup = out.group_by { |h| h["name"] }.find { |_, specs| specs.size > 1 }
        if dup
          raise ArgumentError,
            "secrets: duplicate entries for #{dup.first.inspect} (a Symbol and a String key stringify to the same name)"
        end
        out
      end

      # Keys a modify-time secret spec accepts.
      MODIFY_SECRET_KEYS = %w[env value store placeholder allowed_hosts].freeze
      # Upstream's v0.7 modify policy keys, not bound yet.
      MODIFY_SECRET_LATER_KEYS = %w[substitution violation_action require_tls_identity
        allow_placeholder_for passthrough].freeze

      def normalize_modify_secret(name, spec)
        spec ||= {}
        unless spec.is_a?(Hash)
          # Reject before any spec access: a non-Hash spec (e.g. the tempting
          # `{ name => raw_value }` shorthand) must never reach a method call
          # whose NoMethodError would embed the receiver — cleartext — in the
          # message on Ruby < 3.3.
          raise ArgumentError,
            "secret #{name.to_s.inspect}: spec must be a Hash (e.g. { value: ... } or { env: ... }), got #{spec.class}"
        end
        keys = spec.keys.map(&:to_s)
        later = keys & MODIFY_SECRET_LATER_KEYS
        unless later.empty?
          raise ArgumentError,
            "secret #{name.to_s.inspect}: #{later.map { |k| ":#{k}" }.join(", ")} not yet supported on modify " \
            "(planned for 0.19.0); modify accepts #{MODIFY_SECRET_KEYS.map { |k| ":#{k}" }.join(", ")}"
        end
        unknown = keys - MODIFY_SECRET_KEYS
        unless unknown.empty?
          raise ArgumentError,
            "secret #{name.to_s.inspect}: unknown modify key(s) #{unknown.map { |k| ":#{k}" }.join(", ")} " \
            "(expected #{MODIFY_SECRET_KEYS.map { |k| ":#{k}" }.join(", ")})"
        end
        env = fetch_opt(spec, :env)
        value = fetch_opt(spec, :value)
        store = fetch_opt(spec, :store)
        present = {"env" => env, "value" => value, "store" => store}.reject { |_, v| v.nil? }
        if present.size > 1
          # Report only the conflicting KEYS, never the values — a secret spec's
          # :value is cleartext and error messages routinely land in logs and
          # error trackers. Mirrors normalize_secret above.
          keys = present.keys.map(&:inspect).join(" and ")
          raise ArgumentError,
            "secret #{name.to_s.inspect}: #{keys} are mutually exclusive; set at most one"
        end
        out = {"name" => name.to_s}
        out["env"] = env.to_s if env
        out["value"] = value.to_s if value
        out["store"] = store.to_s if store
        pl = fetch_opt(spec, :placeholder)
        out["placeholder"] = pl.to_s if pl
        hosts = spec[:allowed_hosts] || spec["allowed_hosts"]
        out["allowed_hosts"] = Array(hosts).map(&:to_s) if hosts
        out
      end

      # Normalize the `policy:` modify option (Symbol or String) to the native
      # string, defaulting to "no_restart".
      def normalize_modify_policy(policy)
        return "no_restart" if policy.nil?
        s = policy.to_s
        unless %w[no_restart next_start restart].include?(s)
          raise ArgumentError,
            "policy: must be :no_restart, :next_start, or :restart (got #{policy.inspect})"
        end
        s
      end

      # Keys a create-time secret spec accepts (runtime v0.7 vocabulary, aligned
      # with the Python SDK's `Secret.env`).
      SECRET_KEYS = %w[env value allow allow_placeholder_for passthrough placeholder
        require_tls_identity violation_action substitution].freeze

      # Keys of the 0.17.x (runtime v0.6) secret vocabulary, each with its
      # replacement. Rejected loudly: silently ignoring one would weaken the
      # policy the caller asked for (e.g. a dropped `on_violation:`).
      REMOVED_SECRET_KEYS = {
        "host" => "use allow: [...] (exact hosts and \"*.example.com\" wildcards share one list)",
        "hosts" => "use allow: [...] (exact hosts and \"*.example.com\" wildcards share one list)",
        "host_patterns" => "use allow: [...] (exact hosts and \"*.example.com\" wildcards share one list)",
        "inject_headers" => "use substitution: { headers: true|false }",
        "inject_query" => "use substitution: { query: true|false }",
        "inject_body" => "use substitution: { body: true|false }",
        "inject_basic_auth" => "removed in runtime v0.7, which has no Basic-only substitution. The " \
          "narrowest replacement is substitution: { headers: true, header_fields: [\"Authorization\"], " \
          "query: false, body: false }: it substitutes only in the Authorization header, but in any " \
          "scheme there (decoded Basic first, otherwise the literal placeholder, e.g. in a Bearer " \
          "token). Do not use a bare headers: true, which substitutes in every header. See " \
          "docs/configuration.md#migrating-secrets-from-017x",
        "require_tls" => "renamed to require_tls_identity:",
        "on_violation" => "renamed to violation_action: (:block, :block_and_log, or " \
          ":block_and_terminate); hosts that may receive the unchanged placeholder go in " \
          "allow_placeholder_for: [...]"
      }.freeze

      SUBSTITUTION_KEYS = %w[headers header_fields query body].freeze

      # One create-time secret. Required: `env:`, `value:`, and a non-empty
      # `allow:` (hosts that may receive the real value; `"*.example.com"`
      # wildcards allowed; `"*"` means ANY host and maps to upstream's
      # `allow_any_host_dangerous`). Optional: `allow_placeholder_for:` (hosts
      # that may receive the unchanged placeholder; `passthrough:` is a
      # deprecated alias, merged), `placeholder:`, `require_tls_identity:`,
      # `violation_action:`, and `substitution: { headers:, header_fields:,
      # query:, body: }`.
      #
      # Error messages name keys, never values: a spec carries the cleartext
      # `:value`, and exception messages routinely land in logs.
      def normalize_secret(spec)
        keys = spec.keys.map(&:to_s)
        removed = keys.find { |k| REMOVED_SECRET_KEYS.key?(k) }
        if removed
          raise ArgumentError, "secret key :#{removed} was removed in 0.18.0 (runtime v0.7): #{REMOVED_SECRET_KEYS[removed]}"
        end
        unknown = keys - SECRET_KEYS
        unless unknown.empty?
          raise ArgumentError,
            "unknown secret key(s) #{unknown.map { |k| ":#{k}" }.join(", ")} " \
            "(expected #{SECRET_KEYS.map { |k| ":#{k}" }.join(", ")})"
        end
        if keys.size != keys.uniq.size
          raise ArgumentError, "secret spec gives the same key as both a Symbol and a String (keys: #{spec.keys.inspect})"
        end
        env = fetch_opt(spec, :env)
        value = fetch_opt(spec, :value)
        if env.nil? || value.nil?
          raise ArgumentError, "secret spec needs :env and :value (got keys: #{spec.keys.inspect})"
        end
        out = {"env" => env.to_s, "value" => value.to_s}
        allow = secret_host_list(fetch_opt(spec, :allow), "allow")
        if allow.empty?
          raise ArgumentError,
            "secret #{env.to_s.inspect} needs a non-empty allow: list of hosts that may receive the value " \
            "(use allow: [\"*\"] to allow any host)"
        end
        out["allow"] = allow
        placeholder_hosts = secret_host_list(fetch_opt(spec, :allow_placeholder_for), "allow_placeholder_for")
        passthrough = fetch_opt(spec, :passthrough)
        unless passthrough.nil?
          warn "Microsandbox: secret passthrough: is deprecated; use allow_placeholder_for:", uplevel: 4
          placeholder_hosts |= secret_host_list(passthrough, "passthrough")
        end
        out["allow_placeholder_for"] = placeholder_hosts unless placeholder_hosts.empty?
        pl = fetch_opt(spec, :placeholder)
        out["placeholder"] = pl.to_s unless pl.nil?
        set_bool(out, "require_tls_identity", fetch_opt(spec, :require_tls_identity))
        action = fetch_opt(spec, :violation_action)
        out["violation_action"] = normalize_violation_action(action, "violation_action") unless action.nil?
        sub = fetch_opt(spec, :substitution)
        out["substitution"] = normalize_substitution(sub, env) unless sub.nil?
        out
      end

      # A host list (String or Array of Strings), as Strings. Empty entries are
      # rejected: an empty host pattern matches nothing the caller meant.
      def secret_host_list(hosts, key)
        return [] if hosts.nil?
        list = Array(hosts).map(&:to_s)
        if list.any?(&:empty?)
          raise ArgumentError, "secret #{key}: entries must be non-empty host names"
        end
        list
      end

      # `substitution: { headers:, header_fields:, query:, body: }` — where the
      # real value replaces the placeholder. Defaults: headers on, query and
      # body off. Rejects a spec that would leave no location enabled, and
      # `header_fields:` together with `headers: false` (the upstream builder
      # and validator refuse both; checked here so neither reaches the core).
      def normalize_substitution(sub, env)
        raise ArgumentError, "secret #{env.to_s.inspect}: substitution: must be a Hash" unless sub.is_a?(Hash)
        unknown = sub.keys.map(&:to_s) - SUBSTITUTION_KEYS
        unless unknown.empty?
          raise ArgumentError,
            "secret #{env.to_s.inspect}: unknown substitution key(s) #{unknown.map { |k| ":#{k}" }.join(", ")} " \
            "(expected :headers, :header_fields, :query, :body)"
        end
        out = {}
        %i[headers query body].each { |k| set_bool(out, k.to_s, fetch_opt(sub, k)) }
        fields = fetch_opt(sub, :header_fields)
        unless fields.nil?
          fields = Array(fields).map(&:to_s)
          if !fields.empty? && out["headers"] == false
            raise ArgumentError,
              "secret #{env.to_s.inspect}: substitution header_fields: requires headers substitution (drop headers: false)"
          end
          out["header_fields"] = fields
        end
        headers = out.fetch("headers") { true }
        unless headers || out["query"] || out["body"]
          raise ArgumentError,
            "secret #{env.to_s.inspect}: substitution must leave at least one of headers, query, or body enabled"
        end
        out
      end

      # Read a symbol-or-string key from a Hash, distinguishing an explicit
      # `false`/`nil` value from an absent key.
      def fetch_opt(spec, sym)
        return spec[sym] if spec.key?(sym)
        spec[sym.to_s]
      end

      # Write a boolean option onto `out`, honoring an explicit `false` (to
      # disable a default-on toggle) while leaving an absent (`nil`) value unset.
      # Centralizes the "probe presence, not truthiness" rule for all the boolean
      # toggles (require_tls/inject_*/verify_upstream/block_quic/rebind_protection/
      # trust_host_cas) so a future toggle can't silently drop a `false`.
      def set_bool(out, key, value)
        out[key] = (value ? true : false) unless value.nil?
      end

      # Map a secret-leak action onto the canonical underscore spelling the
      # native layer expects. Also accepts the upstream kebab-case wire spellings
      # ("block-and-log"/"block-and-terminate") used by the CLI, Go SDK, and
      # sandbox config files, so a policy copied from another SDK ports over
      # unchanged instead of being rejected. Runtime v0.7 has no sandbox-wide
      # passthrough action; per-secret `allow_placeholder_for:` replaces it.
      def normalize_violation_action(spec, key)
        unless spec.is_a?(String) || spec.is_a?(Symbol)
          raise ArgumentError, "#{key}: must be a String or Symbol (got #{spec.class})"
        end
        action = spec.to_s.strip.downcase.tr("-", "_")
        if action == "passthrough"
          raise ArgumentError,
            "#{key}: :passthrough was removed in 0.18.0 (runtime v0.7); list the hosts that may " \
            "receive the unchanged placeholder in each secret's allow_placeholder_for: instead"
        end
        unless %w[block block_and_log block_and_terminate].include?(action)
          raise ArgumentError,
            "unknown #{key} #{spec.inspect} (expected block, " \
            "block_and_log/block-and-log, or block_and_terminate/block-and-terminate)"
        end
        action
      end

      # Normalize the `dns:` config Hash for the native layer.
      # Normalize the `rate_limiter:` Hash (v0.6.9) — per-direction
      # bandwidth/ops token buckets — for the native layer. Mirrors the Python
      # SDK's `NetworkRateLimiter`/`RateLimiter`/`TokenBucket` shapes as plain
      # Hashes: `{egress: {bandwidth: {size:, refill_time_ms:, one_time_burst:},
      # ops: {...}}, ingress: {...}}`.
      def normalize_rate_limiter(rl)
        raise ArgumentError, "rate_limiter: must be a Hash" unless rl.is_a?(Hash)
        out = {}
        %i[egress ingress].each do |dir|
          spec = fetch_opt(rl, dir)
          next if spec.nil?
          unless spec.is_a?(Hash)
            raise ArgumentError, "rate_limiter #{dir}: must be a Hash"
          end
          dout = {}
          %i[bandwidth ops].each do |dim|
            bucket = fetch_opt(spec, dim)
            next if bucket.nil?
            unless bucket.is_a?(Hash)
              raise ArgumentError, "rate_limiter #{dir} #{dim}: must be a Hash"
            end
            size = fetch_opt(bucket, :size)
            refill = fetch_opt(bucket, :refill_time_ms)
            if size.nil? || refill.nil?
              raise ArgumentError,
                "rate_limiter #{dir} #{dim}: requires size: and refill_time_ms:"
            end
            bout = {"size" => Integer(size), "refill_time_ms" => Integer(refill)}
            burst = fetch_opt(bucket, :one_time_burst)
            bout["one_time_burst"] = Integer(burst) if burst
            dout[dim.to_s] = bout
          end
          out[dir.to_s] = dout
        end
        out
      end

      # Normalize the `vsock:` create option (v0.6.9) into the native array of
      # route Hashes. Accepts the Python SDK's two shapes: a Hash of
      # `{ host_socket => port }` (stream sockets), or an Array of
      # `{host_socket:, port:, socket_type: :stream|:dgram}` Hashes.
      def normalize_vsock(vsock)
        if vsock.is_a?(Hash)
          vsock.map { |path, port| {"host_socket" => path.to_s, "port" => Integer(port)} }
        elsif vsock.is_a?(Array)
          vsock.map do |route|
            unless route.is_a?(Hash)
              raise ArgumentError, "vsock: array entries must be Hashes {host_socket:, port:, socket_type:}"
            end
            path = fetch_opt(route, :host_socket)
            port = fetch_opt(route, :port)
            if path.nil? || port.nil?
              raise ArgumentError, "vsock route requires host_socket: and port:"
            end
            out = {"host_socket" => path.to_s, "port" => Integer(port)}
            st = fetch_opt(route, :socket_type)
            out["socket_type"] = st.to_s if st
            out
          end
        else
          raise ArgumentError,
            "vsock: must be a Hash of {host_socket => port} or an Array of route Hashes"
        end
      end

      def normalize_dns(dns)
        raise ArgumentError, "dns: must be a Hash" unless dns.is_a?(Hash)
        out = {}
        ns = dns[:nameservers] || dns["nameservers"]
        out["nameservers"] = Array(ns).map(&:to_s) if ns
        set_bool(out, "rebind_protection", fetch_opt(dns, :rebind_protection))
        qt = dns[:query_timeout_ms] || dns["query_timeout_ms"]
        out["query_timeout_ms"] = Integer(qt) if qt
        out
      end

      HTTP_KEYS = %i[deny_response format network_message secret_message].freeze
      private_constant :HTTP_KEYS

      # Normalize the `http:` deny-response Hash (runtime v0.7). Validation
      # mirrors the Python SDK's HttpConfig; the two message keys additionally
      # need JSON responses that are switched on, the only mode that uses them.
      def normalize_http(http)
        unless http.is_a?(Hash)
          raise ArgumentError, "http: must be a Hash (deny_response:, format:, network_message:, secret_message:)"
        end
        given = http.to_h { |key, value| [key.to_sym, value] }.compact
        unknown = given.keys - HTTP_KEYS
        unless unknown.empty?
          raise ArgumentError, "unknown http: key(s) #{unknown.join(", ")} (expected #{HTTP_KEYS.join(", ")})"
        end
        out = {}
        if given.key?(:deny_response)
          value = given[:deny_response]
          raise ArgumentError, "http: deny_response: must be true or false" unless value == true || value == false
          out["deny_response"] = value
        end
        if given.key?(:format)
          value = given[:format]
          format = (value.is_a?(Symbol) || value.is_a?(String)) ? value.to_s.downcase : nil
          raise ArgumentError, "http: format: must be :json or :text, got #{value.inspect}" unless %w[json text].include?(format)
          out["format"] = format
        end
        %i[network_message secret_message].each do |key|
          next unless given.key?(key)
          value = given[key]
          raise ArgumentError, "http: #{key}: must be a String" unless value.is_a?(String)
          raise ArgumentError, "http: #{key}: needs the JSON format (it is the JSON `message`)" if out["format"] == "text"
          raise ArgumentError, "http: #{key}: has no effect with deny_response: false" if out["deny_response"] == false
          out[key.to_s] = value
        end
        out
      end

      # Normalize the `tls:` interception-tuning Hash for the native layer.
      def normalize_tls(tls)
        raise ArgumentError, "tls: must be a Hash" unless tls.is_a?(Hash)
        out = {}
        bypass = tls[:bypass] || tls["bypass"]
        out["bypass"] = Array(bypass).map(&:to_s) if bypass
        set_bool(out, "verify_upstream", fetch_opt(tls, :verify_upstream))
        ports = tls[:intercepted_ports] || tls["intercepted_ports"]
        out["intercepted_ports"] = Array(ports).map { |p| Integer(p) } if ports
        set_bool(out, "block_quic", fetch_opt(tls, :block_quic))
        %i[upstream_ca_cert intercept_ca_cert intercept_ca_key].each do |k|
          v = tls[k] || tls[k.to_s]
          out[k.to_s] = v.to_s if v
        end
        out
      end

      # Normalize an rlimits Hash into [resource, soft, hard] triples for the
      # native layer. Each value is either a single limit (soft == hard) or a
      # [soft, hard] pair. Shared by {Sandbox.create} and {Sandbox#exec}.
      def normalize_rlimits(rlimits)
        rlimits.map do |resource, limit|
          soft, hard = limit.is_a?(Array) ? [limit[0], limit[1]] : [limit, limit]
          [resource.to_s, Integer(soft), Integer(hard)]
        end
      end

      # True when `image` names a disk-image rootfs the way the core auto-detects
      # one: a local-path-looking string (`/`, `./`, `../` prefix) whose extension
      # is a recognized disk-image format. This re-implements two upstream
      # heuristics the native layer can't reach from here (the `microsandbox`
      # crate re-exports neither): `looks_like_local_path_text`
      # (microsandbox/crates/utils/lib/lib.rs) and `DiskImageFormat::from_extension`
      # / `FromStr` (microsandbox/packages/microsandbox-types/rust/lib/domain.rs,
      # qcow2/raw/vmdk). Keep both in sync when bumping the pinned runtime tag —
      # the "disk_image_rootfs? contract" examples in sandbox_spec.rb pin it.
      def disk_image_rootfs?(image)
        s = image.to_s
        return false unless s.start_with?("/", "./", "../")
        DISK_IMAGE_EXTENSIONS.include?(File.extname(s).delete_prefix(".").downcase)
      end

      # Normalize volumes (Hash of guest_path => spec) into per-mount string-keyed
      # Hashes for the native layer. A spec is a host path String (a read-write
      # bind mount) or a Hash describing the mount:
      #   { bind: "/host", ro: true, noexec: true }            # host bind mount
      #   { bind: "/host", quota_mib: 16_384 }                  # raise the 4 GiB cap
      #   { named: "vol" }                                       # named volume
      #   { tmpfs: true, size_mib: 64 }                          # memory-backed
      #   { disk: "/img.raw", format: "raw", fstype: "ext4" }   # disk-image mount
      # Any mount may also carry stat_virtualization: (:strict/:relaxed/:off) and
      # host_permissions: (:private/:mirror); a bind/named mount may carry
      # uid:/gid: (the fallback guest owner); a bind mount may carry quota_mib:.
      # Coerce the `root_disk:` argument — an Integer (managed size in MiB), a
      # {RootDisk} factory Hash, or an equivalent hand-written Hash — into the
      # wire shape, validating kind/field combinations up front (mirrors the
      # Python SDK's extract_root_disk guards).
      def normalize_root_disk(root_disk)
        return coerce_root_disk_size(root_disk, "root_disk:") unless root_disk.is_a?(Hash)

        spec = root_disk.transform_keys(&:to_s)
        kind = (spec["kind"] || "managed").to_s
        case kind
        when "managed", "tmpfs"
          %w[path format fstype].each do |key|
            if spec[key]
              raise ArgumentError, "root_disk #{key}: is only valid for the disk kind"
            end
          end
          h = {"kind" => kind}
          if spec["size_mib"]
            h["size_mib"] = coerce_root_disk_size(spec["size_mib"], "root_disk size_mib:")
          end
          h
        when "disk", "disk-image", "disk_image"
          path = spec["path"]
          if path.nil? || path.to_s.empty?
            raise ArgumentError, "root_disk disk kind requires path:"
          end
          if spec["size_mib"]
            raise ArgumentError, "root_disk size_mib: is not valid for a disk image " \
              "(the image file determines the size)"
          end
          h = {"kind" => "disk", "path" => path.to_s}
          h["format"] = spec["format"].to_s if spec["format"]
          h["fstype"] = spec["fstype"].to_s if spec["fstype"]
          h
        when "flat"
          %w[path format].each do |key|
            if spec[key]
              raise ArgumentError, "root_disk #{key}: is only valid for the disk kind"
            end
          end
          h = {"kind" => "flat"}
          if spec["size_mib"]
            h["size_mib"] = coerce_root_disk_size(spec["size_mib"], "root_disk size_mib:")
          end
          h["fstype"] = spec["fstype"].to_s if spec["fstype"]
          if spec["clone"]
            clone = spec["clone"].to_s
            unless %w[auto copy reflink].include?(clone)
              raise ArgumentError,
                "unknown root_disk clone strategy #{clone.inspect} (expected auto/copy/reflink)"
            end
            h["clone"] = clone
          end
          h
        else
          raise ArgumentError,
            "unknown root_disk kind #{kind.inspect} (expected managed/tmpfs/disk/flat)"
        end
      end

      # Coerce + range-check a root-disk size. The wire carries u32 MiB; an
      # out-of-range value would otherwise surface as a confusing ext-level
      # type error (or a raw RangeError from the native conversion).
      def coerce_root_disk_size(value, label)
        mib = Integer(value)
        unless mib.positive? && mib <= 4_294_967_295
          raise ArgumentError,
            "#{label} must be a positive size in MiB that fits in 32 bits (got #{mib})"
        end
        mib
      end

      def normalize_volumes(volumes)
        volumes.map do |guest, spec|
          mount = {"guest" => guest.to_s}
          case spec
          when String
            mount["kind"] = "bind"
            mount["source"] = spec
          when Hash
            apply_mount_kind(mount, spec, guest)
            apply_mount_flags(mount, spec)
          else
            raise ArgumentError, "invalid volume spec for #{guest.inspect}: #{spec.inspect}"
          end
          mount
        end
      end

      # Resolve a volume spec Hash's mount kind + source/size/format/fstype.
      def apply_mount_kind(mount, spec, guest)
        if (bind = spec[:bind] || spec["bind"])
          mount["kind"] = "bind"
          mount["source"] = bind.to_s
        elsif (named = spec[:named] || spec["named"])
          mount["kind"] = "named"
          mount["source"] = named.to_s
        elsif spec[:tmpfs] || spec["tmpfs"]
          mount["kind"] = "tmpfs"
        elsif (disk = spec[:disk] || spec["disk"])
          mount["kind"] = "disk"
          mount["source"] = disk.to_s
          fmt = spec[:format] || spec["format"]
          mount["format"] = fmt.to_s if fmt
        else
          raise ArgumentError,
            "volume spec for #{guest.inspect} needs :bind, :named, :tmpfs, or :disk"
        end
        size = spec[:size_mib] || spec["size_mib"]
        mount["size_mib"] = Integer(size) if size
        fstype = spec[:fstype] || spec["fstype"]
        mount["fstype"] = fstype.to_s if fstype
        # Bind-mount guest-write quota (MiB). Overrides the runtime's default
        # budget (4 GiB as of v0.5.10); the core applies it only to bind mounts
        # and rejects it on tmpfs/disk/named. `0` is forwarded as-is (a zero
        # budget), not treated as "unset".
        quota = spec[:quota_mib] || spec["quota_mib"]
        mount["quota_mib"] = Integer(quota) if quota
      end

      # Apply a volume spec Hash's mount flags. `ro:`/`readonly:` makes the mount
      # read-only; `noexec:`/`nosuid:`/`nodev:` set the matching flags;
      # `stat_virtualization:`/`host_permissions:` set the passthrough policies
      # (only valid on bind/named — the core rejects them on tmpfs/disk).
      # `follow_root_symlinks:` opts out of the default-on mount-root symlink
      # protection (runtime v0.6.7; bind/named only — the core silently ignores
      # it on tmpfs/disk mounts, so reject those here instead).
      # `uid:`/`gid:` pin the fallback guest owner (runtime v0.6.15) — see
      # {apply_mount_owner}.
      def apply_mount_flags(mount, spec)
        mount["readonly"] = true if spec[:ro] || spec["ro"] || spec[:readonly] || spec["readonly"]
        mount["noexec"] = true if spec[:noexec] || spec["noexec"]
        mount["nosuid"] = true if spec[:nosuid] || spec["nosuid"]
        mount["nodev"] = true if spec[:nodev] || spec["nodev"]
        apply_legacy_mount_options(mount, spec)
        sv = spec[:stat_virtualization] || spec["stat_virtualization"]
        mount["stat_virtualization"] = sv.to_s if sv
        hp = spec[:host_permissions] || spec["host_permissions"]
        mount["host_permissions"] = hp.to_s if hp
        follow = spec.fetch(:follow_root_symlinks, spec["follow_root_symlinks"])
        unless follow.nil?
          unless %w[bind named].include?(mount["kind"])
            raise ArgumentError,
              "follow_root_symlinks: only applies to bind/named mounts " \
              "(got a #{mount["kind"]} mount); a #{mount["kind"]} mount has no host root to protect"
          end
          mount["follow_root_symlinks"] = !!follow
        end
        apply_mount_owner(mount, spec)
      end

      # Apply a volume spec Hash's fallback mount ownership (runtime v0.6.15,
      # upstream #1451). Host files carrying no per-file stat override surface in
      # the guest as `uid:`/`gid:` instead of the runtime's fallback owner; the
      # pair travels on the wire as `override_uid`/`override_gid` (the core's
      # `MountBuilder#owner`), mirroring the Python SDK's concise `uid:`/`gid:`
      # public names over the same wire fields.
      #
      # Validation mirrors the Python SDK exactly: the two must be given
      # together, each must be a plain Integer in the u32 range, they need stat
      # virtualization (so `stat_virtualization: :off` conflicts), and they only
      # apply to bind/named mounts. The one Python rule with no Ruby counterpart
      # is "not supported for disk-backed named volumes": Python knows the
      # volume kind because its `Volume.named` carries it, while a Ruby
      # `{ named: "vol" }` spec only references an existing volume by name — the
      # core rejects that combination at create() instead.
      def apply_mount_owner(mount, spec)
        uid = spec.fetch(:uid, spec["uid"])
        gid = spec.fetch(:gid, spec["gid"])
        return if uid.nil? && gid.nil?

        if uid.nil? || gid.nil?
          raise ArgumentError, "mount uid: and gid: must be set together"
        end
        unless %w[bind named].include?(mount["kind"])
          raise ArgumentError,
            "uid:/gid: (mount owner) only applies to bind/named mounts " \
            "(got a #{mount["kind"]} mount), like stat_virtualization:/host_permissions:"
        end
        if mount["stat_virtualization"] == "off"
          raise ArgumentError,
            "uid:/gid: (mount owner) cannot be combined with stat_virtualization: :off — " \
            "`off` exposes literal host metadata, leaving no overlay to rewrite the owner in"
        end
        mount["override_uid"] = coerce_mount_owner_id(uid, "uid:")
        mount["override_gid"] = coerce_mount_owner_id(gid, "gid:")
      end

      # Range-check one mount owner ID. Deliberately stricter than the repo's
      # usual `Integer(value)` coercion: `Integer("1000")` and a truncating
      # `Integer(1000.7)` would both silently accept input that never named a
      # real owner. `is_a?(Integer)` also rejects `true`/`false`, matching the
      # Python SDK's `_mount_owner_id` (`type(value) is not int`, which excludes
      # `bool`).
      def coerce_mount_owner_id(value, label)
        unless value.is_a?(Integer) && value >= 0 && value <= 0xFFFF_FFFF
          raise ArgumentError,
            "#{label} must be an Integer between 0 and 4294967295 (got #{value.inspect})"
        end
        value
      end

      # Translate the pre-0.7.0 `options:` array form (e.g. options: %w[ro noexec])
      # onto the discrete boolean flags the native layer now consumes. Kept for
      # backward compatibility with configs written against 0.5.11–0.6.0. Unknown
      # tokens raise rather than being silently dropped: a mount requested
      # read-only/noexec that quietly mounted read-write/executable would be a
      # security regression, not a cosmetic one.
      def apply_legacy_mount_options(mount, spec)
        Array(spec[:options] || spec["options"]).each do |opt|
          case opt.to_s
          when "ro", "readonly" then mount["readonly"] = true
          # "rw" is read-write, the default — accepted as a no-op (the pre-0.7.0
          # native validator and the upstream wire form both treat it that way).
          # Dropping it would break a previously-valid `options:` array, which the
          # CHANGELOG promises is still honored.
          when "rw" then nil
          when "noexec" then mount["noexec"] = true
          when "nosuid" then mount["nosuid"] = true
          when "nodev" then mount["nodev"] = true
          else
            raise ArgumentError,
              "unknown mount option #{opt.inspect} in options: — use " \
              "ro/readonly, rw, noexec, nosuid, or nodev (or the matching boolean keys)"
          end
        end
      end

      # Normalize a list of patches (each a Hash from the {Patch} factory, or a
      # plain Hash) into string-keyed Hashes for the native layer. Values are
      # passed through unchanged (mode stays Integer, content stays String).
      def normalize_patches(patches)
        patches = [patches] if patches.is_a?(Hash) # a single patch, not a list of pairs
        Array(patches).map do |p|
          unless p.is_a?(Hash)
            # Name the type, not the value: a patch can carry file content.
            raise ArgumentError, "patch must be a Hash (use Microsandbox::Patch.*), got #{p.class}"
          end
          p.each_with_object({}) { |(k, v), acc| acc[k.to_s] = v }
        end
      end

      # Route the `network:` argument to the preset path (`opts["network"]`),
      # the composed-profiles path (`opts["network_profiles"]`), or the custom
      # policy path (`opts["network_policy"]`). Accepts profile Symbol(s)/Array,
      # a preset String/Symbol, a {NetworkPolicy}, or a plain Hash.
      def apply_network_opts(opts, network)
        norm = NetworkPolicy.coerce(network)
        return if norm.empty? # e.g. network: {} — leave the default policy in place

        if norm.keys == ["preset"]
          opts["network"] = norm["preset"]
        elsif norm.keys == ["profiles"]
          opts["network_profiles"] = norm["profiles"]
        else
          opts["network_policy"] = norm
        end
      end
    end

    def initialize(native)
      @native = native
    end

    # @return [String] the sandbox name
    def name
      @native.name
    end

    # The opaque, backend-assigned identity of the persisted sandbox (runtime
    # v0.6.16). Unlike {#name} — a reusable label — this is stable for the
    # sandbox's lifetime and changes once the same name is removed and
    # recreated, which is exactly what {#wait_for_status}/{#restart}/{#destroy}
    # check before acting.
    # @return [String]
    def id
      @native.id
    end

    # Run a command (no shell interpretation) and collect its output.
    #
    # @param command [String] the executable
    # @param args [Array<String>] arguments
    # @param cwd [String, nil] working directory
    # @param user [String, nil] user to run as
    # @param env [Hash, nil] extra environment variables
    # @param timeout [Numeric, nil] kill the command after N seconds and raise
    #   {ExecTimeoutError}. Omit or pass +nil+ for *no* timeout. Note the
    #   asymmetry: +0+ is **not** "disable" — it is an immediate (zero) deadline,
    #   so the command is killed before producing any output and {ExecTimeoutError}
    #   is raised. Use +nil+/omit, never +0+, to mean "no limit".
    # @param tty [Boolean] allocate a pseudo-terminal
    # @param stdin [String, Symbol, nil] bytes to feed to stdin, or +:pipe+ to
    #   open a streaming stdin pipe (write/close it via {ExecHandle#stdin}; only
    #   useful with the streaming variants)
    # @return [ExecOutput]
    def exec(command, args = [], cwd: nil, user: nil, env: nil, timeout: nil, tty: false, stdin: nil, rlimits: nil)
      ExecOutput.new(@native.exec(command.to_s, Array(args).map(&:to_s),
        exec_opts(cwd:, user:, env:, timeout:, tty:, stdin:, rlimits:)))
    end

    # Run a shell script (pipes, redirects, etc. allowed) and collect output.
    # @return [ExecOutput]
    def shell(script, cwd: nil, user: nil, env: nil, timeout: nil, tty: false, stdin: nil, rlimits: nil)
      ExecOutput.new(@native.shell(script.to_s,
        exec_opts(cwd:, user:, env:, timeout:, tty:, stdin:, rlimits:)))
    end

    # Run the image's resolved OCI `ENTRYPOINT` and `CMD` — the **default
    # workload** (runtime v0.6.9) — and collect output. {Sandbox.create} is
    # strictly boot-only, so this is how the image's own command gets
    # executed; override the durable CMD at create time via `cmd:`.
    #
    # Options match {#exec} minus the command itself.
    # @return [ExecOutput]
    # @raise [NoDefaultCommandError] when the image's effective entrypoint and
    #   CMD resolve to no executable command
    def exec_default(cwd: nil, user: nil, env: nil, timeout: nil, tty: false, stdin: nil, rlimits: nil)
      ExecOutput.new(@native.exec_default(
        exec_opts(cwd:, user:, env:, timeout:, tty:, stdin:, rlimits:)
      ))
    end

    # Run a command and stream its output as it arrives.
    #
    # Pass +stdin: :pipe+ to feed the process interactively: {ExecHandle#stdin}
    # then returns a writable sink; close it to send EOF (a process like +cat+
    # that reads until EOF will otherwise block forever).
    #
    # @note +timeout:+ is accepted for signature symmetry with {#exec} but is
    #   **not applied** on the streaming path (the runtime discards it). Enforce a
    #   deadline yourself around the iteration, or use blocking {#exec} with
    #   +timeout:+ for the kill-after-N-seconds behavior.
    # @return [ExecHandle]
    # @see ExecHandle
    def exec_stream(command, args = [], cwd: nil, user: nil, env: nil, timeout: nil, tty: false, stdin: nil, rlimits: nil)
      ExecHandle.new(@native.exec_stream(command.to_s, Array(args).map(&:to_s),
        exec_opts(cwd:, user:, env:, timeout:, tty:, stdin:, rlimits:, pipe_ok: true)))
    end

    # Run a shell script and stream its output as it arrives.
    # @note Like {#exec_stream}, +timeout:+ is accepted but **not applied** on
    #   the streaming path.
    # @return [ExecHandle]
    def shell_stream(script, cwd: nil, user: nil, env: nil, timeout: nil, tty: false, stdin: nil, rlimits: nil)
      ExecHandle.new(@native.shell_stream(script.to_s,
        exec_opts(cwd:, user:, env:, timeout:, tty:, stdin:, rlimits:, pipe_ok: true)))
    end

    # Run the default workload (see {#exec_default}) and stream its output.
    # @note Like {#exec_stream}, +timeout:+ is accepted but **not applied** on
    #   the streaming path.
    # @return [ExecHandle]
    # @raise [NoDefaultCommandError] when no executable default command resolves
    def exec_default_stream(cwd: nil, user: nil, env: nil, timeout: nil, tty: false, stdin: nil, rlimits: nil)
      ExecHandle.new(@native.exec_default_stream(
        exec_opts(cwd:, user:, env:, timeout:, tty:, stdin:, rlimits:, pipe_ok: true)
      ))
    end

    # Attach an interactive terminal to a command in the sandbox.
    #
    # Puts the **host** terminal into raw mode and forwards keystrokes (and
    # SIGWINCH resizes) to the guest until the command exits or the detach
    # sequence is typed. Requires a real TTY on stdin/stdout, so it is for CLI
    # use, not library/automation code (use {#exec}/{#exec_stream} there). Blocks
    # until the session ends. Mirrors the official SDKs' `attach`.
    #
    # @param command [String] the program to run
    # @param args [Array<String>] its arguments
    # @param cwd [String, nil] working directory
    # @param user [String, nil] user to run as
    # @param env [Hash, nil] extra environment variables
    # @param detach_keys [String, nil] detach sequence (e.g. "ctrl-p,ctrl-q";
    #   default "ctrl-]")
    # @param rlimits [Hash, nil] resource limits (see {#exec})
    # @return [Integer] the command's exit code (or the code at detach)
    def attach(command, args = [], cwd: nil, user: nil, env: nil, detach_keys: nil, rlimits: nil)
      opts = {}
      opts["cwd"] = cwd.to_s if cwd
      opts["user"] = user.to_s if user
      opts["env"] = env.each_with_object({}) { |(k, v), a| a[k.to_s] = v.to_s } if env
      opts["detach_keys"] = detach_keys.to_s if detach_keys
      if rlimits
        opts["rlimits"] = rlimits.map do |resource, limit|
          soft, hard = limit.is_a?(Array) ? [limit[0], limit[1]] : [limit, limit]
          [resource.to_s, Integer(soft), Integer(hard)]
        end
      end
      @native.attach(command.to_s, Array(args).map(&:to_s), opts)
    end

    # Attach an interactive terminal running the sandbox's default shell.
    # See {#attach} for the host-TTY requirements.
    # @return [Integer] the shell's exit code (or the code at detach)
    def attach_shell
      @native.attach_shell
    end

    # Attach an interactive terminal to the image's resolved OCI `ENTRYPOINT`
    # and `CMD` — the default workload (runtime v0.6.9). See {#attach} for the
    # host-TTY requirements and {#exec_default} for default-workload semantics.
    #
    # @param cwd [String, nil] working directory
    # @param user [String, nil] user to run as
    # @param env [Hash, nil] extra environment variables
    # @param detach_keys [String, nil] detach sequence (default "ctrl-]")
    # @param rlimits [Hash, nil] resource limits (see {#exec})
    # @return [Integer] the workload's exit code (or the code at detach)
    # @raise [NoDefaultCommandError] when no executable default command resolves
    def attach_default(cwd: nil, user: nil, env: nil, detach_keys: nil, rlimits: nil)
      opts = {}
      opts["cwd"] = cwd.to_s if cwd
      opts["user"] = user.to_s if user
      opts["env"] = env.each_with_object({}) { |(k, v), a| a[k.to_s] = v.to_s } if env
      opts["detach_keys"] = detach_keys.to_s if detach_keys
      if rlimits
        opts["rlimits"] = rlimits.map do |resource, limit|
          soft, hard = limit.is_a?(Array) ? [limit[0], limit[1]] : [limit, limit]
          [resource.to_s, Integer(soft), Integer(hard)]
        end
      end
      @native.attach_default(opts)
    end

    # Guest filesystem operations.
    # @return [FS]
    def fs
      @fs ||= FS.new(@native)
    end

    # SSH access to the sandbox — open a native in-process SSH client or prepare
    # a reusable server endpoint.
    # @return [SshOps]
    # @example
    #   sb.ssh.open_client { |c| puts c.exec("hostname").stdout }
    def ssh
      SshOps.new(@native)
    end

    # Latest resource-usage snapshot.
    #
    # Raises a {Microsandbox::Error} ("sandbox N has no verified live metrics
    # slot" since runtime v0.7) when called in the brief window right after
    # {Sandbox.create} returns, before the runtime has registered the
    # sandbox's metrics slot: create does not wait for the first sample, so the
    # slot goes live a beat *after* boot (within a few hundred milliseconds);
    # retry for that window rather than treating the first failure as fatal.
    # @return [Metrics]
    def metrics
      Metrics.new(@native.metrics)
    end

    # Health-check the guest agent without refreshing the idle timer. Sends
    # `core.ping` to the running sandbox and reports the round-trip latency.
    # Mirrors the official SDKs' `ping`.
    # @return [PingResult]
    def ping
      PingResult.new(@native.ping)
    end

    # Explicitly refresh this sandbox's idle-activity timer (resetting any
    # `idle_timeout:` countdown). Mirrors the official SDKs' `touch`.
    # @return [TouchResult]
    def touch
      TouchResult.new(@native.touch)
    end

    # Plan or apply a live modification of this sandbox: resize CPU/memory,
    # adjust env/labels/workdir, and rotate/remove secrets, without recreating
    # the sandbox. The apply is all-or-nothing under the chosen `policy:`: the
    # default `:no_restart` applies only changes that are live-capable *right
    # now* and raises if any requested change needs a restart (on a running
    # sandbox that includes env/labels/workdir and *adding* a secret — rotating
    # or removing an existing one is live). Pass `policy: :next_start` to
    # persist restart-required changes for the next start, or `:restart` to
    # restart and apply them now; use `dry_run: true` to preview each change's
    # disposition without applying anything. Mirrors the official SDKs'
    # `modify`. Returns a {ModificationPlan} classifying each change.
    #
    # @param cpus [Integer, nil] desired effective vCPU count
    # @param max_cpus [Integer, nil] desired boot-time maximum vCPU ceiling
    # @param memory [Integer, nil] desired effective guest memory in MiB
    # @param max_memory [Integer, nil] desired boot-time maximum memory (MiB)
    # @param root_disk_size [Integer, nil] desired root-disk size in MiB
    #   (runtime v0.6.9): grows the sandbox-owned managed upper or flat root
    #   disk. Growth-only, applied while the sandbox is stopped —
    #   restart/next-start semantics and backing-specific limits are enforced
    #   by the runtime
    # @param env [Hash, nil] environment variables to set for future execs
    # @param remove_env [Array<String>, nil] environment variable names to remove
    # @param labels [Hash, nil] labels to set
    # @param remove_labels [Array<String>, nil] label keys to remove
    # @param workdir [String, nil] desired working directory for future execs
    # @param secrets [Hash, nil] desired secret specs keyed by secret name. Each
    #   spec is a Hash with at most one of `env:` (host env var to read),
    #   `store:` (host secret-store reference), or `value:` (raw material), plus
    #   optional `placeholder:` and `allowed_hosts:` (Array of host patterns).
    # @param remove_secrets [Array<String>, nil] secret names to remove
    # @param policy [Symbol, String, nil] `:no_restart` (default — apply only
    #   changes that need no restart), `:next_start` (persist for the next
    #   start), or `:restart` (restart to apply restart-required changes)
    # @param dry_run [Boolean] compute the plan without applying anything
    # @return [ModificationPlan]
    def modify(**kwargs)
      opts = Sandbox.send(:build_modify_opts, **kwargs)
      ModificationPlan.new(JSON.parse(@native.modify(opts)))
    end

    # Read captured logs.
    #
    # @param tail [Integer, nil] only the last N entries
    # @param since_ms [Numeric, nil] only entries at/after this Unix ms
    # @param until_ms [Numeric, nil] only entries before this Unix ms
    # @param sources [Array<String,Symbol>, nil] filter by source
    #   ("stdout"/"stderr"/"output"/"system"/"all")
    # @return [Array<LogEntry>]
    def logs(tail: nil, since_ms: nil, until_ms: nil, sources: nil)
      opts = {}
      opts["tail"] = Integer(tail) if tail
      opts["since_ms"] = Float(since_ms) if since_ms
      opts["until_ms"] = Float(until_ms) if until_ms
      opts["sources"] = Array(sources).map(&:to_s) if sources
      @native.logs(opts).map { |entry| LogEntry.new(entry) }
    end

    # Stream resource-usage snapshots, one per interval tick, until the sandbox
    # stops. Requires metrics to be enabled for the sandbox.
    #
    # The first tick fires immediately, so opening the stream right after
    # {Sandbox.create} can hit the same metrics-slot startup window as {#metrics}
    # and yield a transient "no verified live metrics slot" error on that first
    # tick.
    # Because the stream is single-pass (a drained or errored stream is spent),
    # make sure the slot is live *before* opening it — e.g. retry {#metrics}
    # until it succeeds (the slot goes live within a few hundred milliseconds of
    # boot), then call {#metrics_stream}.
    # @param interval [Numeric] seconds between snapshots
    # @return [MetricsStream] an {Enumerable} of {Metrics}
    def metrics_stream(interval: 1.0)
      MetricsStream.new(@native.metrics_stream(coerce_duration(interval, "interval")))
    end

    # Stream captured logs as they appear.
    #
    # @param sources [Array<String,Symbol>, nil] filter by source
    #   ("stdout"/"stderr"/"output"/"system"/"all")
    # @param since_ms [Numeric, nil] start at the first entry at/after this Unix ms
    # @param from_cursor [String, nil] resume exactly after a prior {LogEntry#cursor}
    #   (mutually exclusive with since_ms; takes precedence if both given)
    # @param until_ms [Numeric, nil] stop before any entry at/after this Unix ms
    # @param follow [Boolean] keep the stream open for new entries past current EOF
    # @return [LogStream] an {Enumerable} of {LogEntry}
    def log_stream(sources: nil, since_ms: nil, from_cursor: nil, until_ms: nil, follow: false)
      opts = {}
      opts["sources"] = Array(sources).map(&:to_s) if sources
      opts["since_ms"] = Float(since_ms) if since_ms
      opts["from_cursor"] = from_cursor.to_s if from_cursor
      opts["until_ms"] = Float(until_ms) if until_ms
      opts["follow"] = true if follow
      LogStream.new(@native.log_stream(opts))
    end

    # Request a graceful shutdown and wait, without a deadline, until the
    # runtime has released the sandbox. Since runtime v0.7 nothing escalates to
    # a kill: bound the wait with {#stop_with_timeout}, force it with {#kill}.
    # For fire-and-return `request_*` control, fetch a {SandboxHandle} via
    # {Sandbox.get}.
    #
    # Scoped to *this exact* sandbox: as of runtime v0.6.16 the stop carries this
    # object's {#id}, so if the name has since been removed and recreated the
    # call raises {SandboxReplacedError} (or {SandboxNotFoundError} when nothing
    # holds the name any more) instead of terminating whatever sandbox now
    # answers to it. Same for {#kill}, {#drain} and {#stop_and_wait}.
    # @raise [SandboxReplacedError] if the name now refers to a different sandbox
    # @return [nil]
    def stop
      @native.stop
      nil
    end

    # Gracefully stop, then wait for the process to exit.
    # @return [ExitStatus]
    def stop_and_wait
      ExitStatus.new(@native.stop_and_wait)
    end

    # Request a graceful shutdown and wait at most `timeout` seconds (one
    # budget for dispatch and the runtime's release; runtime v0.7). Expiry
    # raises {StopTimeoutError} and kills nothing — the shutdown may still
    # complete later; call {#kill} if it must end now. A zero budget times out
    # before the request is sent. Scoped to this sandbox's {#id}, like {#stop}.
    # @param timeout [Numeric] seconds
    # @raise [StopTimeoutError] when the budget runs out
    # @return [nil]
    def stop_with_timeout(timeout)
      @native.stop_with_timeout(coerce_duration(timeout, "timeout"))
      nil
    end

    # Force-kill the sandbox, then wait up to 5 seconds to observe it stopped.
    # Taking the name's transition lock first has no deadline: while another
    # lifecycle operation holds it, this waits. Use {#kill_with_timeout} for
    # one bound over the whole call.
    # @return [nil]
    def kill
      @native.kill
      nil
    end

    # Force-kill under one budget of `timeout` seconds that covers the
    # transition lock, the kill request and observing the stop. Expiry raises
    # {Error}; the sandbox may then still be running.
    # @param timeout [Numeric]
    # @return [nil]
    def kill_with_timeout(timeout)
      @native.kill_with_timeout(coerce_duration(timeout, "timeout"))
      nil
    end

    # Trigger a graceful drain (SIGUSR1).
    # @return [nil]
    def drain
      @native.drain
      nil
    end

    # Wait for the sandbox process to exit.
    # @return [ExitStatus]
    def wait
      ExitStatus.new(@native.wait)
    end

    # Block until *this exact* sandbox reaches +status+ (runtime v0.6.16). If
    # the name has since been recreated as a different sandbox, this raises
    # {SandboxReplacedError} rather than silently redirecting the wait to the
    # replacement.
    #
    # The wait is uninterruptible from Ruby: the native call blocks with the GVL
    # released and no unblock function, so Ctrl-C (and any other signal) only
    # lands once it returns. There is no built-in timeout either — the core
    # polls every 100ms forever, by design, leaving the deadline to the caller.
    # So wait only for a state this *backend* can actually reach (`:created` and
    # `:paused` are cloud-side states, unreachable locally), and if you need a
    # deadline, run this on a Thread of its own and enforce the timeout there
    # (`Timeout.timeout` around it would not fire).
    # @param status [Symbol, String] :created, :starting, :running, :draining,
    #   :paused, :stopped, or :crashed
    # @raise [ArgumentError] on an unknown status name
    # @return [SandboxHandle] a fresh handle observed in that state (mirrors the
    #   official SDKs, which return a handle from both `Sandbox` and
    #   `SandboxHandle`)
    def wait_for_status(status)
      SandboxHandle.new(@native.wait_for_status(self.class.send(:coerce_status, status)))
    end

    # Stop and start *this exact* sandbox, returning the new live sandbox
    # (runtime v0.6.16). A created/stopped/crashed sandbox is started directly.
    # This handle is spent afterwards — use the returned one.
    # @param force [Boolean] force-kill instead of requesting a graceful shutdown
    # @param timeout [Numeric, nil] graceful-shutdown budget in seconds (the
    #   core's default is 10); expiry raises {StopTimeoutError} and kills
    #   nothing (runtime v0.7)
    # @param detached [Boolean] start the replacement detached
    # @raise [SandboxReplacedError] if the name now refers to a different sandbox
    # @return [Sandbox]
    def restart(force: false, timeout: nil, detached: false)
      # Boots a microVM again, so it needs a provisioned runtime — the sandbox
      # this object came from may have been created in a different process.
      Microsandbox.ensure_runtime!
      opts = self.class.send(:build_restart_opts, force: force, timeout: timeout, detached: detached)
      self.class.new(@native.restart(opts))
    end

    # Stop and remove *this exact* sandbox (runtime v0.6.16) — the convergent
    # equivalent of {#stop} followed by {Sandbox.remove}, with an identity check
    # that refuses to remove a same-name replacement.
    # @param force [Boolean] force-kill instead of requesting a graceful shutdown
    # @param timeout [Numeric, nil] graceful-shutdown budget in seconds (the
    #   core's default is 10); expiry raises {StopTimeoutError} and kills
    #   nothing (runtime v0.7)
    # @raise [SandboxReplacedError] if the name now refers to a different sandbox
    # @return [nil]
    def destroy(force: false, timeout: nil)
      @native.destroy(self.class.send(:build_destroy_opts, force: force, timeout: timeout))
      nil
    end

    # The live status, fetched from the backend (a round-trip per call).
    # @return [Symbol] :created, :starting, :running, :draining, :paused,
    #   :stopped, or :crashed
    def status
      @native.status.to_sym
    end

    # Embedded version of the executable selected by this sandbox's local
    # context. Returns nil for remote sandboxes or an unversioned executable.
    def local_runtime_version = @native.local_runtime_version

    # @return [Boolean] whether this handle owns the sandbox process lifecycle
    #   (i.e. stopping it or dropping the handle terminates the sandbox)
    def owns_lifecycle?
      @native.owns_lifecycle
    end

    # Detach this handle: disarm the stop-on-drop safety net so the sandbox
    # keeps running after this handle is gone (and after this process exits).
    # @return [nil]
    def detach
      @native.detach
      nil
    end

    # Pin this sandbox to the run it holds, so a sandbox stopped elsewhere
    # stays stopped. Unpinned, the first guest operation after another process
    # stops the sandbox boots it again (same {#id}, a new VM owned by this
    # process). Pinned, guest operations ({#exec}, {#shell}, {#fs}, {#ping},
    # {#touch}, {#attach}, {#ssh}) never start the sandbox and never follow a
    # later run: once the pinned run is no longer running (stopped, crashed,
    # draining, or restarted by anyone), they raise {SandboxNotRunningError}.
    # So do the streams and exec handles opened from this object once the run
    # ends: each stream chunk and exec output event is handed over only after
    # the run is confirmed running, so data queued before a drain or stop is
    # not delivered after it, and writes, stdin, close and exec
    # +signal+/+kill+/+resize+ confirm the run before sending. +wait+ and
    # +collect+ raise it when the run ended under them. Results that were
    # already complete (an exit status, an exec timeout, a guest-reported
    # error) are returned as they are.
    #
    # The object never adopts another run: a {#modify} through it that would
    # restart the sandbox raises {UnsupportedError} before changing anything.
    # Other explicit lifecycle calls ({#stop}, {#kill}, {#restart}, ...) keep
    # their meaning. The pin cannot be undone; use {Sandbox.get} for a fresh
    # handle. For a sandbox this process creates, pin the returned object:
    # <tt>Sandbox.create(...).pin_run</tt>. If a start of this sandbox is in
    # progress on this object, +pin_run+ waits for it and pins the run it
    # started.
    # @raise [SandboxNotRunningError] if this object holds no run
    # @raise [UnsupportedError] for a remote (cloud) sandbox
    # @return [self]
    def pin_run
      @native.pin_run
      self
    end

    # @return [Boolean] whether {#pin_run} (or {SandboxHandle#connect}) pinned
    #   this object to its run
    def run_pinned?
      @native.run_pinned
    end

    # Whether the run this object holds is still the sandbox's running run.
    # Read-only: never starts the sandbox or connects to another run.
    # @raise [SandboxReplacedError] if the name now refers to a different sandbox
    # @raise [SandboxNotFoundError] if the sandbox was removed
    # @raise [UnsupportedError] for a remote (cloud) sandbox
    # @return [Boolean] false when this object holds no run (closed, or never
    #   started), or its run is draining, has ended, or was followed by a
    #   later run
    def holds_running_run?
      @native.holds_running_run
    end

    # Release this object's agent connection without waiting for garbage
    # collection. Each sandbox's relay accepts at most 128 client connections,
    # and every connected object holds one until it is closed or collected.
    # Pins the object first, so later guest operations raise
    # {SandboxNotRunningError} instead of reconnecting. The connection closes
    # once no stream or exec handle opened from this object is still open.
    # Closing twice is a no-op.
    # @raise [SandboxStillRunningError] if this object owns its run's lifecycle
    #   (see {#owns_lifecycle?}) and that run has not ended: dropping the
    #   owner would stop the sandbox, so stop it or {#detach} first
    # @raise [UnsupportedError] for a remote (cloud) sandbox
    # @return [nil]
    def close
      @native.close
      nil
    end

    def inspect
      "#<Microsandbox::Sandbox name=#{name.inspect}>"
    end

    private

    # Instance-side shim for the shared, class-private duration validator (used
    # by #exec/#shell timeouts, #stop/#kill, and #metrics_stream).
    def coerce_duration(value, label)
      self.class.send(:coerce_duration, value, label)
    end

    def exec_opts(cwd:, user:, env:, timeout:, tty:, stdin:, rlimits:, pipe_ok: false)
      opts = {}
      opts["cwd"] = cwd.to_s if cwd
      opts["user"] = user.to_s if user
      opts["env"] = env.each_with_object({}) { |(k, v), a| a[k.to_s] = v.to_s } if env
      opts["timeout"] = coerce_duration(timeout, "timeout") if timeout
      opts["tty"] = true if tty
      # stdin is a closed set of modes, mirroring the official SDKs:
      #   nil / :null  — no stdin (the guest sees /dev/null)
      #   :pipe        — open a streaming stdin pipe; write via {ExecHandle#stdin}
      #                  and close to send EOF. Only meaningful for the streaming
      #                  variants (which return an ExecHandle); a blocking
      #                  exec/shell collects to completion and has nowhere to hand
      #                  back the sink, so a piped process reading stdin would
      #                  block forever waiting for EOF — rejected there.
      #   a String     — fed as a fixed byte buffer (closed automatically).
      # An unrecognized Symbol is a loud error rather than being fed as its bytes
      # (so a typo'd or mistaken `stdin: :null`-style mode never silently sends
      # the literal characters of the mode name to the process).
      case stdin
      when nil, :null then nil
      when :pipe
        unless pipe_ok
          raise ArgumentError,
            "stdin: :pipe is only valid for the streaming variants (exec_stream/" \
            "shell_stream/exec_default_stream) — a blocking exec cannot expose a " \
            "writable stdin sink; pass a String to feed bytes"
        end
        opts["stdin_pipe"] = true
      when Symbol
        raise ArgumentError,
          "unknown stdin mode #{stdin.inspect}; expected nil or :null (no stdin), " \
          ":pipe (exec_stream/shell_stream only), or a String of bytes to feed"
      else
        bytes = String.try_convert(stdin) or
          raise TypeError, "stdin must be nil, :null, :pipe, or a String (got #{stdin.class})"
        opts["stdin"] = bytes
      end
      if rlimits
        opts["rlimits"] = rlimits.map do |resource, limit|
          soft, hard = limit.is_a?(Array) ? [limit[0], limit[1]] : [limit, limit]
          [resource.to_s, Integer(soft), Integer(hard)]
        end
      end
      opts
    end
  end

  # A streaming image-pull + create session, from {Sandbox.create_with_progress}.
  # Iterate it (it is {Enumerable}) to consume progress-event Hashes as the image
  # pulls, then call {#sandbox} to get the booted {Sandbox}. Each event Hash has a
  # "kind" key (e.g. "resolving", "resolved", "layer_download_progress",
  # "layer_materialize_progress", "complete") plus kind-specific fields.
  #
  # @note **Single-pass, forward-only, single-consumer.** `each` drains a
  #   one-shot native progress channel — not rewindable, iterate once from a
  #   single thread. {#sandbox} works whether or not you iterated (it awaits the
  #   create either way), so you can skip `each` entirely; but don't expect a
  #   second `each` to replay the events.
  #
  # @example
  #   session = Microsandbox::Sandbox.create_with_progress("box", image: "python")
  #   session.each { |ev| puts "#{ev["kind"]} #{ev["downloaded_bytes"]}" }
  #   sb = session.sandbox
  #   begin
  #     sb.exec("python", ["-V"])
  #   ensure
  #     sb.stop
  #   end
  class PullSession
    include Enumerable

    def initialize(native)
      @native = native
    end

    # Yield each progress-event Hash until the pull finishes. Returns an
    # Enumerator when called without a block.
    # @yieldparam event [Hash]
    # @return [self, Enumerator]
    def each
      return enum_for(:each) unless block_given?

      while (event = @native.recv)
        yield event
      end
      self
    end

    # The booted sandbox. Joins the create task (draining any remaining pull
    # progress first), so call it after iterating progress. The returned
    # {Sandbox} is live — stop it when done. Memoized: the native result can be
    # taken only once, so a later call returns the same {Sandbox}, or re-raises
    # the same error if the create failed.
    #
    # Interrupt-safe like {Sandbox.create}: if a `Timeout.timeout` (or another
    # `Thread#raise`/`Thread#kill`) arrives while this is waiting, the sandbox
    # the session produced is stopped before the exception propagates rather
    # than left running with nothing referring to it. The result is consumed
    # by then, so a later call raises instead of returning a sandbox.
    # @return [Sandbox]
    def sandbox
      raise @failure if @failure
      @sandbox ||= Sandbox.acquire { @native.result }
    rescue Microsandbox::Error => e
      @failure ||= e
      raise
    end
  end
end
