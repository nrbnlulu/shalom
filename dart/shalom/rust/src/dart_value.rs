//! Native cache values use stock persistent handles to Dart scalar chunks.
//! Only compound JSON scalars are retained separately.
use anyhow::{Result, anyhow, bail, ensure};
pub(super) use dart_sys::Dart_Handle as Handle;
use dart_sys::Dart_PersistentHandle;
use serde_json::Value;
use shalom_runtime::cache::CacheValue;
use shalom_runtime::json_value::{JsonOutput, ShalomCacheValue};
use shalom_runtime::read_memo::KeepOutput;
use std::{
    cell::{Cell, RefCell},
    collections::HashMap,
    ffi::CStr,
    rc::Rc,
};

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub(super) struct Callbacks {
    length: extern "C" fn(Handle) -> isize,
    at: extern "C" fn(Handle, isize) -> Handle,
    key: extern "C" fn(*const u8, usize) -> Handle,
    freeze: extern "C" fn(Handle, *mut i8) -> Handle,
    equal: extern "C" fn(Handle, isize, Handle, isize) -> bool,
    literal: extern "C" fn(*const u8, usize) -> Handle,
    list: extern "C" fn(usize) -> Handle,
    set: extern "C" fn(Handle, usize, Handle, isize) -> Handle,
    object: extern "C" fn(Handle) -> Handle,
    prune: extern "C" fn(Handle, u64, u64),
}
fn checked(handle: Handle) -> Result<Handle> {
    unsafe {
        if dart_sys::Dart_IsError_DL.unwrap()(handle) {
            bail!(
                "{}",
                CStr::from_ptr(dart_sys::Dart_GetError_DL.unwrap()(handle)).to_string_lossy()
            );
        }
    }
    Ok(handle)
}
#[derive(Debug, Default)]
pub(super) struct Counts {
    pub live: Cell<usize>,
    pub peak: Cell<usize>,
}
#[derive(Debug)]
pub(super) struct Leaf {
    handle: Dart_PersistentHandle,
    equal: extern "C" fn(Handle, isize, Handle, isize) -> bool,
    literal: extern "C" fn(*const u8, usize) -> Handle,
    counts: Rc<Counts>,
}
impl Leaf {
    fn local(&self) -> Handle {
        unsafe { dart_sys::Dart_HandleFromPersistent_DL.unwrap()(self.handle) }
    }
}
impl Drop for Leaf {
    fn drop(&mut self) {
        unsafe { dart_sys::Dart_DeletePersistentHandle_DL.unwrap()(self.handle) };
        self.counts.live.set(self.counts.live.get() - 1);
    }
}
#[derive(Clone, Debug)]
pub(super) enum Scalar {
    Native(Value),
    Dart(Rc<Leaf>, isize),
}
impl PartialEq for Scalar {
    fn eq(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Native(a), Self::Native(b)) => a == b,
            (Self::Dart(a, i), Self::Dart(b, j)) => {
                (Rc::ptr_eq(a, b) && i == j) || (a.equal)(a.local(), *i, b.local(), *j)
            }
            _ => false,
        }
    }
}
impl ShalomCacheValue for Scalar {
    type Input<'a> = Cursor<'a>;
    type Output<'a> = &'a Scope<'a>;
    fn from_json(v: Value) -> Self {
        Self::Native(v)
    }
    fn is_null(&self) -> bool {
        matches!(self, Self::Native(Value::Null))
    }
    fn string(&self) -> Option<String> {
        match self {
            Self::Native(Value::String(s)) => Some(s.clone()),
            _ => None,
        }
    }
    fn equals_json(&self, value: &Value) -> bool {
        match self {
            Self::Native(native) => native == value,
            Self::Dart(leaf, slot) => serde_json::to_vec(value)
                .ok()
                .and_then(|json| checked((leaf.literal)(json.as_ptr(), json.len())).ok())
                .is_some_and(|other| (leaf.equal)(leaf.local(), *slot, other, -1)),
        }
    }
}
pub(super) struct Scope<'a> {
    api: &'a Callbacks,
    counts: &'a Rc<Counts>,
    keys: RefCell<HashMap<String, Handle>>,
}
impl<'a> Scope<'a> {
    pub fn new(api: &'a Callbacks, counts: &'a Rc<Counts>) -> Self {
        Self {
            api,
            counts,
            keys: Default::default(),
        }
    }
    fn key(&self, name: &str) -> Result<Handle> {
        if let Some(h) = self.keys.borrow().get(name) {
            return Ok(*h);
        }
        let h = checked((self.api.key)(name.as_ptr(), name.len()))?;
        self.keys.borrow_mut().insert(name.to_owned(), h);
        Ok(h)
    }
    fn retain(&self, value: Handle) -> Result<Rc<Leaf>> {
        let handle = unsafe { dart_sys::Dart_NewPersistentHandle_DL.unwrap()(value) };
        ensure!(!handle.is_null(), "Failed to retain Dart value");
        let counts = self.counts.clone();
        let live = counts.live.get() + 1;
        counts.live.set(live);
        counts.peak.set(live.max(counts.peak.get()));
        Ok(Rc::new(Leaf {
            handle,
            equal: self.api.equal,
            literal: self.api.literal,
            counts,
        }))
    }
    pub fn resolve_output(&self, value: OutputValue) -> Result<Handle> {
        if value.slot < 0 {
            Ok(value.handle)
        } else {
            checked((self.api.at)(value.handle, value.slot))
        }
    }
    pub fn inspect(&self, v: &CacheValue<Scalar>) -> Result<OutputValue> {
        match v {
            CacheValue::Scalar(s) => self.scalar(s),
            CacheValue::Ref(k) => {
                self.object(vec![("__ref".into(), OutputValue::handle(self.key(k)?))])
            }
            CacheValue::List(a) => {
                self.list(a.iter().map(|v| self.inspect(v)).collect::<Result<_>>()?)
            }
            CacheValue::Object(m) => self.object(
                m.iter()
                    .map(|(k, v)| Ok((k.clone(), self.inspect(v)?)))
                    .collect::<Result<_>>()?,
            ),
        }
    }
}
mod packed_input;
pub(super) use packed_input::{Cursor, PackedInput};

