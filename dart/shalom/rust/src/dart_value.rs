//! Synchronous callbacks on the isolate that owns the cache. Local handles and
//! cached field names live only for one non-leaf FFI call. Stored leaves own a
//! stock persistent handle; none of the JSON accessors require VM exports.
use anyhow::{Result, anyhow, bail, ensure};
pub(super) use dart_sys::Dart_Handle as Handle;
use dart_sys::Dart_PersistentHandle;
use serde_json::Value;
use shalom_runtime::cache::CacheValue;
use shalom_runtime::json_value::{JsonInput, JsonOutput, ShalomCacheValue};
use std::{
    cell::{Cell, RefCell},
    collections::HashMap,
    ffi::CStr,
    rc::Rc,
};

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub(super) struct Callbacks {
    kind: extern "C" fn(Handle) -> i32,
    field: extern "C" fn(Handle, Handle, *mut i8) -> Handle,
    length: extern "C" fn(Handle) -> isize,
    at: extern "C" fn(Handle, isize) -> Handle,
    key: extern "C" fn(*const u8, usize) -> Handle,
    metadata:
        extern "C" fn(Handle, *mut Vec<u8>, extern "C" fn(*mut Vec<u8>, usize) -> *mut u8) -> i32,
    freeze: extern "C" fn(Handle, *mut i8) -> Handle,
    equal: extern "C" fn(Handle, Handle) -> bool,
    literal: extern "C" fn(*const u8, usize) -> Handle,
    list: extern "C" fn(usize) -> Handle,
    set: extern "C" fn(Handle, usize, Handle) -> Handle,
    object: extern "C" fn(Handle) -> Handle,
    freeze_compare: extern "C" fn(Handle, Handle, Handle, *mut i8) -> Handle,
    finish_comparisons: extern "C" fn(Handle, *mut u8, usize) -> i32,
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
    equal: extern "C" fn(Handle, Handle) -> bool,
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
    Dart(Rc<Leaf>),
}
impl PartialEq for Scalar {
    fn eq(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Native(a), Self::Native(b)) => a == b,
            (Self::Dart(a), Self::Dart(b)) => Rc::ptr_eq(a, b) || (a.equal)(a.local(), b.local()),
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
    pub fn input(&self, node: Handle) -> Cursor<'_> {
        Cursor {
            scope: self,
            node,
            typename: false,
            comparisons: None,
        }
    }
    pub fn inspect(&self, v: &CacheValue<Scalar>) -> Result<Handle> {
        match v {
            CacheValue::Scalar(s) => self.scalar(s),
            CacheValue::Ref(k) => self.object(vec![("__ref".into(), self.key(k)?)]),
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
#[derive(Copy, Clone)]
pub(super) struct Cursor<'a> {
    scope: &'a Scope<'a>,
    node: Handle,
    typename: bool,
    comparisons: Option<Handle>,
}
impl Cursor<'_> {
    pub fn with_comparisons(mut self, comparisons: Option<Handle>) -> Self {
        self.comparisons = comparisons;
        self
    }

    fn kind(self) -> i32 {
        (self.scope.api.kind)(self.node)
    }
    fn metadata(self) -> Result<String> {
        extern "C" fn resize(buf: *mut Vec<u8>, n: usize) -> *mut u8 {
            let buf = unsafe { &mut *buf };
            buf.resize(n, 0);
            buf.as_mut_ptr()
        }
        let mut bytes = Vec::new();
        ensure!(
            (self.scope.api.metadata)(self.node, &mut bytes, resize) == 0,
            "Invalid entity metadata"
        );
        Ok(String::from_utf8(bytes)?)
    }
}
impl JsonInput for Cursor<'_> {
    type Scalar = Scalar;
    fn is_null(self) -> bool {
        self.kind() == 0
    }
    fn is_object(self) -> bool {
        self.kind() == 1
    }
    fn field(self, name: &str) -> Result<Option<Self>> {
        let mut status = -1;
        let node = checked((self.scope.api.field)(
            self.node,
            self.scope.key(name)?,
            &mut status,
        ))?;
        match status {
            0 => Ok(Some(Self {
                node,
                typename: name == "__typename",
                ..self
            })),
            1 => Ok(None),
            2 => bail!("expected concrete data, found observed fragment ref"),
            _ => bail!("Invalid object field"),
        }
    }
    fn list_len(self) -> Result<Option<usize>> {
        if self.kind() != 2 {
            return Ok(None);
        }
        Ok(Some((self.scope.api.length)(self.node).try_into()?))
    }
    fn item(self, i: usize) -> Result<Self> {
        let node = checked((self.scope.api.at)(self.node, i.try_into()?))?;
        Ok(Self {
            node,
            typename: false,
            ..self
        })
    }
    fn string(self) -> Result<Option<String>> {
        (self.kind() == 3).then(|| self.metadata()).transpose()
    }
    fn id(self) -> Result<Option<String>> {
        match self.kind() {
            3 | 4 => Ok(Some(self.metadata()?)),
            5 => Ok(Some(
                serde_json::from_str::<serde_json::Number>(&self.metadata()?)?.to_string(),
            )),
            _ => Ok(None),
        }
    }
    fn scalar(self) -> Result<Scalar> {
        Ok(self.scalar_for_comparison(None)?.0)
    }
    fn scalar_for_comparison(self, previous: Option<&Scalar>) -> Result<(Scalar, bool)> {
        if self.typename
            && let Some(s) = self.string()?
        {
            return Ok((Scalar::Native(Value::String(s)), false));
        }
        let mut ok = 0;
        let value = checked(match (self.comparisons, previous) {
            (Some(batch), Some(Scalar::Dart(old))) => {
                (self.scope.api.freeze_compare)(self.node, old.local(), batch, &mut ok)
            }
            _ => (self.scope.api.freeze)(self.node, &mut ok),
        })?;
        ensure!(ok == 1 || ok == 2, "Not a JSON value");
        if unsafe { dart_sys::Dart_IsNull_DL.unwrap()(value) } {
            return Ok((Scalar::Native(Value::Null), false));
        }
        let handle = unsafe { dart_sys::Dart_NewPersistentHandle_DL.unwrap()(value) };
        ensure!(!handle.is_null(), "Failed to retain Dart value");
        let counts = self.scope.counts.clone();
        let live = counts.live.get() + 1;
        counts.live.set(live);
        counts.peak.set(live.max(counts.peak.get()));
        Ok((
            Scalar::Dart(Rc::new(Leaf {
                handle,
                equal: self.scope.api.equal,
                counts,
            })),
            ok == 2,
        ))
    }
    fn finish_comparisons(self, changes: &mut [u8]) -> Result<()> {
        let batch = self
            .comparisons
            .ok_or_else(|| anyhow!("Missing comparison batch"))?;
        ensure!(
            (self.scope.api.finish_comparisons)(batch, changes.as_mut_ptr(), changes.len()) == 0,
            "Could not resolve cache comparisons"
        );
        Ok(())
    }
}
impl JsonOutput<Scalar> for &Scope<'_> {
    type Value = Handle;
    fn scalar(&self, s: &Scalar) -> Result<Handle> {
        match s {
            Scalar::Dart(leaf) => Ok(leaf.local()),
            Scalar::Native(v) => self.json(v.clone()),
        }
    }
    fn json(&self, v: Value) -> Result<Handle> {
        if let Value::String(s) = &v {
            return self.key(s);
        } // Intern generated type names for this projection.
        let bytes = serde_json::to_vec(&v)?;
        checked((self.api.literal)(bytes.as_ptr(), bytes.len()))
    }
    fn list(&self, items: Vec<Handle>) -> Result<Handle> {
        let list = checked((self.api.list)(items.len()))?;
        for (i, v) in items.into_iter().enumerate() {
            checked((self.api.set)(list, i, v))?;
        }
        Ok(list)
    }
    fn object(&self, fields: Vec<(String, Handle)>) -> Result<Handle> {
        let n = fields
            .len()
            .checked_mul(2)
            .ok_or_else(|| anyhow!("Object too large"))?;
        let entries = checked((self.api.list)(n))?;
        for (i, (k, v)) in fields.into_iter().enumerate() {
            let key = self.key(&k)?;
            checked((self.api.set)(entries, 2 * i, key))?;
            checked((self.api.set)(entries, 2 * i + 1, v))?;
        }
        checked((self.api.object)(entries))
    }
}
