use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet};
use std::rc::Rc;
use std::time::Duration;

use anyhow::{Result, bail, ensure};
use flutter_rust_bridge::for_generated::{Lockable, RustAutoOpaqueInner};
use serde_json::Value;
use shalom_runtime::ShalomRuntime;
use shalom_runtime::cache::{CacheValue, NormalizedCache};
use shalom_runtime::gc::{SubscriptionTracker, collect_garbage};
use shalom_runtime::json_value::{CacheScalar, JsonInput, JsonOutput};

use super::{API, DartApi, Handle, MAX_DEPTH, MapFactory, Scope, with_scope};
use crate::api::runtime::{BufferedGraphQlResponse, RuntimeHandle};
use shalom_runtime::sansio_protocols::GraphQLResponse;

type ValueEquals = extern "C" fn(Handle, Handle) -> bool;
type LookupField = extern "C" fn(Handle, Handle, *mut u8) -> Handle;

/// Take the already parsed WebSocket payload. Move the Rust maps into the
/// envelope; create Dart values once, without an FRB recursive DTO or codec.
#[unsafe(no_mangle)]
extern "C" fn shalom_retained_consume_response(buffer: usize, make_map: MapFactory) -> Handle {
    with_scope(|scope| {
        let opaque =
            super::decode_rust_opaque_moi::<RustAutoOpaqueInner<BufferedGraphQlResponse>>(buffer);
        let response = flutter_rust_bridge::for_generated::rust_auto_opaque_decode_owned(opaque);
        let mut fields = serde_json::Map::new();
        let (errors, extensions) = match response.inner {
            GraphQLResponse::Data {
                data,
                errors,
                extensions,
            } => {
                fields.insert("data".into(), Value::Object(data));
                (errors, extensions)
            }
            GraphQLResponse::Error { errors, extensions } => (Some(errors), extensions),
            GraphQLResponse::TransportError(error) => {
                fields.insert("message".into(), Value::String(error.message));
                fields.insert("code".into(), Value::String(error.code));
                if let Some(details) = error.details {
                    fields.insert("details".into(), details);
                }
                (None, None)
            }
        };
        if let Some(errors) = errors {
            fields.insert(
                "errors".into(),
                Value::Array(errors.into_iter().map(Value::Object).collect()),
            );
        }
        if let Some(extensions) = extensions {
            fields.insert("extensions".into(), Value::Object(extensions));
        }
        scope.write(Value::Object(fields), make_map, 0)
    })
}

// All cache operations and drops run in the isolate that created this cache.
// The Rc also prevents this scalar representation from being shared with
// ShalomRuntime's worker-owned cache.
#[derive(Debug)]
struct DartValue {
    persistent: Handle,
    api: &'static DartApi,
    equals: ValueEquals,
    scalar_list: bool,
    counters: Rc<HandleCounts>,
}

#[derive(Debug, Default)]
struct HandleCounts {
    live: Cell<i64>,
    peak: Cell<i64>,
    allocated: Cell<i64>,
    metadata_string_bytes: Cell<i64>,
}

impl DartValue {
    fn local(&self) -> Handle {
        unsafe { (self.api.Dart_HandleFromPersistent)(self.persistent) }
    }
}

impl Drop for DartValue {
    fn drop(&mut self) {
        unsafe { (self.api.Dart_DeletePersistentHandle)(self.persistent) };
        self.counters.live.set(self.counters.live.get() - 1);
    }
}

#[derive(Debug, Clone)]
enum DartScalar {
    Json(Value),
    Retained(Rc<DartValue>),
}

impl PartialEq for DartScalar {
    fn eq(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Json(left), Self::Json(right)) => left == right,
            (Self::Retained(left), Self::Retained(right)) => {
                Rc::ptr_eq(left, right) || (left.equals)(left.local(), right.local())
            }
            (Self::Retained(left), Self::Json(Value::String(right)))
            | (Self::Json(Value::String(right)), Self::Retained(left))
                if unsafe { (left.api.Dart_IsString)(left.local()) } =>
            {
                Scope(left.api)
                    .read_string(left.local())
                    .as_ref()
                    .is_ok_and(|value| value == right)
            }
            _ => false,
        }
    }
}

