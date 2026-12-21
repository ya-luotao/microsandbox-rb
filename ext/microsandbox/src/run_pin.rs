//! Strict streams and errors for sandboxes pinned to one run
//! (`Sandbox#pin_run`, `SandboxHandle#connect`).
//!
//! The core never starts or follows a later run for a pinned sandbox: guest
//! operations that *begin* after the run ended fail with `SandboxNotRunning`.
//! Work already open when another process drains or stops the sandbox needs
//! more, and this module supplies it for pinned sandboxes:
//!
//! - **Every item is confirmed.** Chunks and events the guest sent before a
//!   drain or stop stay queued in the agent client (its per-stream queues are
//!   bounded, so its reader may not even have seen the connection close).
//!   Each stream item is handed to Ruby only after the opening run is
//!   confirmed running ([`RunPin::confirm`]: two indexed catalog reads and a
//!   process probe, no time-based reuse). A failed confirmation is an error,
//!   never a pass.
//! - **Every send is confirmed.** Writes, stdin, close and exec control
//!   (`signal`, `kill`, `resize`) confirm the run before sending.
//! - **Connection-loss errors.** An operation in flight fails with whatever the
//!   dropped connection reports ("agent client error: client closed", "exec
//!   session ended without exit event", a filesystem stream closed early).
//!   Those become `SandboxNotRunning` when the run is confirmed gone. Definite
//!   results (an exec timeout, a spawn failure, a guest-reported filesystem
//!   error, an exit status) are never rewritten.
//!
//! Once a handle finds its run gone it reports the same `SandboxNotRunning`
//! for every later call (sticky). The run is identified by the core's
//! `RunWatch`, taken *before* the operation opens and handed to the handle it
//! returns, so a concurrent `close` of the sandbox object cannot strip a handle
//! of its checks. The watch holds neither the agent connection nor the run.

use std::sync::Mutex;

use microsandbox::sandbox::RunWatch;
use microsandbox::{AgentClientError, MicrosandboxError, MicrosandboxResult};

/// Filesystem errors the core raises when the agent connection went away under
/// an operation (as opposed to a guest-reported failure, which is definite).
const FS_CONNECTION_LOST: &[&str] = &[
    "channel closed before response",
    "filesystem read stream closed before terminal response",
    "filesystem stream client closed",
    "filesystem stream closed before bulk acceptance",
    "filesystem write stream failed or closed",
];

#[derive(Default)]
pub struct RunPin {
    /// `None` for an unpinned sandbox: every method is then a pass-through.
    watch: Option<RunWatch>,
    /// Set once the run is found gone; every later check reports it.
    ended: Mutex<Option<String>>,
}

impl RunPin {
    /// Taken before an operation, stream or exec handle opens on `sandbox`.
    /// A pinned sandbox that holds no run (closed) gets no watch; its
    /// operation then fails in the core with `SandboxNotRunning`. Any other
    /// failure to watch a pinned run is the caller's error: a pinned sandbox
    /// never goes on unchecked.
    pub fn of(sandbox: &microsandbox::Sandbox) -> MicrosandboxResult<Self> {
        let watch = if sandbox.is_run_pinned() {
            match sandbox.watch_run() {
                Ok(watch) => Some(watch),
                Err(MicrosandboxError::SandboxNotRunning(_)) => None,
                Err(error) => return Err(error),
            }
        } else {
            None
        };
        Ok(Self {
            watch,
            ended: Mutex::default(),
        })
    }

    /// The sticky error, if the run was already found gone. No I/O.
    pub fn ended(&self) -> Option<MicrosandboxError> {
        self.ended
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
            .map(MicrosandboxError::SandboxNotRunning)
    }

    fn end(&self, message: String) -> MicrosandboxError {
        *self.ended.lock().unwrap_or_else(|e| e.into_inner()) = Some(message.clone());
        MicrosandboxError::SandboxNotRunning(message)
    }

    /// Before handing out one stream item, or before sending on a stream or
    /// exec handle: `Err(SandboxNotRunning)` once the opening run is gone, and
    /// the catalog's own error if it cannot be read.
    pub async fn confirm(&self) -> MicrosandboxResult<()> {
        let Some(watch) = &self.watch else {
            return Ok(());
        };
        if let Some(error) = self.ended() {
            return Err(error);
        }
        if watch.is_running().await? {
            Ok(())
        } else {
            Err(self.end(format!("'{}' is no longer running", watch.name())))
        }
    }

    /// Send on a stream or exec handle: confirm the run first, then run
    /// `operation` (futures do nothing until awaited) and map its result with
    /// [`check`](Self::check).
    pub async fn send<T>(
        &self,
        operation: impl std::future::Future<Output = MicrosandboxResult<T>>,
    ) -> MicrosandboxResult<T> {
        self.confirm().await?;
        self.check(operation.await).await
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
    pub async fn ended_early(&self) -> MicrosandboxResult<Option<MicrosandboxError>> {
        let Some(watch) = &self.watch else {
            return Ok(None);
        };
        if let Some(error) = self.ended() {
            return Ok(Some(error));
        }
        Ok((!watch.is_running().await?).then(|| {
            self.end(format!(
                "'{}' stopped while the stream was open",
                watch.name()
            ))
        }))
    }
}

/// Errors that mean "the connection to the guest went away", which an ended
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
