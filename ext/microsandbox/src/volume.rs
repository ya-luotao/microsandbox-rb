//! Named persistent volume management: `Microsandbox::Native::Volume`.
//!
//! Mirrors `sdk/python/src/volume.rs`. Static async CRUD over the volume store;
//! results are returned as plain Ruby Hashes/Arrays.

use std::path::{Component, Path};
use std::sync::Arc;

use magnus::{function, method, prelude::*, Error, RArray, RHash, RModule, RString, Ruby};
use microsandbox::{Context, MicrosandboxError, Volume};

use crate::conv;
use crate::error;
use crate::runtime::{block_on, ruby, ForkGuarded};
use crate::sandbox::{fs_entry_to_hash, fs_metadata_to_hash};

fn handle_to_hash(volume: &Volume) -> RHash {
    let info = volume.observation();
    let hash = ruby().hash_new();
    let _ = hash.aset("name", info.name);
    let _ = hash.aset("kind", info.kind.as_str());
    let _ = hash.aset("default", info.is_default);
    let _ = hash.aset("quota_mib", info.quota_mib);
    let _ = hash.aset("used_bytes", info.used_bytes);
    let _ = hash.aset("capacity_bytes", info.capacity_bytes);
    let _ = hash.aset("disk_format", info.disk_format);
    let _ = hash.aset("disk_fstype", info.disk_fstype);
    let _ = hash.aset(
        "created_at_ms",
        info.created_at.map(|dt| dt.timestamp_millis()),
    );
    let labels = ruby().hash_new();
    for (k, v) in info.labels {
        let _ = labels.aset(k, v);
    }
    let _ = hash.aset("labels", labels);
    hash
}

/// Create a named volume. `opts`: kind ("dir"|"disk"), size_mib, quota_mib, labels.
fn create(name: String, opts: RHash) -> Result<RHash, Error> {
    let mut builder = crate::backend::active_context()?.volumes().builder(&name);
    let kind = conv::opt_string(opts, "kind")?.unwrap_or_else(|| "dir".to_string());
    let size_mib = conv::opt_u32(opts, "size_mib")?;

    match kind.as_str() {
        "dir" => {
            builder = builder.directory();
            if size_mib.is_some() {
                return Err(error::base_error(
                    "size_mib is only supported with kind: \"disk\"",
                ));
            }
        }
        "disk" => {
            builder = builder.disk();
            let size = size_mib
                .ok_or_else(|| error::base_error("size_mib is required with kind: \"disk\""))?;
            builder = builder.size(size);
        }
        other => return Err(error::base_error(format!("unknown volume kind: {other:?}"))),
    }

    if let Some(quota) = conv::opt_u32(opts, "quota_mib")? {
        builder = builder.quota(quota);
    }
    for (k, v) in conv::opt_string_map(opts, "labels")? {
        builder = builder.label(k, v);
    }

    let vol = block_on(builder.create())?.map_err(error::to_ruby)?;
    let hash = ruby().hash_new();
    hash.aset("name", vol.name().to_string())?;
    // `path()` is fallible as of v0.5.8 (returns `Unsupported` for cloud
    // volumes); the volume just created here is local, so this resolves.
    hash.aset(
        "path",
        vol.path().map_err(error::to_ruby)?.display().to_string(),
    )?;
    Ok(hash)
}

fn get(name: String) -> Result<RHash, Error> {
    let volumes = crate::backend::active_context()?.volumes();
    let handle = block_on(volumes.get(&name))?.map_err(error::to_ruby)?;
    Ok(handle_to_hash(&handle))
}

/// The backend's default volume (v0.6.9). Cloud-backend only — the local
/// backend rejects it (Unsupported) to avoid accidental host access.
fn get_default() -> Result<RHash, Error> {
    let volumes = crate::backend::active_context()?.volumes();
    let handle = block_on(volumes.get_default())?.map_err(error::to_ruby)?;
    Ok(handle_to_hash(&handle))
}

fn list() -> Result<RArray, Error> {
    let volumes = crate::backend::active_context()?.volumes();
    let handles = block_on(volumes.list())?.map_err(error::to_ruby)?;
    let arr = ruby().ary_new();
    for h in handles.iter() {
        arr.push(handle_to_hash(h))?;
    }
    Ok(arr)
}

fn remove(name: String) -> Result<(), Error> {
    let volumes = crate::backend::active_context()?.volumes();
    block_on(volumes.remove(&name))?.map_err(error::to_ruby)
}

/// Volume paths are relative to the volume root and never need a `..` segment,
/// so one is refused before the path reaches the core's resolver (which keeps
/// its own containment check). Enforced here rather than only in the Ruby
/// wrapper because `Microsandbox::Native::VolumeFs` is callable directly.
fn contained(path: &str) -> Result<&str, Error> {
    if Path::new(path)
        .components()
        .any(|part| matches!(part, Component::ParentDir))
    {
        return Err(error::to_ruby(MicrosandboxError::SandboxFsOps(
            "path traversal outside volume root (`..` segments are not allowed in volume paths)"
                .into(),
        )));
    }
    Ok(path)
}

/// A host-side filesystem view over a named volume — read/write its contents
/// without a running sandbox. Mirrors the Python `VolumeFs` / Node `VolumeFs`.
/// The core `VolumeFs<'a>` borrows the volume name, so (like the Python binding)
/// each operation rebuilds it from the stored backend + name.
#[magnus::wrap(class = "Microsandbox::Native::VolumeFs", free_immediately, size)]
pub struct VolumeFs {
    /// The backend this view is bound to — a clone of the creating process's
    /// default backend, so it must not cross a fork.
    backend: ForkGuarded<Arc<dyn Context>>,
    name: String,
}

