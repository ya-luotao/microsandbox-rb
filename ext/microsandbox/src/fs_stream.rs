//! Streaming guest-filesystem I/O: `Microsandbox::Native::FsReadStream` and
//! `Microsandbox::Native::FsWriteSink`.
//!
//! Wraps the core `SandboxFs::read_stream`/`write_stream` handles so large files
//! can be moved without buffering the whole thing in memory. The core
//! `FsReadStream::recv` needs `&mut self` and `FsWriteSink::close` consumes
//! `self`, so each is held behind a `tokio::Mutex` (the sink as an `Option`, so
//! `close` can take it and be idempotent). Each call drives the future to
//! completion with the GVL released; the Ruby layer wraps these as an
//! `Enumerable` reader and a writer with a block form.

use std::sync::Arc;

use magnus::{method, prelude::*, Error, RModule, RString, Ruby};
use microsandbox::sandbox::{FsReadStream, FsWriteSink};
use tokio::sync::Mutex;

use crate::error;
use crate::run_pin::RunPin;
use crate::runtime::{block_on, ruby, ForkGuarded};

#[magnus::wrap(class = "Microsandbox::Native::FsReadStream", free_immediately, size)]
pub struct FsReadStreamHandle {
    inner: ForkGuarded<ReadParts>,
}

struct ReadParts {
    stream: Arc<Mutex<FsReadStream>>,
    /// Released at end of stream or on the first error (see `run_pin.rs`).
    pin: Arc<RunPin>,
}

impl FsReadStreamHandle {
    pub fn new(stream: FsReadStream, pin: RunPin) -> Self {
        Self {
            inner: ForkGuarded::new(
                "Microsandbox::FsReadStream",
                ReadParts {
                    stream: Arc::new(Mutex::new(stream)),
                    pin: Arc::new(pin),
                },
            ),
        }
    }

    /// Next chunk of bytes (ASCII-8BIT), or nil at end of stream.
    fn recv(&self) -> Result<Option<RString>, Error> {
        let parts = self.inner.get()?;
        let stream = Arc::clone(&parts.stream);
        let pin = Arc::clone(&parts.pin);
        let chunk = block_on(async move {
            let result = stream.lock().await.recv().await;
            let result = pin.check(result).await;
            if !matches!(result, Ok(Some(_))) {
                pin.release();
            }
            result
        })?
        .map_err(error::to_ruby)?;
        Ok(chunk.map(|bytes| ruby().str_from_slice(bytes.as_ref())))
    }
}

#[magnus::wrap(class = "Microsandbox::Native::FsWriteSink", free_immediately, size)]
pub struct FsWriteSinkHandle {
    inner: ForkGuarded<WriteParts>,
}

struct WriteParts {
    sink: Arc<Mutex<Option<FsWriteSink>>>,
    /// Released on close or on the first error (see `run_pin.rs`).
    pin: Arc<RunPin>,
}

impl FsWriteSinkHandle {
    pub fn new(sink: FsWriteSink, pin: RunPin) -> Self {
        Self {
            inner: ForkGuarded::new(
                "Microsandbox::FsWriteSink",
                WriteParts {
                    sink: Arc::new(Mutex::new(Some(sink))),
                    pin: Arc::new(pin),
                },
            ),
        }
    }

    /// Write a chunk of bytes. Errors if the sink is already closed.
    fn write(&self, data: RString) -> Result<(), Error> {
        // Copy out while the GVL is held (GC.compact could move the buffer).
        let bytes = unsafe { data.as_slice() }.to_vec();
        let parts = self.inner.get()?;
        let sink = Arc::clone(&parts.sink);
        let pin = Arc::clone(&parts.pin);
        let result = block_on(async move {
            let guard = sink.lock().await;
            let result = match guard.as_ref() {
                Some(sink) => sink.write(&bytes).await,
                None => return None,
            };
            let result = pin.check(result).await;
            if result.is_err() {
                pin.release();
            }
            Some(result)
        })?;
        match result {
            Some(r) => r.map_err(error::to_ruby),
            None => Err(error::base_error("write to a closed FsWriteSink")),
        }
    }

    /// Flush and close the sink. Idempotent.
    fn close(&self) -> Result<(), Error> {
        let parts = self.inner.get()?;
        let sink = Arc::clone(&parts.sink);
        let pin = Arc::clone(&parts.pin);
        // Take AND close in ONE `block_on`. `block_on` returns `Err` when an
        // interrupt is delivered before it starts; as two calls, an interrupt
        // between them would drop the sink the first one took without ever
        // sending its EOF (the guest file is left unfinished, and the handle
        // can no longer close it).
        block_on(async move {
            let taken = sink.lock().await.take();
            let result = match taken {
                Some(sink) => pin.check(sink.close().await).await,
                None => Ok(()),
            };
            pin.release();
            result
        })?
        .map_err(error::to_ruby)
    }
}

pub fn define(ruby: &Ruby, native: &RModule) -> Result<(), Error> {
    let rs = native.define_class("FsReadStream", ruby.class_object())?;
    // Resolve the wrapper class now, not on first use (see `preload_class`).
    crate::runtime::preload_class::<FsReadStreamHandle>(ruby);
    rs.define_method("recv", method!(FsReadStreamHandle::recv, 0))?;

    let ws = native.define_class("FsWriteSink", ruby.class_object())?;
    // Resolve the wrapper class now, not on first use (see `preload_class`).
    crate::runtime::preload_class::<FsWriteSinkHandle>(ruby);
    ws.define_method("write", method!(FsWriteSinkHandle::write, 1))?;
    ws.define_method("close", method!(FsWriteSinkHandle::close, 0))?;
    Ok(())
}