impl CacheScalar for DartScalar {
    fn from_json(value: Value) -> Self {
        Self::Json(value)
    }

    fn is_null(&self) -> bool {
        matches!(self, Self::Json(Value::Null))
    }

    fn string(&self) -> Option<String> {
        match self {
            Self::Json(value) => value.as_str().map(str::to_owned),
            Self::Retained(value) if unsafe { (value.api.Dart_IsString)(value.local()) } => {
                Scope(value.api).read_string(value.local()).ok()
            }
            _ => None,
        }
    }

    fn is_scalar_list(&self) -> bool {
        matches!(self, Self::Retained(value) if value.scalar_list)
    }
}

struct DartKeys<'a> {
    scope: Scope<'a>,
    keys: RefCell<HashMap<String, Handle>>,
}

impl<'a> DartKeys<'a> {
    fn new(scope: Scope<'a>) -> Self {
        Self {
            scope,
            keys: RefCell::new(HashMap::new()),
        }
    }

    fn get(&self, key: &str) -> Result<Handle> {
        let mut keys = self.keys.borrow_mut();
        if let Some(&cached) = keys.get(key) {
            return Ok(cached);
        }
        let handle = self.scope.write_string(key)?;
        keys.insert(key.to_owned(), handle);
        Ok(handle)
    }
}

struct DartInput<'a> {
    keys: DartKeys<'a>,
    api: &'static DartApi,
    equals: ValueEquals,
    lookup: LookupField,
    freeze: MapFactory,
    counters: &'a Rc<HandleCounts>,
}

#[derive(Clone, Copy)]
struct Cursor<'a> {
    input: &'a DartInput<'a>,
    handle: Handle,
    depth: usize,
}

impl Cursor<'_> {
    fn retain(self, value: Handle, scalar_list: bool) -> Result<DartScalar> {
        let api = self.input.api;
        let persistent = unsafe { (api.Dart_NewPersistentHandle)(value) };
        ensure!(!persistent.is_null(), "Could not retain Dart value");
        let counters = self.input.counters;
        let live = counters.live.get() + 1;
        counters.allocated.set(counters.allocated.get() + 1);
        counters.live.set(live);
        counters.peak.set(live.max(counters.peak.get()));
        Ok(DartScalar::Retained(Rc::new(DartValue {
            persistent,
            api,
            equals: self.input.equals,
            scalar_list,
            counters: counters.clone(),
        })))
    }
    fn child(self, handle: Handle) -> Result<Self> {
        ensure!(self.depth < MAX_DEPTH, "JSON nesting exceeds {MAX_DEPTH}");
        Ok(Self {
            handle,
            depth: self.depth + 1,
            ..self
        })
    }
}

