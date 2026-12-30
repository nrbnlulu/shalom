//! Isolate-owned cache. Response data and projections cross as Dart handles.
//! Commands and small administrative replies use JSON; normalization and
//! observer dependency tracking remain in the Rust runtime.
use crate::{
    api::runtime::RuntimeHandle,
    frb_generated::{MoiArc, MoiArcValue, RustOpaqueMoi},
};
use anyhow::{Result, anyhow, bail};
use flutter_rust_bridge::for_generated::{Lockable, RustAutoOpaqueInner};
use serde::Deserialize;
use serde_json::{Map, Value, json};
use shalom_runtime::{
    CacheRegistry,
    cache::{CacheLocator, NormalizedCache},
    gc::{SubscriptionTracker, collect_garbage},
    json_value::JsonOutput,
    read_memo::{ListIndex, ReadMemo},
    selection::SelectionPlans,
};
use std::{
    collections::{HashMap, HashSet},
    rc::Rc,
    time::Duration,
};
flutter_rust_bridge::frb_generated_rust_opaque_dart2rust!();

use crate::dart_value::Handle;
#[cfg(not(target_family = "wasm"))]
use crate::dart_value::PackedInput;
use crate::dart_value::{Callbacks, Counts, Leaf, Scalar, Scope};
#[cfg(not(target_family = "wasm"))]
type Reply = extern "C" fn(*const u8, usize) -> Handle;
type Cache = NormalizedCache<Scalar>;
#[cfg(not(target_family = "wasm"))]
type WriteInput = Option<PackedInput>;
#[cfg(target_family = "wasm")]
type WriteInput = Handle;
struct Stage {
    #[cfg(not(target_family = "wasm"))]
    input: PackedInput,
    cache: Cache,
    changed: HashSet<String>,
}
struct Owner {
    runtime: CacheRegistry,
    cache: Cache,
    plans: SelectionPlans,
    // List items each watch can reuse on its next read.
    memos: HashMap<i64, ReadMemo<Rc<Leaf>>>,
    indexes: HashMap<i64, ListIndex>,
    last_upsert: HashSet<String>,
    deps: HashMap<i64, HashSet<String>>,
    // Embedded fragment watches also pin their backing record/root field for GC.
    backing_keys: HashMap<i64, String>,
    embedded_anchors: HashMap<i64, (String, CacheLocator, bool)>,
    tracker: SubscriptionTracker,
    checkpoint: Option<Cache>,
    stage: Option<Stage>,
    counts: Rc<Counts>,
    callbacks: Callbacks,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Command {
    op: String,
    #[serde(default)]
    name: String,
    vars: Option<Map<String, Value>>,
    anchor: Option<String>,
    list_path: Option<Vec<String>>,
    #[serde(default)]
    watch: i64,
    #[serde(default)]
    patch: bool,
    #[serde(default)]
    start: i64,
    #[serde(default)]
    end: usize,
    #[serde(default)]
    last: bool,
}
impl Owner {
    fn affected(&self, changed: &HashSet<String>) -> Value {
        Value::Array(
            self.deps
                .iter()
                .filter(|(id, deps)| {
                    !deps.is_disjoint(changed)
                        || self
                            .backing_keys
                            .get(id)
                            .is_some_and(|key| changed.contains(key))
                        || self
                            .embedded_anchors
                            .get(id)
                            .is_some_and(|(key, old, present)| {
                                self.cache.ref_locator(key) != Some(old)
                                    || self.cache.fragment_anchor(key).is_some() != *present
                            })
                })
                .map(|(id, _)| json!(id))
                .collect(),
        )
    }
    fn write(&mut self, c: Command, data: WriteInput) -> Result<Value> {
        let vars = c.vars.as_ref();
        let scope = Scope::new(&self.callbacks, &self.counts);
        #[cfg(target_family = "wasm")]
        let root = scope.input(data);
        Ok({
            if c.start < 0 {
                #[cfg(not(target_family = "wasm"))]
                let input = data.ok_or_else(|| anyhow!("Missing packed input"))?;
                #[cfg(not(target_family = "wasm"))]
                let root = input.cursor(&scope);
                let changed = match c.list_path {
                    // `last` places a new edge at the end of the list.
                    None if c.op == "insertEdge" => self.runtime.insert_connection_edge(
                        &mut self.cache,
                        &c.name,
                        vars,
                        root,
                        c.last,
                        &self.plans,
                    )?,
                    Some(path) => self.runtime.upsert_list_item(
                        &mut self.cache,
                        &c.name,
                        &path,
                        c.anchor.as_deref(),
                        vars,
                        root,
                        &self.plans,
                    )?,
                    None => Some(self.runtime.write_operation_to_cache(
                        &mut self.cache,
                        &c.name,
                        c.anchor.as_deref(),
                        vars,
                        root,
                        &self.plans,
                    )?),
                };
                #[cfg(not(target_family = "wasm"))]
                input.release_unselected(&scope);
                changed.map_or(Value::Null, |keys| {
                    let affected = self.affected(&keys);
                    if c.op == "upsertListItem" {
                        self.last_upsert = keys;
                    }
                    affected
                })
            } else {
                if c.start == 0 {
                    self.stage = Some(Stage {
                        #[cfg(not(target_family = "wasm"))]
                        input: data.ok_or_else(|| anyhow!("Missing packed input"))?,
                        cache: self.cache.clone(),
                        changed: HashSet::new(),
                    })
                }
                let stage = self
                    .stage
                    .as_mut()
                    .ok_or_else(|| anyhow!("Missing stage"))?;
                #[cfg(not(target_family = "wasm"))]
                let root = stage.input.cursor(&scope);
                stage.changed.extend(self.runtime.write_operation_window(
                    &mut stage.cache,
                    &c.name,
                    vars,
                    root,
                    c.start as usize..c.end,
                    &self.plans,
                )?);
                if c.last {
                    let mut stage = self.stage.take().expect("stage checked above");
                    stage.cache.keep_unchanged_stamps(&self.cache);
                    #[cfg(not(target_family = "wasm"))]
                    stage.input.release_unselected(&scope);
                    self.cache = stage.cache;
                    self.affected(&stage.changed)
                } else {
                    Value::Null
                }
            }
        })
    }
    fn read(&mut self, c: Command, null: Handle) -> Result<Handle> {
        let vars = c.vars.as_ref();
        Ok({
            let scope = Scope::new(&self.callbacks, &self.counts);
            if c.patch
                && let Some(index) = self.indexes.get(&c.watch)
                && let Some(patch) = self.runtime.list_patch(
                    &self.cache,
                    vars,
                    &scope,
                    &self.plans,
                    index,
                    &self.last_upsert,
                    &self.deps[&c.watch],
                )?
            {
                let result = (&scope).object(vec![("$rows".into(), patch)])?;
                return scope.resolve_output(result);
            }
            if c.watch != 0 {
                self.memos.entry(c.watch).or_default();
            }
            let previous = self.indexes.remove(&c.watch);
            let result = match self.memos.get_mut(&c.watch) {
                Some(memo) => self.runtime.read_operation_reusing(
                    &self.cache,
                    &c.name,
                    c.anchor.as_deref(),
                    vars,
                    &scope,
                    &self.plans,
                    memo,
                )?,
                None => self.runtime.read_operation_from_cache(
                    &self.cache,
                    &c.name,
                    c.anchor.as_deref(),
                    vars,
                    &scope,
                    &self.plans,
                )?,
            };
            let complete = result.missing_refs.is_empty();
            if c.watch != 0
                && complete
                && c.anchor.is_none()
                // Plain watches pay for the index only once they use upserts.
                // Prepare declared updateable queries for their first delta.
                && (c.patch || previous.is_some() || self.runtime.operation_by_name(&c.name)?.updateable)
                && let Some(index) = self.runtime.index_list(
                    &self.cache,
                    &c.name,
                    vars,
                    &self.plans,
                    &self.memos[&c.watch],
                    previous,
                )
            {
                self.indexes.insert(c.watch, index);
            }
            if c.watch != 0 {
                let mut deps = result.used_refs;
                deps.extend(result.missing_refs);
                if let Some((key, loc)) = c
                    .anchor
                    .as_ref()
                    .and_then(|key| self.cache.ref_locator(key).map(|loc| (key, loc)))
                {
                    self.embedded_anchors.insert(
                        c.watch,
                        (
                            key.clone(),
                            loc.clone(),
                            self.cache.fragment_anchor(key).is_some(),
                        ),
                    );
                } else {
                    self.embedded_anchors.remove(&c.watch);
                }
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
                scope.resolve_output(result.data)?
            } else {
                null
            }
        })
    }
    fn run(&mut self, c: Command) -> Result<Value> {
        let vars = c.vars.as_ref();
        Ok(match c.op.as_str() {
            "cancel" => {
                self.stage = None;
                Value::Null
            }
            "unwatch" => {
                self.indexes.remove(&c.watch);
                self.memos.remove(&c.watch);
                self.embedded_anchors.remove(&c.watch);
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
            "removeEdge" => {
                let id = c.anchor.as_deref().ok_or_else(|| anyhow!("Missing id"))?;
                let changed =
                    self.runtime
                        .remove_connection_node(&mut self.cache, &c.name, vars, id)?;
                if changed.is_empty() {
                    json!(false)
                } else {
                    self.affected(&changed)
                }
            }
            "listKey" => json!(self.runtime.connection_list_key(&c.name, vars)?),
            // Null for an operation without a `@connection` field.
            "connection" => {
                let op = self.runtime.operation_by_name(&c.name)?;
                json!(op.connection.as_ref().map(|connection| json!({
                    "field": connection.field,
                    "after": connection.after_variable,
                    "first": connection.first_variable,
                })))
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
                            .clone();
                        self.indexes.clear();
                    }
                    2 => self.checkpoint = None,
                    _ => bail!("Invalid checkpoint"),
                };
                Value::Null
            }
            "hasAnchor" => json!(self.cache.fragment_anchor(&c.name).is_some()),
            "keys" => json!(self.cache.keys().collect::<Vec<_>>()),
            "deps" => json!(
                self.deps
                    .get(&c.watch)
                    .into_iter()
                    .flatten()
                    .collect::<Vec<_>>()
            ),
            "stats" => {
                json!({"liveHandles":self.counts.live.get(),"peakHandles":self.counts.peak.get(),"generation":self.runtime.cache_generation()})
            }
            _ => bail!("Unknown opaque cache command"),
        })
    }
}
fn open(runtime: usize, grace: u64, callbacks: Callbacks) -> Owner {
    let handle = decode_rust_opaque_moi::<RustAutoOpaqueInner<RuntimeHandle>>(runtime);
    Owner {
        runtime: handle.lockable_decode_sync_ref().runtime.clone(),
        cache: Default::default(),
        deps: Default::default(),
        backing_keys: Default::default(),
        embedded_anchors: Default::default(),
        plans: Default::default(),
        memos: Default::default(),
        indexes: Default::default(),
        last_upsert: Default::default(),
        tracker: SubscriptionTracker::new(Duration::from_millis(grace)),
        counts: Rc::default(),
        callbacks,
        stage: None,
        checkpoint: None,
    }
}
#[cfg(not(target_family = "wasm"))]
#[unsafe(no_mangle)]
unsafe extern "C" fn shalom_packed_cache_open_v2(
    runtime: usize,
    grace: u64,
    callbacks: *const Callbacks,
) -> *mut Owner {
    Box::into_raw(Box::new(open(runtime, grace, unsafe { *callbacks })))
}
#[cfg(not(target_family = "wasm"))]
#[unsafe(no_mangle)]
unsafe extern "C" fn shalom_opaque_close(owner: *mut Owner) {
    drop(unsafe { Box::from_raw(owner) });
}
enum Response {
    Host(Handle),
    Control(Value),
}
fn command(owner: &mut Owner, c: Command, data: Handle) -> Result<Response> {
    match c.op.as_str() {
        "read" | "partial" => owner.read(c, data).map(Response::Host),
        "entry" => {
            let scope = Scope::new(&owner.callbacks, &owner.counts);
            let value = match owner.cache.get(&c.name) {
                Some(m) => scope.resolve_output(
                    (&scope).object(
                        m.iter()
                            .map(|(k, v)| Ok((k.clone(), scope.inspect(v)?)))
                            .collect::<Result<_>>()?,
                    )?,
                ),
                None => Ok(data),
            }?;
            Ok(Response::Host(value))
        }
        // The stored `pageInfo` of a connection, null until it is loaded.
        "pageInfo" => {
            let scope = Scope::new(&owner.callbacks, &owner.counts);
            let stored =
                owner
                    .runtime
                    .connection_page_info(&owner.cache, &c.name, c.vars.as_ref())?;
            Ok(Response::Host(match stored {
                Some(page_info) => scope.resolve_output(scope.inspect(page_info)?)?,
                None => data,
            }))
        }
        _ => Ok(Response::Control(owner.run(c)?)),
    }
}
#[cfg(not(target_family = "wasm"))]
use std::{
    panic::{AssertUnwindSafe, catch_unwind},
    slice,
};
#[cfg(not(target_family = "wasm"))]
// The tree bytes and Dart handle are borrowed only during this call.
// A staged write owns the decoded tree and the retained input chunks.
#[unsafe(no_mangle)]
unsafe extern "C" fn shalom_packed_cache_call(
    owner: *mut Owner,
    text: *const u8,
    len: usize,
    tree: *const u8,
    tree_len: usize,
    values: Handle,
    reply: Reply,
) -> Handle {
    let result = catch_unwind(AssertUnwindSafe(|| -> Result<Handle> {
        let c: Command = serde_json::from_slice(unsafe { slice::from_raw_parts(text, len) })?;
        let owner = unsafe { &mut *owner };
        let response = if matches!(c.op.as_str(), "write" | "upsertListItem" | "insertEdge") {
            let input = if tree_len > 0 {
                let scope = Scope::new(&owner.callbacks, &owner.counts);
                Some(PackedInput::new(
                    &scope,
                    unsafe { slice::from_raw_parts(tree, tree_len) },
                    values,
                )?)
            } else {
                None
            };
            Response::Control(owner.write(c, input)?)
        } else {
            command(owner, c, values)?
        };
        match response {
            Response::Host(value) => Ok(value),
            Response::Control(value) => {
                let bytes = serde_json::to_vec(&(true, value))?;
                Ok(reply(bytes.as_ptr(), bytes.len()))
            }
        }
    }));
    let error = match result {
        Ok(Ok(value)) => return value,
        Ok(Err(e)) => e.to_string(),
        Err(_) => "Dart callback cache command panicked".into(),
    };
    let bytes = serde_json::to_vec(&(false, error)).unwrap();
    reply(bytes.as_ptr(), bytes.len())
}

#[cfg(target_family = "wasm")]
mod browser {
    use super::*;
    use wasm_bindgen::prelude::*;
    #[wasm_bindgen]
    pub struct WebOpaqueCache {
        owner: Owner,
    }
    #[wasm_bindgen]
    impl WebOpaqueCache {
        #[wasm_bindgen(constructor)]
        pub fn new(runtime: usize, grace: f64, host: js_sys::Function) -> Self {
            Self {
                owner: open(runtime, grace as u64, host),
            }
        }
        pub fn command(&mut self, text: &str, data: u32) -> Result<JsValue, JsError> {
            let c: Command = serde_json::from_str(text)?;
            let response = if matches!(c.op.as_str(), "write" | "upsertListItem" | "insertEdge") {
                self.owner.write(c, data).map(Response::Control)
            } else {
                super::command(&mut self.owner, c, data)
            };
            match response {
                Ok(Response::Host(slot)) => Ok(slot.into()),
                Ok(Response::Control(value)) => Ok(serde_json::to_string(&(true, value))?.into()),
                Err(error) => Ok(serde_json::to_string(&(false, error.to_string()))?.into()),
            }
        }
    }
}
