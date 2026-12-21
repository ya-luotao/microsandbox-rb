//! Strict streams and errors for sandboxes pinned to one run
//! (`Sandbox#pin_run`, `SandboxHandle#connect`).
//!
//! The core never starts or follows a later run for a pinned sandbox: guest
//! operations that *begin* after the run ended fail with `SandboxNotRunning`.
//! Two gaps remain for work already open when another process stops the
//! sandbox, and this module closes both for pinned sandboxes:
//!
//! - **Queued data.** Chunks and events the guest sent before the stop stay
//!   queued in the agent client (its per-stream queues are bounded, so the
//!   reader may not even have seen the connection close yet). A stream item is
//!   handed to Ruby only if the opening run was confirmed running in the
//!   catalog within the last [`FRESH`]; otherwise it is confirmed again first,
//!   at once if the run's connection has closed. Once the run is found gone
//!   the handle reports `SandboxNotRunning` for good (sticky), so a later
//!   `close` or write reports the same.
//! - **Transport errors.** An operation in flight fails with whatever the
//!   dropped connection reports ("agent client error: client closed", "exec
//!   session ended without exit event", ...). Those connection-loss errors
//!   become `SandboxNotRunning` when the run is confirmed gone. Definite
//!   results (an exec timeout, a guest-reported filesystem error, an exit
//!   status) are never rewritten.
//!
//! The run is identified by the core's `RunWatch`, taken when the operation
//! opens. It holds neither the agent connection nor the run, so closing the
//! sandbox object (which releases its connection) is not mistaken for a
//! stopped VM, and a leftover handle never keeps a run alive.

use std::sync::Mutex;
use std::time::{Duration, Instant};

use microsandbox::sandbox::RunWatch;
use microsandbox::{AgentClientError, MicrosandboxError, MicrosandboxResult};

/// How long a catalog confirmation that the run is running covers stream items.
/// One confirmation costs a few hundred microseconds; a chatty exec delivers
/// thousands of events a second.
pub const FRESH: Duration = Duration::from_millis(50);

/// Filesystem errors the core raises when the agent connection went away under
/// a stream (as opposed to a guest-reported failure, which is definite).
const FS_CONNECTION_LOST: &[&str] = &[
    "filesystem read stream closed before terminal response",
    "filesystem stream client closed",
    "filesystem write stream failed or closed",
];

#[derive(Default)]
pub struct RunPin {
    /// `None` for an unpinned sandbox: every method is then a pass-through.
    watch: Option<RunWatch>,
    state: Mutex<PinState>,
}

#[derive(Default)]
struct PinState {
    confirmed_at: Option<Instant>,
    /// Set once the run is found gone; every later check reports it.
    ended: Option<String>,
}

impl RunPin {
    /// Taken when an operation, stream or exec handle opens on `sandbox`.
    pub fn of(sandbox: &microsandbox::Sandbox) -> Self {
        Self {
            watch: sandbox
                .is_run_pinned()
                .then(|| sandbox.watch_run().ok())
                .flatten(),
            state: Mutex::default(),
        }
    }

    fn state(&self) -> std::sync::MutexGuard<'_, PinState> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// The sticky error, if the run was already found gone. No I/O.
    pub fn ended(&self) -> Option<MicrosandboxError> {
        self.state()
            .ended
            .clone()
            .map(MicrosandboxError::SandboxNotRunning)
    }

    fn end(&self, message: String) -> MicrosandboxError {
        self.state().ended = Some(message.clone());
        MicrosandboxError::SandboxNotRunning(message)
    }

    /// Before handing one stream item to Ruby: `Err(SandboxNotRunning)` if the
    /// opening run is gone. A catalog error leaves the item deliverable (the
    /// run cannot be shown to have ended).
    pub async fn confirm_item(&self) -> MicrosandboxResult<()> {
        let Some(watch) = &self.watch else {
            return Ok(());
        };
        if let Some(error) = self.ended() {
            return Err(error);
        }
        let fresh = self
            .state()
            .confirmed_at
            .is_some_and(|at| at.elapsed() < FRESH);
        if fresh && watch.connection_open() {
            return Ok(());
        }
        match watch.is_running().await {
            Ok(true) => {
                self.state().confirmed_at = Some(Instant::now());
                Ok(())
            }
            Ok(false) => Err(self.end(format!(
                "'{}' stopped while the stream was open",
                watch.name()
            ))),
            Err(_) => Ok(()),
        }
    }

    /// Pass `result` through, except that a connection-loss failure on a pinned
    /// sandbox whose run is gone becomes `SandboxNotRunning`, keeping the
    /// original message.
    pub async fn check<T>(&self, result: MicrosandboxResult<T>) -> MicrosandboxResult<T> {
        let error = match result {
            Ok(value) => return Ok(value),
            Err(error) => error,
        };
        let Some(watch) = &self.watch else {
            return Err(error);
        };
        if !connection_lost(&error) {
            return Err(error);
        }
        if let Some(ended) = self.ended() {
            return Err(ended);
        }
        match watch.is_running().await {
            Ok(false) => Err(self.end(format!(
                "'{}' stopped during the operation: {error}",
                watch.name()
            ))),
            _ => Err(error),
        }
    }

    /// For a stream that ended without its terminal event: `SandboxNotRunning`
    /// when the pinned run is gone, `None` otherwise (the caller keeps its
    /// normal end-of-stream behaviour).
    pub async fn ended_early(&self) -> Option<MicrosandboxError> {
        let watch = self.watch.as_ref()?;
        if let Some(error) = self.ended() {
            return Some(error);
        }
        match watch.is_running().await {
            Ok(false) => Some(self.end(format!(
                "'{}' stopped while the stream was open",
                watch.name()
            ))),
            _ => None,
        }
    }
}

/// Errors that mean "the connection to the guest went away", which a stopped
/// run explains. Everything else is a definite result.
fn connection_lost(error: &MicrosandboxError) -> bool {
    use MicrosandboxError::*;
    match error {
        AgentClient(AgentClientError::UnsupportedOperation { .. }) => false,
        AgentClient(_) | Protocol(_) | Io(_) => true,
        // An exec stream that ended without its exit event: "exec session
        // ended without exit event", or "exec timeout termination failed;
        // process exit is unconfirmed" when its timeout's kill could not be
        // delivered. A confirmed timeout is `ExecTimeout`, never rewritten.
        Runtime(_) => true,
        SandboxFsOps(message) => FS_CONNECTION_LOST.contains(&message.as_str()),
        _ => false,
    }
}