impl JsonInput for Cursor<'_> {
    type Scalar = DartScalar;

    fn is_null(self) -> bool {
        unsafe { (self.input.api.Dart_IsNull)(self.handle) }
    }

    fn is_object(self) -> bool {
        unsafe { (self.input.api.Dart_IsMap)(self.handle) }
    }

    fn field(self, name: &str) -> Result<Option<Self>> {
        let key = self.input.keys.get(name)?;
        let mut status = 1;
        let result = (self.input.lookup)(self.handle, key, &mut status);
        match status {
            0 => Ok(None),
            1 => self.child(self.input.keys.scope.checked(result)?).map(Some),
            3 => bail!(
                "The retained cache requires concrete operation data, not an observed fragment ref"
            ),
            _ => bail!("Could not read Dart map field {name}"),
        }
    }

    fn list_len(self) -> Result<Option<usize>> {
        if !unsafe { (self.input.api.Dart_IsList)(self.handle) } {
            return Ok(None);
        }
        Ok(Some(self.input.keys.scope.length(self.handle)?.try_into()?))
    }

    fn item(self, index: usize) -> Result<Self> {
        let result = unsafe { (self.input.api.Dart_ListGetAt)(self.handle, index.try_into()?) };
        self.child(self.input.keys.scope.checked(result)?)
    }

    fn scalar(self) -> Result<DartScalar> {
        let api = self.input.api;
        if self.is_null() {
            return Ok(DartScalar::Json(Value::Null));
        }
        let value = if unsafe {
            (api.Dart_IsString)(self.handle)
                || (api.Dart_IsInteger)(self.handle)
                || (api.Dart_IsBoolean)(self.handle)
        } {
            self.handle
        } else {
            let frozen = self
                .input
                .keys
                .scope
                .checked((self.input.freeze)(self.handle))?;
            if unsafe { (api.Dart_IsNull)(frozen) } {
                ensure!(
                    unsafe { (api.Dart_IsDouble)(self.handle) },
                    "Not a JSON value"
                );
                return Ok(DartScalar::Json(Value::Null));
            }
            frozen
        };
        self.retain(value, false)
    }

    fn scalar_for_write(self, previous: Option<&DartScalar>) -> Result<DartScalar> {
        if let Some(DartScalar::Retained(value)) = previous
            && !value.scalar_list
            && (self.input.equals)(value.local(), self.handle)
        {
            return Ok(DartScalar::Retained(value.clone()));
        }
        self.scalar()
    }

    fn scalar_list(self, previous: Option<&DartScalar>) -> Result<Option<DartScalar>> {
        if let Some(DartScalar::Retained(value)) = previous
            && value.scalar_list
            && (self.input.equals)(value.local(), self.handle)
        {
            return Ok(Some(DartScalar::Retained(value.clone())));
        }
        let scope = &self.input.keys.scope;
        let frozen = scope.checked((self.input.freeze)(self.handle))?;
        ensure!(
            !unsafe { (scope.0.Dart_IsNull)(frozen) },
            "Invalid JSON scalar list"
        );
        for i in 0..scope.length(frozen)? {
            let item = scope.checked(unsafe { (scope.0.Dart_ListGetAt)(frozen, i) })?;
            if unsafe { (scope.0.Dart_IsNull)(item) } {
                return Ok(None);
            }
        }
        self.retain(frozen, true).map(Some)
    }

    fn string(self) -> Result<Option<String>> {
        if unsafe { (self.input.api.Dart_IsString)(self.handle) } {
            let value = self.input.keys.scope.read_string(self.handle)?;
            let bytes = &self.input.counters.metadata_string_bytes;
            bytes.set(bytes.get().saturating_add(value.len() as i64));
            return Ok(Some(value));
        }
        Ok(None)
    }

    fn id(self) -> Result<Option<String>> {
        if let Some(string) = self.string()? {
            return Ok(Some(string));
        }
        let api = self.input.api;
        if unsafe { (api.Dart_IsInteger)(self.handle) || (api.Dart_IsDouble)(self.handle) }
            && let Value::Number(number) = self.input.keys.scope.read(self.handle, self.depth)?
        {
            return Ok(Some(number.to_string()));
        }
        Ok(None)
    }
}

struct DartOutput<'a> {
    keys: DartKeys<'a>,
    make_map: MapFactory,
    freeze_list: Option<MapFactory>,
}

