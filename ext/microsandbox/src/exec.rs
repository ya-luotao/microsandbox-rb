//! Streaming command execution: `Microsandbox::Native::ExecHandle` and
//! `Microsandbox::Native::ExecSink`.
//!
//! Mirrors `sdk/python/src/exec.rs`. The core `ExecHandle` is `&mut`-driven and
//! lives behind an `Arc<tokio::Mutex<…>>`; each call locks it inside `block_on`.
//! Signal/kill go through a cloned `ExecControl` so they never contend with an
//! in-flight `recv`. Stdin (when piped) is exposed as a separate `ExecSink`.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;

use magnus::{method, prelude::*, Error, RHash, RModule, RString, Ruby};
use tokio::sync::Mutex;

use crate::error;
use crate::run_pin::RunPin;
use crate::runtime::{block_on, ruby, ForkGuarded};

#[magnus::wrap(class = "Microsandbox::Native::ExecHandle", free_immediately, size)]
pub struct ExecHandle {
    inner: ForkGuarded<ExecParts>,
    /// Plain data, readable in any process.
    id: String,
}

/// Everything of an exec session that is bound to the creating process.
struct ExecParts {
    handle: Arc<Mutex<microsandbox::ExecHandle>>,
    lifetime: Arc<ExecLifetime>,
    stdin: std::sync::Mutex<Option<Arc<microsandbox::sandbox::exec::ExecSink>>>,
}

struct ExecLifetime {
    control: microsandbox::ExecControl,
    terminal: AtomicBool,
    /// The opening sandbox's run, if it was pinned (see `run_pin.rs`).
    /// Shared by the reader and the stdin sink.
    pin: RunPin,
}

impl ExecLifetime {
    fn record_completion<T>(&self, result: &Result<T, microsandbox::MicrosandboxError>) {
        use microsandbox::MicrosandboxError::{ExecFailed, ExecTimeout};
        if matches!(result, Ok(_) | Err(ExecFailed(_) | ExecTimeout(_))) {
            self.terminal.store(true, Ordering::Relaxed);
        }
    }
}

impl Drop for ExecLifetime {
    fn drop(&mut self) {
        if self.terminal.load(Ordering::Relaxed) {
            return;
        }
        // In v0.8 the VM retains the connection independently of this
        // session. Terminate only when both the reader and any extracted
        // stdin sink are gone. Both owners carry a ForkGuarded value.
        let control = self.control.clone();
        crate::runtime::runtime().spawn(async move {
            let _ = tokio::time::timeout(Duration::from_secs(5), control.kill()).await;
        });
    }
}

impl ExecHandle {
    /// Wrap a freshly-opened core handle, lifting out its id and stdin sink.
    /// `pin` is the opening sandbox's (see `run_pin.rs`).
    pub fn from_core(mut handle: microsandbox::ExecHandle, pin: RunPin) -> Self {
        let id = handle.id();
        let control = handle.control();
        let stdin = handle.take_stdin().map(Arc::new);
        Self {
            inner: ForkGuarded::new(
                "Microsandbox::ExecHandle",
                ExecParts {
                    handle: Arc::new(Mutex::new(handle)),
                    lifetime: Arc::new(ExecLifetime {
                        control,
                        terminal: AtomicBool::new(false),
                        pin,
                    }),
                    stdin: std::sync::Mutex::new(stdin),
                },
            ),
            id,
        }
    }

    fn id(&self) -> String {
        self.id.clone()
    }

    /// Next event as a Hash, or nil when the stream ends. On a pinned
    /// sandbox, output events are handed over only while the run is confirmed
    /// running (including events queued before it ended), and a stream that
    /// ends without an exit event because the run ended raises
    /// `SandboxNotRunningError` instead of ending quietly. Exit and spawn
    /// failure events are definite results and are always delivered.
    fn recv(&self) -> Result<Option<RHash>, Error> {
        let parts = self.inner.get()?;
        let event = block_on(async {
            let lifetime = &parts.lifetime;
            if let Some(error) = lifetime.pin.ended() {
                return Err(error);
            }
            let event = parts.handle.lock().await.recv().await;
            match &event {
                Some(
                    microsandbox::ExecEvent::Exited { .. } | microsandbox::ExecEvent::Failed(_),
                ) => {
                    lifetime.terminal.store(true, Ordering::Relaxed);
                }
                Some(_) => lifetime.pin.confirm_item().await?,
                None if lifetime.terminal.load(Ordering::Relaxed) => {}
                None => {
                    if let Some(error) = lifetime.pin.ended_early().await {
                        return Err(error);
                    }
                }
            }
            Ok(event)
        })?
        .map_err(error::to_ruby)?;
        Ok(event.map(exec_event_to_hash))
    }

    /// Block until exit; returns {exit_code, success}.
    fn wait(&self) -> Result<RHash, Error> {
        let parts = self.inner.get()?;
        let status = block_on(async {
            let result = parts.handle.lock().await.wait().await;
            let result = parts.lifetime.pin.check(result).await;
            parts.lifetime.record_completion(&result);
            result
        })?
        .map_err(error::to_ruby)?;
        let hash = ruby().hash_new();
        hash.aset("exit_code", status.code)?;
        hash.aset("success", status.success)?;
        Ok(hash)
    }

