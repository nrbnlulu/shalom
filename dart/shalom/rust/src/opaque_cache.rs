//! Isolate-owned cache. Only JSON structure, entity metadata, and scalar slots
//! cross as bytes. FRB keeps each chunk of immutable Dart scalars alive.
use crate::{
    api::runtime::RuntimeHandle,
    frb_generated::{MoiArc, MoiArcValue, RustOpaqueMoi},
};
use anyhow::{Result, anyhow, bail};
use flutter_rust_bridge::{
    DartOpaque,
    for_generated::{Lockable, RustAutoOpaqueInner},
};
use serde::Deserialize;
use serde_json::{Map, Value, json};
use shalom_runtime::{
    ShalomRuntime,
    cache::{CacheValue, NormalizedCache},
    gc::{SubscriptionTracker, collect_garbage},
    json_value::{CacheScalar, JsonInput, JsonOutput},
    selection::SelectionPlans,
};
use std::{
    cell::Cell,
    collections::{HashMap, HashSet},
    ffi::c_void,
    panic::{AssertUnwindSafe, catch_unwind},
    rc::Rc,
    slice,
    time::Duration,
};
flutter_rust_bridge::frb_generated_rust_opaque_dart2rust!();

type Equal = extern "C" fn(i64, u32, i64, u32) -> bool;
type Reply = extern "C" fn(*const u8, usize) -> *mut c_void;
const CHUNK: usize = 128;
#[derive(Debug, Default)]
struct Counts {
    live: Cell<usize>,
    peak: Cell<usize>,
}
#[derive(Debug)]
struct Batch {
    _values: DartOpaque,
    id: i64,
    equal: Equal,
    counts: Rc<Counts>,
}
impl Drop for Batch {
    fn drop(&mut self) {
        self.counts.live.set(self.counts.live.get() - 1);
    }
}
#[derive(Debug, Clone)]
enum Scalar {
    Native(Value),
    Slot(Rc<Batch>, u32),
    List(Vec<Self>),
    Object(HashMap<String, Self>),
}
impl PartialEq for Scalar {
    fn eq(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Slot(a, i), Self::Slot(b, j)) => {
                (a.id == b.id && i == j) || (a.equal)(a.id, *i, b.id, *j)
            }
            (Self::Native(a), Self::Native(b)) => a == b,
            (Self::List(a), Self::List(b)) => a == b,
            (Self::Object(a), Self::Object(b)) => a == b,
            _ => false,
        }
    }
}
impl CacheScalar for Scalar {
    fn from_json(v: Value) -> Self {
        Self::Native(v)
    }
    fn is_null(&self) -> bool {
        matches!(self, Self::Native(Value::Null))
    }
    fn string(&self) -> Option<String> {
        if let Self::Native(Value::String(s)) = self {
            Some(s.clone())
        } else {
            None
        }
    }
}
struct Input {
    tree: Value,
    batches: Vec<Rc<Batch>>,
}
#[derive(Clone, Copy)]
struct Cursor<'a> {
    input: &'a Input,
    node: &'a Value,
}
impl<'a> Cursor<'a> {
    fn child(self, node: &'a Value) -> Self {
        Self { node, ..self }
    }
}
// Strings in the wire tree are entity metadata. Ordinary leaf values are
// nonnegative slot numbers. Numeric IDs are tagged separately to retain type.
impl JsonInput for Cursor<'_> {
    type Scalar = Scalar;
    fn is_null(self) -> bool {
        self.node.is_null()
    }
    fn is_object(self) -> bool {
        self.node.is_object()
    }
    fn field(self, name: &str) -> Result<Option<Self>> {
        let found = self.node.get(name);
        if found.is_none()
            && self.node.as_object().is_some_and(|m| {
                m.len() == 1
                    && m.get("__shalom_observed_ref").is_some_and(|r| {
                        r.get("observable_id").is_some() && r.get("anchor").is_some()
                    })
            })
        {
            bail!("expected concrete data, found observed fragment ref");
        }
        Ok(found.map(|n| self.child(n)))
    }
    fn list_len(self) -> Result<Option<usize>> {
        Ok(self.node.as_array().map(Vec::len))
    }
    fn item(self, i: usize) -> Result<Self> {
        Ok(self.child(
            self.node
                .get(i)
                .ok_or_else(|| anyhow!("Invalid list index"))?,
        ))
    }
    fn string(self) -> Result<Option<String>> {
        Ok(self
            .node
            .as_str()
            .and_then(|s| s.strip_prefix('s'))
            .map(str::to_owned))
    }
    fn id(self) -> Result<Option<String>> {
        match self.node.as_str() {
            Some(s) if s.starts_with('n') => Ok(Some(
                serde_json::from_str::<serde_json::Number>(&s[1..])?.to_string(),
            )),
            _ => self.string(),
        }
    }
    fn scalar(self) -> Result<Scalar> {
        Ok(match self.node {
            Value::Number(n) => {
                let offset = usize::try_from(n.as_u64().ok_or_else(|| anyhow!("Invalid slot"))?)?;
                let batch = self
                    .input
                    .batches
                    .get(offset / CHUNK)
                    .ok_or_else(|| anyhow!("Missing batch"))?;
                Scalar::Slot(batch.clone(), (offset % CHUNK) as u32)
            }
            Value::String(s) => Scalar::Native(if let Some(key) = s.strip_prefix('s') {
                Value::String(key.into())
            } else {
                serde_json::from_str(
                    s.strip_prefix('n')
                        .ok_or_else(|| anyhow!("Invalid metadata"))?,
                )?
            }),
            Value::Array(a) => Scalar::List(
                a.iter()
                    .map(|v| self.child(v).scalar())
                    .collect::<Result<_>>()?,
            ),
            Value::Object(m) => Scalar::Object(
                m.iter()
                    .map(|(k, v)| Ok((k.clone(), self.child(v).scalar()?)))
                    .collect::<Result<_>>()?,
            ),
            v => Scalar::Native(v.clone()),
        })
    }
}
struct Output;
impl Output {
    // Integers on the output wire are opaque slot addresses. Literal numbers
    // (e.g. numeric IDs) carry a tag, lists start with null, and JSON object
    // keys remain untouched, including keys originating in custom scalars.
    fn literal(v: Value) -> Value {
        match v {
            Value::Array(a) => Output::array(a.into_iter().map(Self::literal)),
            Value::Object(m) => {
                Value::Object(m.into_iter().map(|(k, v)| (k, Self::literal(v))).collect())
            }
            Value::Number(_) => json!([false, v]),
            v => v,
        }
    }