impl JsonOutput<DartScalar> for DartOutput<'_> {
    type Value = Handle;

    fn scalar(&self, value: &DartScalar) -> Result<Handle> {
        match value {
            DartScalar::Retained(value) => Ok(value.local()),
            DartScalar::Json(value) => self.keys.scope.write(value.clone(), self.make_map, 0),
        }
    }

    fn object(&self, fields: Vec<(String, Handle)>) -> Result<Handle> {
        let length = isize::try_from(fields.len())?
            .checked_mul(2)
            .ok_or_else(|| anyhow::anyhow!("Too many JSON object entries"))?;
        let scope = &self.keys.scope;
        let api = scope.0;
        let entries = scope.checked(unsafe { (api.Dart_NewList)(length) })?;
        for (index, (key, value)) in fields.into_iter().enumerate() {
            let offset = index as isize * 2;
            let key = self.keys.get(&key)?;
            unsafe {
                scope.checked((api.Dart_ListSetAt)(entries, offset, key))?;
                scope.checked((api.Dart_ListSetAt)(entries, offset + 1, value))?;
            }
        }
        scope.checked((self.make_map)(entries))
    }

    fn list(&self, items: Vec<Handle>) -> Result<Handle> {
        let scope = &self.keys.scope;
        let api = scope.0;
        let list = scope.checked(unsafe { (api.Dart_NewList)(items.len().try_into()?) })?;
        for (index, value) in items.into_iter().enumerate() {
            scope.checked(unsafe { (api.Dart_ListSetAt)(list, index as isize, value) })?;
        }
        match self.freeze_list {
            Some(freeze) => scope.checked(freeze(list)),
            None => Ok(list),
        }
    }
}

struct RetainedCache {
    isolate: Handle,
    runtime: ShalomRuntime,
    cache: RefCell<NormalizedCache<DartScalar>>,
    dependencies: RefCell<HashMap<i64, HashSet<String>>>,
    tracker: RefCell<SubscriptionTracker>,
    checkpoint: RefCell<Option<NormalizedCache<DartScalar>>>,
    stage: RefCell<Option<WriteStage>>,
    plans: Rc<shalom_runtime::selection::SelectionPlans>,
    counters: Rc<HandleCounts>,
}

struct WriteStage {
    cache: NormalizedCache<DartScalar>,
    changed: HashSet<String>,
}

impl RetainedCache {
    /// Only operation arguments used to derive Rust record keys need native
    /// JSON values. Keep all other variables (and the response) on the owner.
    fn key_variables(
        &self,
        scope: &Scope<'_>,
        name: &str,
        variables: Handle,
    ) -> Result<Option<serde_json::Map<String, Value>>> {
        let api = scope.0;
        if unsafe { (api.Dart_IsNull)(variables) } {
            return Ok(None);
        }
        let op = self.runtime.operation_by_name(name)?;
        if !op.has_variables() {
            return Ok(None);
        }
        let keys = scope.checked(unsafe { (api.Dart_MapKeys)(variables) })?;
        let mut selected = serde_json::Map::new();
        for index in 0..scope.length(keys)? {
            let key = scope.checked(unsafe { (api.Dart_ListGetAt)(keys, index) })?;
            let name = scope.read_string(key)?;
            if op.get_variable(&name).is_some() {
                let value = scope.checked(unsafe { (api.Dart_MapGetAt)(variables, key) })?;
                selected.insert(name, scope.read(value, 0)?);
            }
        }
        Ok((!selected.is_empty()).then_some(selected))
    }

    fn affected(&self, scope: &Scope<'_>, changed: &HashSet<String>) -> Result<Handle> {
        let api = scope.0;
        let watchers = self.dependencies.borrow();
        if watchers.is_empty() || changed.is_empty() {
            return Ok(unsafe { (api.Dart_Null)() });
        }
        let affected: Vec<_> = watchers
            .iter()
            .filter_map(|(id, deps)| (!changed.is_disjoint(deps)).then_some(*id))
            .collect();
        let list = scope.checked(unsafe { (api.Dart_NewList)(affected.len().try_into()?) })?;
        for (index, id) in affected.into_iter().enumerate() {
            let value = scope.checked(unsafe { (api.Dart_NewInteger)(id) })?;
            scope.checked(unsafe { (api.Dart_ListSetAt)(list, index as isize, value) })?;
        }
        Ok(list)
    }