    /// Drain the stream and return a collected exec-output Hash.
    fn collect(&self) -> Result<RHash, Error> {
        let parts = self.inner.get()?;
        let output = block_on(async {
            let result = parts.handle.lock().await.collect().await;
            let result = parts.lifetime.pin.check(result).await;
            parts.lifetime.record_completion(&result);
            result
        })?
        .map_err(error::to_ruby)?;
        crate::sandbox::exec_output_to_hash(output)
    }

    fn signal(&self, sig: i32) -> Result<(), Error> {
        let lifetime = &self.inner.get()?.lifetime;
        block_on(async { lifetime.pin.check(lifetime.control.signal(sig).await).await })?
            .map_err(error::to_ruby)
    }

    fn kill(&self) -> Result<(), Error> {
        let lifetime = &self.inner.get()?.lifetime;
        block_on(async { lifetime.pin.check(lifetime.control.kill().await).await })?
            .map_err(error::to_ruby)
    }

    fn resize(&self, rows: u16, cols: u16) -> Result<(), Error> {
        let lifetime = &self.inner.get()?.lifetime;
        block_on(async {
            lifetime
                .pin
                .check(lifetime.control.resize(rows, cols).await)
                .await
        })?
        .map_err(error::to_ruby)
    }

    /// The stdin sink (only the first call returns it; nil afterwards or if
    /// stdin was not piped).
    fn take_stdin(&self) -> Result<Option<ExecSink>, Error> {
        let parts = self.inner.get()?;
        let mut guard = parts.stdin.lock().expect("exec stdin mutex poisoned");
        Ok(guard.take().map(|sink| ExecSink {
            inner: ForkGuarded::new(
                "Microsandbox::ExecStdin",
                ExecSinkParts {
                    sink,
                    lifetime: Arc::clone(&parts.lifetime),
                },
            ),
        }))
    }
}

#[magnus::wrap(class = "Microsandbox::Native::ExecSink", free_immediately, size)]
pub struct ExecSink {
    inner: ForkGuarded<ExecSinkParts>,
}

struct ExecSinkParts {
    sink: Arc<microsandbox::sandbox::exec::ExecSink>,
    lifetime: Arc<ExecLifetime>,
}

impl ExecSink {
    fn write(&self, data: RString) -> Result<(), Error> {
        // Copy out while holding the GVL (see sandbox::fs_write for the rationale).
        let bytes = unsafe { data.as_slice() }.to_vec();
        let parts = self.inner.get()?;
        block_on(async {
            parts
                .lifetime
                .pin
                .check(parts.sink.write(&bytes).await)
                .await
        })?
        .map_err(error::to_ruby)
    }

    fn close(&self) -> Result<(), Error> {
        let parts = self.inner.get()?;
        block_on(async { parts.lifetime.pin.check(parts.sink.close().await).await })?
            .map_err(error::to_ruby)
    }
}

/// Convert a core `ExecEvent` into a Ruby Hash. `data` is binary (ASCII-8BIT).
fn exec_event_to_hash(event: microsandbox::ExecEvent) -> RHash {
    use microsandbox::ExecEvent::*;
    let r = ruby();
    let hash = r.hash_new();
    match event {
        Started { pid } => {
            let _ = hash.aset("type", "started");
            let _ = hash.aset("pid", pid);
        }
        Stdout(data) => {
            let _ = hash.aset("type", "stdout");
            let _ = hash.aset("data", r.str_from_slice(data.as_ref()));
        }
        Stderr(data) => {
            let _ = hash.aset("type", "stderr");
            let _ = hash.aset("data", r.str_from_slice(data.as_ref()));
        }
        Exited { code } => {
            let _ = hash.aset("type", "exited");
            let _ = hash.aset("code", code);
        }
        Failed(payload) => {
            let _ = hash.aset("type", "failed");
            let _ = hash.aset("data", r.str_from_slice(payload.message.as_bytes()));
            let _ = hash.aset("code", payload.errno);
        }
        StdinError(payload) => {
            let _ = hash.aset("type", "stdin_error");
            let _ = hash.aset("data", r.str_from_slice(payload.message.as_bytes()));
            let _ = hash.aset("code", payload.errno);
        }
    }
    hash
}

pub fn define(ruby: &Ruby, native: &RModule) -> Result<(), Error> {
    let handle = native.define_class("ExecHandle", ruby.class_object())?;
    // Resolve the wrapper class now, not on first use (see `preload_class`).
    crate::runtime::preload_class::<ExecHandle>(ruby);
    handle.define_method("id", method!(ExecHandle::id, 0))?;
    handle.define_method("recv", method!(ExecHandle::recv, 0))?;
    handle.define_method("wait", method!(ExecHandle::wait, 0))?;
    handle.define_method("collect", method!(ExecHandle::collect, 0))?;
    handle.define_method("signal", method!(ExecHandle::signal, 1))?;
    handle.define_method("kill", method!(ExecHandle::kill, 0))?;
    handle.define_method("resize", method!(ExecHandle::resize, 2))?;
    handle.define_method("take_stdin", method!(ExecHandle::take_stdin, 0))?;

    let sink = native.define_class("ExecSink", ruby.class_object())?;
    // Resolve the wrapper class now, not on first use (see `preload_class`).
    crate::runtime::preload_class::<ExecSink>(ruby);
    sink.define_method("write", method!(ExecSink::write, 1))?;
    sink.define_method("close", method!(ExecSink::close, 0))?;

    Ok(())
}