impl VolumeFs {
    /// Resolve the ambient backend once and bind it to `name`. As of v0.6.8
    /// every `VolumeFs` op dispatches through the backend's `VolumeBackend`
    /// trait, which yields precise per-operation `Unsupported` errors on
    /// backends that can't serve it — no local-only downcast needed here.
    fn for_volume(name: String) -> Result<VolumeFs, Error> {
        Ok(VolumeFs {
            backend: ForkGuarded::new("Microsandbox::VolumeFs", crate::backend::active_context()?),
            name,
        })
    }

    fn fs(&self) -> Result<microsandbox::volume::VolumeFs<'_>, Error> {
        let backend = self.backend.get()?.clone();
        Ok(microsandbox::volume::VolumeFs::with_backend(
            backend, &self.name,
        ))
    }

    fn read(&self, path: String) -> Result<RString, Error> {
        let fs = self.fs()?;
        let path = contained(&path)?;
        let bytes = block_on(fs.read(path))?.map_err(error::to_ruby)?;
        Ok(ruby().str_from_slice(bytes.as_ref()))
    }

    fn read_text(&self, path: String) -> Result<String, Error> {
        let fs = self.fs()?;
        let path = contained(&path)?;
        block_on(fs.read_to_string(path))?.map_err(error::to_ruby)
    }

    fn write(&self, path: String, data: RString) -> Result<(), Error> {
        // Copy the bytes out while the GVL is held (GC.compact could move them).
        let bytes = unsafe { data.as_slice() }.to_vec();
        let fs = self.fs()?;
        let path = contained(&path)?;
        block_on(fs.write(path, &bytes))?.map_err(error::to_ruby)
    }

    fn list(&self, path: String) -> Result<RArray, Error> {
        let fs = self.fs()?;
        let path = contained(&path)?;
        let entries = block_on(fs.list(path))?.map_err(error::to_ruby)?;
        let arr = ruby().ary_new();
        for entry in &entries {
            arr.push(fs_entry_to_hash(entry))?;
        }
        Ok(arr)
    }

    fn mkdir(&self, path: String) -> Result<(), Error> {
        let fs = self.fs()?;
        let path = contained(&path)?;
        block_on(fs.mkdir(path))?.map_err(error::to_ruby)
    }

    fn remove_file(&self, path: String) -> Result<(), Error> {
        let fs = self.fs()?;
        let path = contained(&path)?;
        block_on(fs.remove(path))?.map_err(error::to_ruby)
    }

    fn remove_dir(&self, path: String) -> Result<(), Error> {
        let fs = self.fs()?;
        let path = contained(&path)?;
        block_on(fs.remove_dir(path))?.map_err(error::to_ruby)
    }

    fn exists(&self, path: String) -> Result<bool, Error> {
        let fs = self.fs()?;
        let path = contained(&path)?;
        block_on(fs.exists(path))?.map_err(error::to_ruby)
    }

    fn copy(&self, from: String, to: String) -> Result<(), Error> {
        let fs = self.fs()?;
        let from = contained(&from)?;
        let to = contained(&to)?;
        block_on(fs.copy(from, to))?.map_err(error::to_ruby)
    }

    fn rename(&self, from: String, to: String) -> Result<(), Error> {
        let fs = self.fs()?;
        let from = contained(&from)?;
        let to = contained(&to)?;
        block_on(fs.rename(from, to))?.map_err(error::to_ruby)
    }

    fn stat(&self, path: String) -> Result<RHash, Error> {
        let fs = self.fs()?;
        let path = contained(&path)?;
        let meta = block_on(fs.stat(path))?.map_err(error::to_ruby)?;
        Ok(fs_metadata_to_hash(&meta))
    }
}

/// Open a host-side filesystem view over a named volume.
fn fs(name: String) -> Result<VolumeFs, Error> {
    VolumeFs::for_volume(name)
}

pub fn define(ruby: &Ruby, native: &RModule) -> Result<(), Error> {
    let class = native.define_class("Volume", ruby.class_object())?;
    class.define_singleton_method("create", function!(create, 2))?;
    class.define_singleton_method("get", function!(get, 1))?;
    class.define_singleton_method("get_default", function!(get_default, 0))?;
    class.define_singleton_method("list", function!(list, 0))?;
    class.define_singleton_method("remove", function!(remove, 1))?;
    class.define_singleton_method("fs", function!(fs, 1))?;

    let vfs = native.define_class("VolumeFs", ruby.class_object())?;
    // Resolve the wrapper class now, not on first use (see `preload_class`).
    crate::runtime::preload_class::<VolumeFs>(ruby);
    vfs.define_method("read", method!(VolumeFs::read, 1))?;
    vfs.define_method("read_text", method!(VolumeFs::read_text, 1))?;
    vfs.define_method("write", method!(VolumeFs::write, 2))?;
    vfs.define_method("list", method!(VolumeFs::list, 1))?;
    vfs.define_method("mkdir", method!(VolumeFs::mkdir, 1))?;
    vfs.define_method("remove_file", method!(VolumeFs::remove_file, 1))?;
    vfs.define_method("remove_dir", method!(VolumeFs::remove_dir, 1))?;
    vfs.define_method("exists", method!(VolumeFs::exists, 1))?;
    vfs.define_method("copy", method!(VolumeFs::copy, 2))?;
    vfs.define_method("rename", method!(VolumeFs::rename, 2))?;
    vfs.define_method("stat", method!(VolumeFs::stat, 1))?;
    Ok(())
}