    fn check_isolate(&self, scope: &Scope<'_>) -> Result<()> {
        ensure!(
            self.isolate == unsafe { (scope.0.Dart_CurrentIsolate)() },
            "Retained cache accessed outside its owning isolate"
        );
        Ok(())
    }
}

#[unsafe(no_mangle)]
extern "C" fn shalom_retained_cache_create(runtime: usize, grace_ms: u64) -> *mut RetainedCache {
    let api = API.get().expect("native JSON API initialized");
    let runtime = super::decode_rust_opaque_moi::<RustAutoOpaqueInner<RuntimeHandle>>(runtime);
    Box::into_raw(Box::new(RetainedCache {
        isolate: unsafe { (api.Dart_CurrentIsolate)() },
        runtime: runtime.lockable_decode_sync_ref().runtime.clone(),
        cache: RefCell::default(),
        dependencies: RefCell::default(),
        checkpoint: RefCell::default(),
        stage: RefCell::default(),
        plans: Rc::default(),
        counters: Rc::default(),
        tracker: RefCell::new(SubscriptionTracker::new(Duration::from_millis(grace_ms))),
    }))
}

#[unsafe(no_mangle)]
unsafe extern "C" fn shalom_retained_cache_checkpoint(
    cache: *const RetainedCache,
    action: u8,
) -> Handle {
    with_scope(|scope| {
        let cache = unsafe { &*cache };
        cache.check_isolate(&scope)?;
        let mut checkpoint = cache.checkpoint.try_borrow_mut()?;
        match action {
            0 => *checkpoint = Some(cache.cache.try_borrow()?.clone()),
            1 => {
                *cache.cache.try_borrow_mut()? = checkpoint
                    .as_ref()
                    .ok_or_else(|| anyhow::anyhow!("No checkpoint"))?
                    .clone()
            }
            2 => *checkpoint = None,
            _ => bail!("Unknown checkpoint action"),
        }
        Ok(unsafe { (scope.0.Dart_Null)() })
    })
}