pub(super) struct OutputValue {
    handle: Handle,
    slot: isize,
}
impl OutputValue {
    fn handle(handle: Handle) -> Self {
        Self { handle, slot: -1 }
    }
}
impl JsonOutput<Scalar> for &Scope<'_> {
    type Value = OutputValue;
    fn scalar(&self, s: &Scalar) -> Result<OutputValue> {
        match s {
            Scalar::Dart(leaf, slot) => Ok(OutputValue {
                handle: leaf.local(),
                slot: *slot,
            }),
            Scalar::Native(v) => self.json(v.clone()),
        }
    }
    fn json(&self, v: Value) -> Result<OutputValue> {
        if let Value::String(s) = &v {
            return self.key(s).map(OutputValue::handle);
        } // Intern generated type names for this projection.
        let bytes = serde_json::to_vec(&v)?;
        checked((self.api.literal)(bytes.as_ptr(), bytes.len())).map(OutputValue::handle)
    }
    fn list(&self, items: Vec<OutputValue>) -> Result<OutputValue> {
        let list = checked((self.api.list)(items.len()))?;
        for (i, v) in items.into_iter().enumerate() {
            checked((self.api.set)(list, i, v.handle, v.slot))?;
        }
        Ok(OutputValue::handle(list))
    }
    fn object(&self, fields: Vec<(String, OutputValue)>) -> Result<OutputValue> {
        let n = fields
            .len()
            .checked_mul(2)
            .ok_or_else(|| anyhow!("Object too large"))?;
        let entries = checked((self.api.list)(n))?;
        for (i, (k, v)) in fields.into_iter().enumerate() {
            let key = self.key(&k)?;
            checked((self.api.set)(entries, 2 * i, key, -1))?;
            checked((self.api.set)(entries, 2 * i + 1, v.handle, v.slot))?;
        }
        checked((self.api.object)(entries)).map(OutputValue::handle)
    }
}
impl KeepOutput<Scalar> for &Scope<'_> {
    type Kept = Rc<Leaf>;
    fn keep(&self, value: OutputValue) -> Result<(OutputValue, Option<Rc<Leaf>>)> {
        let handle = self.resolve_output(value)?;
        let mut ok = 0;
        let frozen = checked((self.api.freeze)(handle, &mut ok))?;
        // Leave a value that cannot be frozen to fail with the whole result.
        if ok == 0 {
            return Ok((OutputValue::handle(handle), None));
        }
        Ok((OutputValue::handle(frozen), Some(self.retain(frozen)?)))
    }
    fn restore(&self, kept: &Rc<Leaf>) -> Result<OutputValue> {
        Ok(OutputValue::handle(kept.local()))
    }
}
