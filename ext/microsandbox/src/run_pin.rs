//! Error reporting for sandboxes pinned to one run (`Sandbox#pin_run`,
//! `SandboxHandle#connect`).
//!
//! The core never starts or follows a later run for a pinned sandbox: guest
//! operations that *begin* after the run ended fail with `SandboxNotRunning`.
//! An operation already in flight when another process stops the sandbox
//! fails differently: the agent connection drops under it, so a stream's next
//! chunk, an exec handle's `wait`, or a write reports a transport error
//! ("agent client error: client closed", "exec session ended without exit
//! event", ...). For a pinned sandbox those mean the same thing to the caller,
//! so [`RunPin::check`] reports them as `SandboxNotRunning` once the pinned run
//! is confirmed gone. Unpinned sandboxes are untouched.

use std::sync::Mutex;

use microsandbox::{MicrosandboxError, MicrosandboxResult};

/// Captured when a guest operation, stream or exec handle starts. Holds a
/// clone of the sandbox only when it was pinned at that moment. The clone
/// shares the sandbox's run, so a long-lived stream or exec handle drops it
/// ([`release`](Self::release)) as soon as it reaches its end: a leftover
/// handle must not keep an owned run alive after its sandbox is gone.
#[derive(Default)]
pub struct RunPin(Mutex<Option<microsandbox::Sandbox>>);

impl RunPin {
    pub fn of(sandbox: &microsandbox::Sandbox) -> Self {
        Self(Mutex::new(sandbox.is_run_pinned().then(|| sandbox.clone())))
    }

    /// Stop checking; drops the retained clone.
    pub fn release(&self) {
        let retained = self.0.lock().unwrap_or_else(|e| e.into_inner()).take();
        drop(retained);
    }

    fn sandbox(&self) -> Option<microsandbox::Sandbox> {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// Pass `result` through, except that a failure on a pinned sandbox whose
    /// run is no longer running becomes `SandboxNotRunning` (the original
    /// message is kept in it). A failure that already names the sandbox's
    /// state, or a lookup that cannot confirm the run ended, is unchanged.
    pub async fn check<T>(&self, result: MicrosandboxResult<T>) -> MicrosandboxResult<T> {
        use MicrosandboxError::*;
        let error = match result {
            Ok(value) => return Ok(value),
            Err(error @ (SandboxNotRunning(_) | SandboxReplaced { .. } | SandboxNotFound(_))) => {
                return Err(error)
            }
            Err(error) => error,
        };
        let Some(sandbox) = self.sandbox() else {
            return Err(error);
        };
        match sandbox.holds_running_run().await {
            Ok(false) => Err(SandboxNotRunning(format!(
                "'{}' stopped during the operation: {error}",
                sandbox.name()
            ))),
            _ => Err(error),
        }
    }

    /// For a stream that ended without its terminal event: `SandboxNotRunning`
    /// when the pinned run is gone, `None` otherwise (the caller keeps its
    /// normal end-of-stream behaviour).
    pub async fn ended(&self) -> Option<MicrosandboxError> {
        let sandbox = self.sandbox()?;
        match sandbox.holds_running_run().await {
            Ok(false) => Some(MicrosandboxError::SandboxNotRunning(format!(
                "'{}' stopped while the stream was open",
                sandbox.name()
            ))),
            _ => None,
        }
    }
}