fn inspect_value(value: &CacheValue<DartScalar>, output: &DartOutput<'_>) -> Result<Handle> {
    match value {
        CacheValue::Scalar(scalar) => output.scalar(scalar),
        CacheValue::Ref(key) => {
            output.object(vec![("__ref".into(), output.keys.scope.write_string(key)?)])
        }
        CacheValue::List(items) => output.list(
            items
                .iter()
                .map(|item| inspect_value(item, output))
                .collect::<Result<_>>()?,
        ),
        CacheValue::Object(record) => output.object(
            record
                .iter()
                .map(|(key, value)| Ok((key.clone(), inspect_value(value, output)?)))
                .collect::<Result<_>>()?,
        ),
    }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn shalom_retained_cache_inspect(
    cache: *const RetainedCache,
    key: Handle,
    watch: i64,
    make_map: MapFactory,
) -> Handle {
    with_scope(|scope| {
        let cache = unsafe { &*cache };
        cache.check_isolate(&scope)?;
        let values = cache.cache.try_borrow()?;
        let output = DartOutput {
            keys: DartKeys::new(scope),
            make_map,
            freeze_list: None,
        };
        let scope = &output.keys.scope;
        if watch == -1 {
            return output.keys.scope.write(
                serde_json::json!({
                    "liveHandles": cache.counters.live.get(),
                "peakHandles": cache.counters.peak.get(),
                "allocatedHandles": cache.counters.allocated.get(),
                "entityMetadataUtf8Bytes": cache.counters.metadata_string_bytes.get(),
                    "generation": cache.runtime.cache_generation()
                }),
                make_map,
                0,
            );
        }
        if watch != 0 {
            let deps = cache.dependencies.borrow();
            return output.list(
                deps.get(&watch)
                    .into_iter()
                    .flatten()
                    .map(|key| scope.write_string(key))
                    .collect::<Result<_>>()?,
            );
        }
        if unsafe { (scope.0.Dart_IsNull)(key) } {
            return output.list(
                values
                    .keys()
                    .map(|key| scope.write_string(key))
                    .collect::<Result<_>>()?,
            );
        }
        match values.get(&scope.read_string(key)?) {
            None => Ok(unsafe { (scope.0.Dart_Null)() }),
            Some(record) => output.object(
                record
                    .iter()
                    .map(|(key, v)| Ok((key.clone(), inspect_value(v, &output)?)))
                    .collect::<Result<_>>()?,
            ),
        }
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn shalom_retained_cache_close(cache: *mut RetainedCache) {
    let api = API.get().expect("native JSON API initialized");
    let cache_ref = unsafe { &*cache };
    if cache_ref.check_isolate(&Scope(api)).is_ok() {
        drop(unsafe { Box::from_raw(cache) });
    }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn shalom_retained_cache_project(
    cache: *const RetainedCache,
    name: Handle,
    variables: Handle,
    make_map: MapFactory,
    watch: i64,
    anchor: Handle,
    freeze_list: Option<MapFactory>,
) -> Handle {
    with_scope(|scope| {
        let cache = unsafe { &*cache };
        cache.check_isolate(&scope)?;
        let name = scope.read_string(name)?;
        let anchor = if unsafe { (scope.0.Dart_IsNull)(anchor) } {
            None
        } else {
            Some(scope.read_string(anchor)?)
        };
        let variables = if anchor.is_none() {
            cache.key_variables(&scope, &name, variables)?
        } else {
            None
        };
        let null = unsafe { (scope.0.Dart_Null)() };
        let values = cache.cache.try_borrow()?;
        let output = DartOutput {
            keys: DartKeys::new(scope),
            make_map,
            freeze_list,
        };
        let result = cache.runtime.read_operation_from_cache(
            &values,
            &name,
            anchor.as_deref(),
            variables.as_ref(),
            output,
            Rc::clone(&cache.plans),
        )?;
        let complete = result.missing_refs.is_empty();
        if watch != 0 {
            let mut dependencies = result.used_refs;
            dependencies.extend(result.missing_refs);
            let mut tracker = cache.tracker.borrow_mut();
            let mut by_watch = cache.dependencies.borrow_mut();
            let old = by_watch.entry(watch).or_default();
            tracker.subscribe(dependencies.difference(old).cloned());
            tracker.unsubscribe(old.difference(&dependencies).cloned());
            *old = dependencies;
        }
        Ok(if complete { result.data } else { null })
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn shalom_retained_cache_unwatch(cache: *const RetainedCache, watch: i64) {
    let cache = unsafe { &*cache };
    if cache
        .check_isolate(&Scope(API.get().expect("initialized")))
        .is_ok()
        && let Some(deps) = cache.dependencies.borrow_mut().remove(&watch)
    {
        cache.tracker.borrow_mut().unsubscribe(deps);
    }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn shalom_retained_cache_sweep(cache: *const RetainedCache) -> Handle {
    with_scope(|scope| {
        let cache = unsafe { &*cache };
        cache.check_isolate(&scope)?;
        let active = cache.tracker.borrow_mut().active_keys();
        let evicted = collect_garbage(&mut *cache.cache.try_borrow_mut()?, &active);
        scope.checked(unsafe { (scope.0.Dart_NewInteger)(evicted.len().try_into()?) })
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn shalom_retained_cache_delete(
    cache: *const RetainedCache,
    id: Handle,
) -> Handle {
    with_scope(|scope| {
        let cache = unsafe { &*cache };
        cache.check_isolate(&scope)?;
        let id = scope.read_string(id)?;
        let removed = cache.cache.try_borrow_mut()?.delete(&id);
        match removed {
            None => Ok(unsafe { (scope.0.Dart_NewBoolean)(false) }),
            Some((changed, _)) => cache.affected(&scope, &changed),
        }
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn shalom_retained_cache_evict(
    cache: *const RetainedCache,
    name: Handle,
    variables: Handle,
) -> Handle {
    with_scope(|scope| {
        let cache = unsafe { &*cache };
        cache.check_isolate(&scope)?;
        let name = scope.read_string(name)?;
        let vars = cache.key_variables(&scope, &name, variables)?;
        let changed = cache.runtime.evict_from_cache(
            &mut *cache.cache.try_borrow_mut()?,
            &name,
            vars.as_ref(),
        )?;
        if changed.is_empty() {
            return Ok(unsafe { (scope.0.Dart_NewBoolean)(false) });
        }
        cache.affected(&scope, &changed)
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn shalom_retained_cache_document(
    cache: *const RetainedCache,
    name: Handle,
) -> Handle {
    with_scope(|scope| {
        let cache = unsafe { &*cache };
        cache.check_isolate(&scope)?;
        let op = cache.runtime.operation_by_name(&scope.read_string(name)?)?;
        let fields = [
            scope.write_string(&op.query)?,
            scope.write_string(&format!("{:?}", op.op_type()))?,
        ];
        let list = scope.checked(unsafe { (scope.0.Dart_NewList)(2) })?;
        for (index, field) in fields.into_iter().enumerate() {
            scope.checked(unsafe { (scope.0.Dart_ListSetAt)(list, index as isize, field) })?;
        }
        Ok(list)
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn shalom_retained_cache_commit(
    cache: *const RetainedCache,
    name: Handle,
    data: Handle,
    variables: Handle,
    lookup: LookupField,
    equals: ValueEquals,
    freeze: MapFactory,
    anchor: Handle,
    start: isize,
    end: isize,
    last: bool,
) -> Handle {
    with_scope(|scope| {
        let cache = unsafe { &*cache };
        cache.check_isolate(&scope)?;
        if start == -2 {
            cache.stage.borrow_mut().take();
            return Ok(unsafe { (scope.0.Dart_Null)() });
        }
        let name = scope.read_string(name)?;
        let anchor = if unsafe { (scope.0.Dart_IsNull)(anchor) } {
            None
        } else {
            Some(scope.read_string(anchor)?)
        };
        let variables = if anchor.is_none() {
            cache.key_variables(&scope, &name, variables)?
        } else {
            None
        };
        let api = API.get().expect("native JSON API initialized");
        let input = DartInput {
            keys: DartKeys::new(scope),
            api,
            equals,
            lookup,
            freeze,
            counters: &cache.counters,
        };
        let root = Cursor {
            input: &input,
            handle: data,
            depth: 0,
        };
        if start >= 0 {
            let mut slot = cache.stage.try_borrow_mut()?;
            if start == 0 {
                ensure!(slot.is_none(), "Another write is staged");
                *slot = Some(WriteStage {
                    cache: cache.cache.try_borrow()?.clone(),
                    changed: HashSet::new(),
                });
            }
            let stage = slot
                .as_mut()
                .ok_or_else(|| anyhow::anyhow!("No staged write"))?;
            let changes = cache.runtime.write_operation_window(
                &mut stage.cache,
                &name,
                variables.as_ref(),
                root,
                start.try_into()?..end.try_into()?,
                Rc::clone(&cache.plans),
            )?;
            stage.changed.extend(changes);
            if !last {
                return Ok(unsafe { (api.Dart_Null)() });
            }
            let stage = slot.take().expect("active stage");
            *cache.cache.try_borrow_mut()? = stage.cache;
            return cache.affected(&input.keys.scope, &stage.changed);
        }
        let mut values = cache.cache.try_borrow_mut()?;
        let changed = cache.runtime.write_operation_to_cache(
            &mut values,
            &name,
            anchor.as_deref(),
            variables.as_ref(),
            root,
            Rc::clone(&cache.plans),
        )?;
        cache.affected(&input.keys.scope, &changed)
    })
}