    fn leaf(s: &Scalar) -> Value {
        match s {
            Scalar::Native(v) => Self::literal(v.clone()),
            Scalar::Slot(b, i) => Value::from(b.id * CHUNK as i64 + i64::from(*i)),
            Scalar::List(a) => Self::array(a.iter().map(Self::leaf)),
            Scalar::Object(m) => {
                Value::Object(m.iter().map(|(k, v)| (k.clone(), Self::leaf(v))).collect())
            }
        }
    }
    fn array(items: impl IntoIterator<Item = Value>) -> Value {
        Value::Array(std::iter::once(Value::Null).chain(items).collect())
    }
}
impl JsonOutput<Scalar> for Output {
    type Value = Value;
    fn scalar(&self, s: &Scalar) -> Result<Value> {
        Ok(Self::leaf(s))
    }
    fn list(&self, v: Vec<Value>) -> Result<Value> {
        Ok(Self::array(v))
    }
    fn object(&self, v: Vec<(String, Value)>) -> Result<Value> {
        Ok(Value::Object(v.into_iter().collect()))
    }
    fn json(&self, v: Value) -> Result<Value> {
        Ok(Self::literal(v))
    }
}
fn inspect(v: &CacheValue<Scalar>) -> Value {
    match v {
        CacheValue::Scalar(s) => Output::leaf(s),
        CacheValue::List(a) => Output::array(a.iter().map(inspect)),
        CacheValue::Object(m) => {
            Value::Object(m.iter().map(|(k, v)| (k.clone(), inspect(v))).collect())
        }
        CacheValue::Ref(k) => json!({"__ref":k}),
    }
}
type Cache = NormalizedCache<Scalar>;
struct Stage {
    input: Input,
    cache: Cache,
    changed: HashSet<String>,
}
struct Owner {
    runtime: ShalomRuntime,
    cache: Cache,
    plans: SelectionPlans,
    deps: HashMap<i64, HashSet<String>>,
    // Embedded fragment watches also pin their backing record/root field for GC.
    backing_keys: HashMap<i64, String>,
    tracker: SubscriptionTracker,
    checkpoint: Option<Cache>,
    stage: Option<Stage>,
    counts: Rc<Counts>,
    equal: Equal,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Command {
    op: String,
    #[serde(default)]
    name: String,
    vars: Option<Map<String, Value>>,
    anchor: Option<String>,
    #[serde(default)]
    watch: i64,
    #[serde(default)]
    start: i64,
    #[serde(default)]
    end: usize,
    #[serde(default)]
    last: bool,
    tree: Option<Value>,
    #[serde(default)]
    first_batch: i64,
}
impl Owner {
    fn affected(&self, changed: &HashSet<String>) -> Value {
        Value::Array(
            self.deps
                .iter()
                .filter(|(_, deps)| !deps.is_disjoint(changed))
                .map(|(id, _)| json!(id))
                .collect(),
        )
    }
    fn write(&mut self, c: Command, handles: Vec<DartOpaque>) -> Result<Value> {
        let vars = c.vars.as_ref();
        Ok({
            let input = if let Some(tree) = c.tree {
                let batches = handles
                    .into_iter()
                    .enumerate()
                    .map(|(i, values)| {
                        let live = self.counts.live.get() + 1;
                        self.counts.live.set(live);
                        self.counts.peak.set(live.max(self.counts.peak.get()));
                        Rc::new(Batch {
                            _values: values,
                            id: c.first_batch + i as i64,
                            equal: self.equal,
                            counts: self.counts.clone(),
                        })
                    })
                    .collect();
                Some(Input { tree, batches })
            } else {
                None
            };
            if c.start < 0 {
                let input = input.ok_or_else(|| anyhow!("Missing batch"))?;
                let changed = self.runtime.write_operation_to_cache(
                    &mut self.cache,
                    &c.name,
                    c.anchor.as_deref(),
                    vars,
                    Cursor {
                        input: &input,
                        node: &input.tree,
                    },
                    &self.plans,
                )?;
                self.affected(&changed)
            } else {
                if let Some(input) = input {
                    self.stage = Some(Stage {
                        input,
                        cache: self.cache.clone(),
                        changed: HashSet::new(),
                    })
                }
                let stage = self
                    .stage
                    .as_mut()
                    .ok_or_else(|| anyhow!("Missing stage"))?;
                stage.changed.extend(self.runtime.write_operation_window(
                    &mut stage.cache,
                    &c.name,
                    vars,
                    Cursor {
                        input: &stage.input,
                        node: &stage.input.tree,
                    },
                    c.start as usize..c.end,
                    &self.plans,
                )?);
                if c.last {
                    let stage = self.stage.take().expect("stage checked above");
                    self.cache = stage.cache;
                    self.affected(&stage.changed)
                } else {
                    Value::Null
                }
            }
        })
    }
    fn read(&mut self, c: Command) -> Result<Value> {
        let vars = c.vars.as_ref();
        Ok({
            let result = self.runtime.read_operation_from_cache(
                &self.cache,
                &c.name,
                c.anchor.as_deref(),
                vars,
                Output,
                &self.plans,
            )?;
            let complete = result.missing_refs.is_empty();
            if c.watch != 0 {
                let mut deps = result.used_refs;
                deps.extend(result.missing_refs);
                let backing = c
                    .anchor
                    .as_deref()
                    .and_then(|k| self.cache.ref_locator(k))
                    .map(|loc| match (loc.base.as_str(), loc.path.first()) {
                        (
                            "ROOT_QUERY" | "ROOT_MUTATION" | "ROOT_SUBSCRIPTION",
                            Some(shalom_runtime::cache::LocatorSegment::Field(field)),
                        ) => format!("{}.{field}", loc.base),
                        _ => loc.base.clone(),
                    });
                if self.backing_keys.get(&c.watch) != backing.as_ref() {
                    self.tracker.unsubscribe(self.backing_keys.remove(&c.watch));
                    if let Some(key) = backing {
                        self.tracker.subscribe([key.clone()]);
                        self.backing_keys.insert(c.watch, key);
                    }
                }
                let old = self.deps.entry(c.watch).or_default();
                self.tracker.subscribe(deps.difference(old).cloned());
                self.tracker.unsubscribe(old.difference(&deps).cloned());
                *old = deps;
            }
            if complete || c.op == "partial" {
                result.data
            } else {
                Value::Null
            }
        })
    }
    fn run(&mut self, c: Command, handles: Vec<DartOpaque>) -> Result<Value> {
        let vars = c.vars.as_ref();
        Ok(match c.op.as_str() {
            "write" => return self.write(c, handles),
            "cancel" => {
                self.stage = None;
                Value::Null
            }
            "read" | "partial" => return self.read(c),
            "unwatch" => {
                self.tracker.unsubscribe(self.backing_keys.remove(&c.watch));
                if let Some(d) = self.deps.remove(&c.watch) {
                    self.tracker.unsubscribe(d);
                }
                Value::Null
            }
            "gc" => json!(collect_garbage(&mut self.cache, &self.tracker.active_keys()).len()),
            "delete" => match self.cache.delete(&c.name) {
                Some((changed, _)) => self.affected(&changed),
                None => json!(false),
            },
            "evict" => {
                let changed = self
                    .runtime
                    .evict_from_cache(&mut self.cache, &c.name, vars)?;
                if changed.is_empty() {
                    json!(false)
                } else {
                    self.affected(&changed)
                }
            }
            "document" => {
                let op = self.runtime.operation_by_name(&c.name)?;
                json!([op.query, format!("{:?}", op.op_type())])
            }
            "checkpoint" => {
                match c.watch {
                    0 => self.checkpoint = Some(self.cache.clone()),
                    1 => {
                        self.cache = self
                            .checkpoint
                            .as_ref()
                            .ok_or_else(|| anyhow!("No checkpoint"))?
                            .clone()
                    }
                    2 => self.checkpoint = None,
                    _ => bail!("Invalid checkpoint"),
                };
                Value::Null
            }
            "hasAnchor" => json!(
                self.cache.get(&c.name).is_some()
                    || self
                        .cache
                        .ref_locator(&c.name)
                        .and_then(|loc| self.cache.resolve_locator_ref(loc))
                        .is_some()
            ),
            "keys" => json!(self.cache.keys().collect::<Vec<_>>()),
            "deps" => json!(
                self.deps
                    .get(&c.watch)
                    .into_iter()
                    .flatten()
                    .collect::<Vec<_>>()
            ),
            "entry" => self
                .cache
                .get(&c.name)
                .map(|m| Value::Object(m.iter().map(|(k, v)| (k.clone(), inspect(v))).collect()))
                .unwrap_or(Value::Null),
            "stats" => {
                json!({"liveHandles":self.counts.live.get(),"peakHandles":self.counts.peak.get(),"generation":self.runtime.cache_generation()})
            }
            _ => bail!("Unknown opaque cache command"),
        })
    }
}
#[unsafe(no_mangle)]
extern "C" fn shalom_opaque_open(runtime: usize, grace: u64, equal: Equal) -> *mut Owner {
    let handle = decode_rust_opaque_moi::<RustAutoOpaqueInner<RuntimeHandle>>(runtime);
    Box::into_raw(Box::new(Owner {
        runtime: handle.lockable_decode_sync_ref().runtime.clone(),
        cache: Default::default(),
        deps: Default::default(),
        backing_keys: Default::default(),
        plans: Default::default(),
        tracker: SubscriptionTracker::new(Duration::from_millis(grace)),
        counts: Rc::default(),
        equal,
        stage: None,
        checkpoint: None,
    }))
}
#[unsafe(no_mangle)]
unsafe extern "C" fn shalom_opaque_close(owner: *mut Owner) {
    drop(unsafe { Box::from_raw(owner) });
}
// Synchronous, non-leaf, owning isolate only. Take ownership of all FRB
// references before parsing so even rejected writes release the complete batch.
#[unsafe(no_mangle)]
unsafe extern "C" fn shalom_opaque_call(
    owner: *mut Owner,
    text: *const u8,
    len: usize,
    handles: *const usize,
    n: usize,
    reply: Reply,
) -> *mut c_void {
    let result = catch_unwind(AssertUnwindSafe(|| -> Result<Value> {
        let handles = if n == 0 {
            vec![]
        } else {
            unsafe { slice::from_raw_parts(handles, n) }
                .iter()
                .map(|&h| unsafe { flutter_rust_bridge::for_generated::cst_decode_dart_opaque(h) })
                .collect()
        };
        let c = serde_json::from_slice(unsafe { slice::from_raw_parts(text, len) })?;
        unsafe { &mut *owner }.run(c, handles)
    }));
    let envelope = match result {
        Ok(Ok(v)) => (true, v),
        Ok(Err(e)) => (false, Value::from(e.to_string())),
        Err(_) => (false, Value::from("Opaque cache command panicked")),
    };
    let bytes = serde_json::to_vec(&envelope).unwrap();
    reply(bytes.as_ptr(), bytes.len())
}
