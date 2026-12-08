use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::pin::Pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use parking_lot::Mutex;
use serde_json::{Map, Value, json};
use tokio::sync::{Notify, mpsc};
use tokio_stream::wrappers::UnboundedReceiverStream;
use tokio_stream::{Stream, StreamExt};

use shalom_core::context::SharedShalomGlobalContext;
use shalom_core::entrypoint::{parse_document, parse_schema, register_fragments_from_document};
use shalom_core::operation::context::{ExecutableContext, SharedOpCtx};
use shalom_core::operation::fragments::SharedFragmentContext;
use shalom_core::shalom_config::ShalomConfig;

use crate::background::{sleep, spawn};
use crate::cache::{CacheRecord, NormalizedCache, unlink_record_target};
use crate::execution::ExecutionEngine;
use crate::gc::{SubscriptionTracker, collect_garbage};
use crate::normalization::NormalizationResult;
use crate::read::CacheReader;
use crate::sansio_protocols::{
    GraphQLLink, GraphQLResponse, OperationType as LinkOperationType, Request,
};
use crate::selection::{field_cache_key, field_path_segment, resolve_object_selections};

// ---------------------------------------------------------------------------
// Public types
// ---------------------------------------------------------------------------

/// Runtime tuning knobs, configurable from Dart via `RuntimeConfigInput`.
#[derive(Debug, Clone)]
pub struct RuntimeConfig {
    /// How often the background sweep removes unreferenced cache entries. Must be nonzero.
    pub gc_interval: Duration,
    /// How long a cache key is kept alive (via a "fake" subscriber) after its
    /// last real subscriber unsubscribes, before it becomes eligible for GC.
    /// Zero means no grace period — the previous behaviour.
    pub retention_grace: Duration,
    /// Default delay before retrying an operation (query/mutation/subscription)
    /// after a transport error, when the operation didn't override it.
    /// `None` means auto-retry is off by default.
    pub default_retry_delay: Option<Duration>,
}

impl Default for RuntimeConfig {
    fn default() -> Self {
        Self {
            gc_interval: Duration::from_secs(2),
            retention_grace: Duration::ZERO,
            default_retry_delay: None,
        }
    }
}

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct RuntimeResponse {
    pub data: Value,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub operation_id: Option<String>,
}

/// Structured error from a subscription — either GraphQL-level errors or
/// a transport-layer error. Serializable for bridging to Dart.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub enum SubscriptionError {
    GraphQL {
        errors: Vec<Map<String, Value>>,
        #[serde(skip_serializing_if = "Option::is_none")]
        extensions: Option<Map<String, Value>>,
    },
    Transport {
        message: String,
        code: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        details: Option<Value>,
    },
}

impl std::fmt::Display for SubscriptionError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            SubscriptionError::GraphQL { errors, .. } => {
                write!(
                    f,
                    "GraphQL errors: {}",
                    serde_json::to_string(errors).unwrap_or_default()
                )
            }
            SubscriptionError::Transport { message, code, .. } => {
                write!(f, "Transport error {}: {}", code, message)
            }
        }
    }
}

impl std::error::Error for SubscriptionError {}

impl SubscriptionError {
    pub fn entity_deleted(anchor: &str) -> Self {
        let Value::Object(err) = json!({ "message": format!("entity deleted: {anchor}") }) else {
            unreachable!()
        };
        let Value::Object(ext) = json!({ "code": "ENTITY_DELETED" }) else {
            unreachable!()
        };
        Self::GraphQL {
            errors: vec![err],
            extensions: Some(ext),
        }
    }
}

/// An observed reference — identifies a fragment subscription by fragment name
/// and cache anchor (e.g. `"User:1"`).
#[derive(Debug, Clone)]
pub struct ObservedRef {
    pub observable_id: String,
    pub anchor: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExecutionPolicy {
    NetworkFirst,
    CacheFirst,
}

pub type RuntimeResponseStream =
    Pin<Box<dyn Stream<Item = Result<RuntimeResponse, SubscriptionError>> + Send>>;

/// Info about a single active subscription / observer.
#[derive(Debug, Clone)]
pub struct KeySubscriberInfo {
    pub id: u64,
    /// `"operation"` or `"fragment"`
    pub kind: String,
    pub name: String,
    /// For operation observers: `"query"`, `"mutation"`, or `"subscription"`.
    pub op_type: Option<String>,
    /// For fragment observers: the anchor cache key.
    pub anchor: Option<String>,
    /// Serialized JSON of the observer's variables, if any.
    pub variables_json: Option<String>,
    /// All cache keys this observer is currently watching.
    pub watched_keys: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct SubscriptionId(u64);

impl From<u64> for SubscriptionId {
    fn from(value: u64) -> Self {
        Self(value)
    }
}

impl From<SubscriptionId> for u64 {
    fn from(value: SubscriptionId) -> Self {
        value.0
    }
}

/// Opaque handle returned by `write_optimistic`; pass to `rollback_optimistic`
/// to undo the cache write.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct OptimisticWriteId(u64);

impl From<u64> for OptimisticWriteId {
    fn from(value: u64) -> Self {
        Self(value)
    }
}

impl From<OptimisticWriteId> for u64 {
    fn from(value: OptimisticWriteId) -> Self {
        value.0
    }
}

struct OptimisticWrite {
    /// Pre-write snapshot: top-level cache key → previous record (None = key was absent).
    snapshot: HashMap<String, Option<CacheRecord>>,
    /// The field-level ref keys that changed when this optimistic write was applied.
    /// Used as the `changed` set when notifying subscribers during rollback.
    changed_refs: HashSet<String>,
}

// ---------------------------------------------------------------------------
// Internal subscription state
// ---------------------------------------------------------------------------

struct SubscriptionState {
    target: SubscriptionTarget,
    variables: Option<Map<String, Value>>,
    keys: HashSet<String>,
    sender: mpsc::UnboundedSender<Result<RuntimeResponse, SubscriptionError>>,
    receiver: Option<mpsc::UnboundedReceiver<Result<RuntimeResponse, SubscriptionError>>>,
    /// Fired when this subscription is unsubscribed, so any in-flight network
    /// request driving it (see [`ShalomRuntime::execute_operation`]) can abort
    /// immediately instead of waiting on the next stream item.
    cancel: Arc<Notify>,
    /// Fired when this subscription's operation is evicted or requested to refetch,
    /// so the background network task can re-issue the request.
    refetch: Arc<Notify>,
    /// Whether this subscription has ever had a response pushed to it.
    ///
    /// Until the first emission, [`ShalomRuntime::notify_subscribers`] always
    /// includes this subscription regardless of whether the triggering write
    /// actually changed any of its watched keys. This guarantees a first
    /// delivery for subscriptions created under [`ExecutionPolicy::NetworkFirst`]
    /// (which, unlike `CacheFirst`, don't emit synchronously from the cache at
    /// creation time): if the network response happens to normalize to data
    /// identical to what's already cached, `changed` comes back empty and the
    /// key-diff filter alone would skip the subscriber forever, leaving it
    /// with no data and no error. After the first emission, only the normal
    /// diff-based filtering applies.
    ///
    /// Reset to `false` by [`ShalomRuntime::rebind_subscription`]'s fast path
    /// when the anchor changes, since the subscription hasn't delivered data
    /// for the new anchor yet.
    has_emitted: bool,
    /// Whether the most recent response was an error rather than cached data.
    last_result_was_error: bool,
}

#[derive(Clone)]
pub(crate) enum SubscriptionTarget {
    Operation(SharedOpCtx),
    Fragment {
        fragment: SharedFragmentContext,
        anchor: String,
    },
}

type AffectedSubscription = (
    SubscriptionId,
    SubscriptionTarget,
    Option<Map<String, Value>>,
);

#[derive(Default)]
struct SubscriptionManager {
    next_id: u64,
    subscriptions: HashMap<SubscriptionId, SubscriptionState>,
    subscriptions_by_key: HashMap<String, HashSet<SubscriptionId>>,
    unfiltered_subscriptions: HashSet<SubscriptionId>,
}

impl SubscriptionManager {
    fn insert(&mut self, id: SubscriptionId, state: SubscriptionState) {
        self.subscriptions.insert(id, state);
        self.index(id);
    }

    fn remove(&mut self, id: &SubscriptionId) -> Option<SubscriptionState> {
        let state = self.subscriptions.remove(id)?;
        self.unindex(*id, &state.keys);
        Some(state)
    }

    fn clear(&mut self) -> Vec<SubscriptionState> {
        self.subscriptions_by_key.clear();
        self.unfiltered_subscriptions.clear();
        self.subscriptions.drain().map(|(_, state)| state).collect()
    }

    fn reindex(&mut self, id: SubscriptionId, old_keys: &HashSet<String>) {
        self.unindex(id, old_keys);
        self.index(id);
    }

    fn index(&mut self, id: SubscriptionId) {
        let Some(state) = self.subscriptions.get(&id) else {
            return;
        };
        let keys: Vec<_> = state.keys.iter().cloned().collect();
        let unfiltered = !state.has_emitted || state.keys.is_empty();
        for key in keys {
            self.subscriptions_by_key.entry(key).or_default().insert(id);
        }
        if unfiltered {
            self.unfiltered_subscriptions.insert(id);
        }
    }

    fn unindex(&mut self, id: SubscriptionId, keys: &HashSet<String>) {
        for key in keys {
            if let Some(ids) = self.subscriptions_by_key.get_mut(key) {
                ids.remove(&id);
                if ids.is_empty() {
                    self.subscriptions_by_key.remove(key);
                }
            }
        }
        self.unfiltered_subscriptions.remove(&id);
    }

    fn affected(&self, changed: &HashSet<String>) -> Vec<AffectedSubscription> {
        let mut ids = self.unfiltered_subscriptions.clone();
        for key in changed {
            if let Some(watching) = self.subscriptions_by_key.get(key) {
                ids.extend(watching);
            }
        }
        ids.into_iter()
            .filter_map(|id| {
                self.subscriptions
                    .get(&id)
                    .map(|state| (id, state.target.clone(), state.variables.clone()))
            })
            .collect()
    }
}

// ---------------------------------------------------------------------------
// ShalomRuntime
// ---------------------------------------------------------------------------

#[derive(Clone)]
pub struct ShalomRuntime {
    engine: ExecutionEngine,
    cache_generation: Arc<AtomicU64>,
    subscriptions: Arc<Mutex<SubscriptionManager>>,
    subscription_tracker: Arc<Mutex<SubscriptionTracker>>,
    /// Variables remembered for each named operation (used to re-read on cache update).
    operation_vars: Arc<Mutex<HashMap<String, Map<String, Value>>>>,
    /// Pending optimistic writes keyed by their ID.
    optimistic_writes: Arc<Mutex<HashMap<OptimisticWriteId, OptimisticWrite>>>,
    /// Monotonic counter for generating `OptimisticWriteId`s.
    next_optimistic_id: Arc<AtomicU64>,
    /// Default retry delay for operations that don't override it. See
    /// [`RuntimeConfig::default_retry_delay`].
    default_retry_delay: Option<Duration>,
}

impl ShalomRuntime {
    pub fn new(global_ctx: SharedShalomGlobalContext) -> Self {
        let cache = Arc::new(Mutex::new(NormalizedCache::new()));
        Self::with_cache(global_ctx, cache)
    }

    pub fn init(
        schema_sdl: &str,
        fragments: Vec<String>,
        config: RuntimeConfig,
    ) -> anyhow::Result<Self> {
        anyhow::ensure!(!config.gc_interval.is_zero(), "gc_interval must be nonzero");
        let schema_ctx = parse_schema(schema_sdl)?;
        let shalom_config = ShalomConfig::default();
        let global_ctx = shalom_core::context::ShalomGlobalContext::new(
            schema_ctx,
            shalom_config,
            PathBuf::from("schema.graphql"),
        );

        for (idx, fragment) in fragments.into_iter().enumerate() {
            let path = PathBuf::from(format!("fragment_{idx}.graphql"));
            register_fragments_from_document(&global_ctx, &fragment, &path, true)?;
        }

        let cache = Arc::new(Mutex::new(NormalizedCache::new()));
        let runtime = Self::with_cache_and_config(global_ctx, cache.clone(), &config);
        let cache = Arc::downgrade(&cache);
        let tracker = Arc::downgrade(&runtime.subscription_tracker);
        let sweep = move || {
            let (Some(cache), Some(tracker)) = (cache.upgrade(), tracker.upgrade()) else {
                return false;
            };
            let active_keys = tracker.lock().active_keys();
            collect_garbage(&mut cache.lock(), &active_keys);
            true
        };
        let gc_interval = config.gc_interval;

        // Init is synchronous and can run outside a Tokio runtime.
        #[cfg(not(target_arch = "wasm32"))]
        std::thread::spawn(move || {
            loop {
                std::thread::sleep(gc_interval);
                if !sweep() {
                    break;
                }
            }
        });
        #[cfg(target_arch = "wasm32")]
        spawn(async move {
            loop {
                sleep(gc_interval).await;
                if !sweep() {
                    break;
                }
            }
        });

        Ok(runtime)
    }

    pub fn with_cache(
        global_ctx: SharedShalomGlobalContext,
        cache: Arc<Mutex<NormalizedCache>>,
    ) -> Self {
        Self::with_cache_and_config(global_ctx, cache, &RuntimeConfig::default())
    }

    pub fn with_cache_and_config(
        global_ctx: SharedShalomGlobalContext,
        cache: Arc<Mutex<NormalizedCache>>,
        config: &RuntimeConfig,
    ) -> Self {
        let engine = ExecutionEngine::new(global_ctx, cache);
        Self {
            engine,
            cache_generation: Arc::default(),
            subscriptions: Arc::new(Mutex::new(SubscriptionManager::default())),
            subscription_tracker: Arc::new(Mutex::new(SubscriptionTracker::new(
                config.retention_grace,
            ))),
            operation_vars: Arc::new(Mutex::new(HashMap::new())),
            default_retry_delay: config.default_retry_delay,
            optimistic_writes: Arc::new(Mutex::new(HashMap::new())),
            next_optimistic_id: Arc::new(AtomicU64::new(0)),
        }
    }

    pub fn cache(&self) -> Arc<Mutex<NormalizedCache>> {
        self.engine.cache()
    }

    // -----------------------------------------------------------------------
    // Registration
    // -----------------------------------------------------------------------

    /// Pre-register an operation SDL by name. Must be called before `request`.
    pub fn register_operation(&self, document: &str) -> anyhow::Result<SharedOpCtx> {
        let path = PathBuf::from("registered.graphql");
        let ctx = self.engine.global_ctx();
        let fragments = ctx.fragments();
        register_fragments_from_document(&ctx, document, &path, true)?;
        let replaced_fragment = fragments.into_iter().any(|(name, old)| {
            ctx.get_fragment(&name)
                .is_some_and(|new| !Arc::ptr_eq(&old, &new))
        });
        if replaced_fragment {
            self.invalidate_cache();
        }
        let operations = parse_document(&self.engine.global_ctx(), document, &path)?;
        if operations.is_empty() {
            return Err(anyhow::anyhow!("no operations found in document"));
        }
        let is_overwrite = operations
            .keys()
            .any(|name| self.engine.global_ctx().operation_exists(name));
        let mut result = None;
        for (name, op_ctx) in &operations {
            self.engine
                .global_ctx()
                .register_operations(std::iter::once((name.clone(), op_ctx.clone())).collect());
            result = Some(op_ctx.clone());
        }
        if is_overwrite && !replaced_fragment {
            self.invalidate_cache();
        }
        result.ok_or_else(|| anyhow::anyhow!("no operations registered"))
    }

    /// Pre-register a fragment SDL by name. Must be called before `observe_fragment`.
    pub fn register_fragment(&self, document: &str) -> anyhow::Result<()> {
        let path = PathBuf::from("registered_fragment.graphql");
        let is_overwrite = is_fragment_overwrite(&self.engine.global_ctx(), document);
        register_fragments_from_document(&self.engine.global_ctx(), document, &path, true)?;
        if is_overwrite {
            self.invalidate_cache();
        }
        Ok(())
    }

    /// Replace the GraphQL schema with a freshly parsed one.
    ///
    /// Clears all registered operations and fragments (they will be re-registered
    /// by the hot-reload `registerShalomDefinitions` call that follows) and
    /// invalidates the cache so widgets restart with fresh data.
    pub fn reload_schema(&self, schema_sdl: &str) -> anyhow::Result<()> {
        let new_schema_ctx = parse_schema(schema_sdl)?;
        let config = shalom_core::shalom_config::ShalomConfig::default();
        let new_global_ctx = shalom_core::context::ShalomGlobalContext::new(
            new_schema_ctx,
            config,
            std::path::PathBuf::from("schema.graphql"),
        );
        self.engine.replace_global_ctx(new_global_ctx);
        self.invalidate_cache();
        Ok(())
    }

    /// Clear the normalized cache and close all active subscriptions.
    ///
    /// Dropping each `SubscriptionState` drops its sender, which closes the
    /// unbounded channel. The Dart side's `onDone` fires, and generated widgets
    /// call `_subscribe()` again to restart with fresh data.
    pub fn invalidate_cache(&self) {
        self.cache_generation.fetch_add(1, Ordering::Relaxed);
        self.cache().lock().clear();
        let removed: Vec<SubscriptionState> = {
            let mut manager = self.subscriptions.lock();
            manager.clear()
        };
        self.subscription_tracker.lock().clear();
        for state in &removed {
            state.cancel.notify_one();
        }
        drop(removed);
    }

    pub fn cache_generation(&self) -> u64 {
        self.cache_generation.load(Ordering::Relaxed)
    }

    // -----------------------------------------------------------------------
    // Subscriptions — widget API
    // -----------------------------------------------------------------------

    /// Create a cache subscription for a pre-registered operation, trigger the
    /// network request through `link`, and normalise each response as it
    /// arrives.
    ///
    /// If the link reports a [`crate::sansio_protocols::GraphQLResponse::TransportError`],
    /// the error is pushed to the subscription (so the caller sees it
    /// immediately) and, if `retry_delay` is set, the whole request is
    /// re-issued (a fresh `link.execute` call) after the delay — as long as
    /// the subscription hasn't been unsubscribed in the meantime. A
    /// GraphQL-level error or a normalization failure is terminal: retrying
    /// the same request/data wouldn't change the outcome.
    ///
    /// If the link's stream ends cleanly (no transport error — typically a
    /// one-shot query/mutation over HTTP) and `refetch_interval` is set, the
    /// request is re-issued after the interval, as long as the subscription
    /// is still observed. This is a plain polling refetch, independent of any
    /// error handling; it's only meaningful for queries.
    pub fn execute_operation(
        &self,
        op_ctx: SharedOpCtx,
        variables: Option<Map<String, Value>>,
        execution_policy: ExecutionPolicy,
        link: Arc<dyn GraphQLLink>,
        retry_delay: Option<Duration>,
        refetch_interval: Option<Duration>,
    ) -> SubscriptionId {
        let sub_id =
            self.create_operation_subscription(op_ctx.clone(), variables.clone(), execution_policy);

        // Cancellation signal: fired by `unsubscribe` so this task can abort an
        // in-flight `stream.next()` (or a pending retry sleep) immediately,
        // rather than only noticing at the next stream item / after the delay.
        let Some(cancel) = self.subscription_cancel_signal(&sub_id) else {
            // Already unsubscribed before the task even got a chance to run.
            return sub_id;
        };
        let Some(refetch) = self.subscription_refetch_signal(&sub_id) else {
            return sub_id;
        };

        let runtime = self.clone();
        spawn(async move {
            let request = Request {
                query: op_ctx.query.clone(),
                variables: variables.clone().unwrap_or_default(),
                operation_name: op_ctx.get_operation_name().to_string(),
                operation_type: to_link_op_type(op_ctx.op_type()),
                headers: None,
            };

            loop {
                // Don't dispatch a request for an already-unsubscribed subscription.
                if !runtime.subscription_exists(&sub_id) {
                    return;
                }
                let mut stream = link.execute(request.clone());
                let mut transport_failed = false;
                let mut terminal_error = false;

                loop {
                    let response = tokio::select! {
                        biased;
                        _ = cancel.notified() => return,
                        item = stream.next() => match item {
                            Some(response) => response,
                            None => break,
                        },
                    };

                    // Cancelled while the response was in flight: drop it rather
                    // than normalizing stale data into the cache.
                    if !runtime.subscription_exists(&sub_id) {
                        return;
                    }
                    match response {
                        GraphQLResponse::Data { data, .. } => {
                            if let Err(e) =
                                runtime.normalize(&op_ctx, Value::Object(data), variables.as_ref())
                            {
                                runtime.push_subscription_error(
                                    sub_id,
                                    SubscriptionError::Transport {
                                        message: e.to_string(),
                                        code: "NORMALIZATION_ERROR".into(),
                                        details: None,
                                    },
                                );
                                terminal_error = true;
                                break;
                            }
                            runtime.recover_subscription_after_success(
                                sub_id,
                                &op_ctx,
                                variables.as_ref(),
                            );
                        }
                        GraphQLResponse::Error { errors, extensions } => {
                            runtime.push_subscription_error(
                                sub_id,
                                SubscriptionError::GraphQL { errors, extensions },
                            );
                            terminal_error = true;
                            break;
                        }
                        GraphQLResponse::TransportError(err) => {
                            runtime.push_subscription_error(
                                sub_id,
                                SubscriptionError::Transport {
                                    message: err.message,
                                    code: err.code,
                                    details: err.details,
                                },
                            );
                            transport_failed = true;
                            break;
                        }
                    }
                }

                if !runtime.subscription_exists(&sub_id) {
                    return;
                }

                let delay = if transport_failed {
                    retry_delay
                } else if terminal_error {
                    None
                } else {
                    refetch_interval
                };

                // Exit if there is no timer to wait on and this isn't a query (e.g. a
                // completed subscription/mutation). Queries stay parked on `refetch`
                // even after an error, so `evict_operation` can still re-issue them.
                if delay.is_none()
                    && !matches!(
                        op_ctx.op_type(),
                        shalom_core::operation::types::OperationType::Query
                    )
                {
                    return;
                }

                if let Some(d) = delay {
                    tokio::select! {
                        biased;
                        _ = cancel.notified() => return,
                        _ = refetch.notified() => {}
                        _ = sleep(d) => {}
                    }
                } else {
                    tokio::select! {
                        biased;
                        _ = cancel.notified() => return,
                        _ = refetch.notified() => {}
                    }
                }

                if !runtime.subscription_exists(&sub_id) {
                    return;
                }
            }
        });

        sub_id
    }

    /// Execute a mutation exactly once and return its result directly,
    /// without registering a reactive cache subscription.
    ///
    /// Unlike [`Self::execute_operation`], this never goes through
    /// `self.subscriptions` / `notify_subscribers`, so it can't race against
    /// an unrelated concurrent cache write (or an optimistic write) that
    /// would otherwise resolve a subscriber with stale data before this
    /// mutation's own network response has arrived.
    ///
    /// A transport error is retried (a fresh `link.execute` call) after
    /// `retry_delay`, if set; a GraphQL-level error or a normalization
    /// failure is terminal. Success writes the response into the shared
    /// entity cache (via `normalize`), which still notifies any *other*
    /// reactive subscriptions watching the same entities.
    pub async fn execute_mutation(
        &self,
        op_ctx: SharedOpCtx,
        variables: Option<Map<String, Value>>,
        link: Arc<dyn GraphQLLink>,
        retry_delay: Option<Duration>,
    ) -> Result<RuntimeResponse, SubscriptionError> {
        let request = Request {
            query: op_ctx.query.clone(),
            variables: variables.clone().unwrap_or_default(),
            operation_name: op_ctx.get_operation_name().to_string(),
            operation_type: to_link_op_type(op_ctx.op_type()),
            headers: None,
        };

        loop {
            let mut stream = link.execute(request.clone());
            match stream.next().await {
                Some(GraphQLResponse::Data { data, .. }) => {
                    let result = self
                        .normalize(&op_ctx, Value::Object(data), variables.as_ref())
                        .map_err(|e| SubscriptionError::Transport {
                            message: e.to_string(),
                            code: "NORMALIZATION_ERROR".into(),
                            details: None,
                        })?;
                    return Ok(RuntimeResponse {
                        data: result.data,
                        operation_id: Some(op_ctx.get_operation_name().to_string()),
                    });
                }
                Some(GraphQLResponse::Error { errors, extensions }) => {
                    return Err(SubscriptionError::GraphQL { errors, extensions });
                }
                Some(GraphQLResponse::TransportError(err)) => {
                    let Some(wait) = retry_delay else {
                        return Err(SubscriptionError::Transport {
                            message: err.message,
                            code: err.code,
                            details: err.details,
                        });
                    };
                    sleep(wait).await;
                    continue;
                }
                None => {
                    return Err(SubscriptionError::Transport {
                        message: "mutation link stream ended without a response".into(),
                        code: "EMPTY_RESPONSE".into(),
                        details: None,
                    });
                }
            }
        }
    }

    /// Create a cache subscription for a pre-registered operation and return
    /// its ID. The caller (FRB layer) is responsible for also triggering the
    /// network request via the host link.
    pub fn create_operation_subscription(
        &self,
        op_ctx: SharedOpCtx,
        variables: Option<Map<String, Value>>,
        execution_policy: ExecutionPolicy,
    ) -> SubscriptionId {
        log::debug!("executing operation: {}", op_ctx.get_operation_name());
        self.remember_operation_vars(&op_ctx, variables.as_ref());
        let initial = self.read_result_op(&op_ctx, variables.as_ref()).ok();
        let refs = initial
            .as_ref()
            .map(subscription_refs_for_result)
            .unwrap_or_default();
        let op_name = op_ctx.get_operation_name().to_string();
        let id = self.subscribe_with_target(SubscriptionTarget::Operation(op_ctx), variables, refs);

        if execution_policy == ExecutionPolicy::CacheFirst
            && let Some(initial) = initial
            && initial.missing_refs.is_empty()
        {
            let response = RuntimeResponse {
                data: initial.data,
                operation_id: Some(op_name),
            };
            let mut manager = self.subscriptions.lock();
            self.send_or_remove(&mut manager, id, Ok(response));
        }

        id
    }

    /// Create a cache subscription for a pre-registered fragment at a specific
    /// cache anchor. Emits the current cached value immediately if available.
    pub fn observe_fragment(&self, observed_ref: ObservedRef) -> anyhow::Result<SubscriptionId> {
        let fragment = self
            .engine
            .global_ctx()
            .get_fragment(&observed_ref.observable_id)
            .ok_or_else(|| {
                anyhow::anyhow!("fragment '{}' not found", observed_ref.observable_id)
            })?;

        let anchor = observed_ref.anchor.clone();
        let refs = self
            .read_result_fragment(&fragment, &anchor)
            .map(|r| r.used_refs)
            .unwrap_or_default();

        let sub_id = self.subscribe_with_target(
            SubscriptionTarget::Fragment {
                fragment: fragment.clone(),
                anchor: anchor.clone(),
            },
            None,
            refs,
        );

        // Emit current cached value immediately if the cache already has data.
        // Skip if data is null — cache is empty, widget will wait for the next network push.
        if let Ok(result) = self.read_result_fragment(&fragment, &anchor)
            && result.data != serde_json::Value::Null
            && result.missing_refs.is_empty()
        {
            let response = RuntimeResponse {
                data: result.data,
                operation_id: Some(fragment.get_fragment_name().to_string()),
            };
            let mut manager = self.subscriptions.lock();
            self.send_or_remove(&mut manager, sub_id, Ok(response));
        }

        Ok(sub_id)
    }

    /// Rebind an existing fragment subscription to a new `ObservedRef`.
    ///
    /// - Same `observable_id`: fast anchor swap — increments new refs before
    ///   decrementing old ones (no zero-refcount window), then pushes current
    ///   cached value. Returns the SAME subscription ID so the stream stays alive.
    /// - Different `observable_id`: full teardown + new subscription. Returns a
    ///   NEW subscription ID; the Dart side must reconnect `listenSubscription`.
    pub fn rebind_subscription(
        &self,
        id: SubscriptionId,
        new_ref: ObservedRef,
    ) -> anyhow::Result<SubscriptionId> {
        // Snapshot current subscription info under the lock.
        let (old_observable_id, _old_anchor, old_keys) = {
            let manager = self.subscriptions.lock();
            let state = manager
                .subscriptions
                .get(&id)
                .ok_or_else(|| anyhow::anyhow!("subscription {id:?} not found"))?;
            match &state.target {
                SubscriptionTarget::Fragment { fragment, anchor } => (
                    fragment.get_fragment_name().to_string(),
                    anchor.clone(),
                    state.keys.clone(),
                ),
                SubscriptionTarget::Operation(_) => {
                    return Err(anyhow::anyhow!(
                        "rebind_subscription is only valid for fragment subscriptions"
                    ));
                }
            }
        };

        if old_observable_id == new_ref.observable_id {
            // ---- Fast path: same fragment shape, only the anchor changes ----

            let fragment = self
                .engine
                .global_ctx()
                .get_fragment(&new_ref.observable_id)
                .ok_or_else(|| anyhow::anyhow!("fragment '{}' not found", new_ref.observable_id))?;
            let new_anchor = new_ref.anchor.clone();

            let new_keys = self
                .read_result_fragment(&fragment, &new_anchor)
                .map(|r| r.used_refs)
                .unwrap_or_default();

            // 1. Increment new refs FIRST — no zero-window for shared keys.
            self.subscription_tracker.lock().subscribe(new_keys.clone());

            // 2. Swap the subscription state.
            {
                let mut manager = self.subscriptions.lock();
                match manager.subscriptions.get_mut(&id) {
                    Some(state) => {
                        state.target = SubscriptionTarget::Fragment {
                            fragment: fragment.clone(),
                            anchor: new_anchor.clone(),
                        };
                        state.keys = new_keys;
                        state.has_emitted = false;
                    }
                    None => {
                        // Subscription was cancelled between the snapshot and now.
                        self.subscription_tracker.lock().unsubscribe(new_keys);
                        return Err(anyhow::anyhow!(
                            "subscription {id:?} cancelled during rebind"
                        ));
                    }
                }
                manager.reindex(id, &old_keys);
            };

            // 3. Decrement old refs SECOND.
            self.subscription_tracker.lock().unsubscribe(old_keys);

            // 4. Push current value for the new anchor.
            if let Ok(result) = self.read_result_fragment(&fragment, &new_anchor)
                && result.data != serde_json::Value::Null
                && result.missing_refs.is_empty()
            {
                let response = RuntimeResponse {
                    data: result.data,
                    operation_id: Some(fragment.get_fragment_name().to_string()),
                };
                let mut manager = self.subscriptions.lock();
                self.send_or_remove(&mut manager, id, Ok(response));
            }

            Ok(id)
        } else {
            // ---- Slow path: different fragment type, full teardown + rebuild ----
            self.unsubscribe(&id);
            self.observe_fragment(new_ref)
        }
    }

    // -----------------------------------------------------------------------
    // Normalization (called by the FRB request task)
    // -----------------------------------------------------------------------

    pub fn normalize(
        &self,
        op_ctx: &SharedOpCtx,
        data: Value,
        variables: Option<&Map<String, Value>>,
    ) -> anyhow::Result<NormalizationResult> {
        self.remember_operation_vars(op_ctx, variables);
        let result = self.engine.normalize_response(op_ctx, data, variables)?;
        self.notify_subscribers(&result.changed)?;
        Ok(result)
    }

    // -----------------------------------------------------------------------
    // Optimistic writes
    // -----------------------------------------------------------------------

    /// Write `data` to the cache as an optimistic response for the mutation
    /// named `op_name`.  Snapshots every top-level cache key before writing so
    /// the change can be undone with `rollback_optimistic`.  Notifies all
    /// affected subscribers immediately so the UI updates before the network
    /// response arrives.
    pub fn write_optimistic(
        &self,
        op_name: &str,
        data: Value,
    ) -> anyhow::Result<OptimisticWriteId> {
        let op_ctx = self.operation_by_name(op_name)?;
        let result = self
            .engine
            .normalize_response_with_snapshot(&op_ctx, data, None)?;
        let id = OptimisticWriteId(self.next_optimistic_id.fetch_add(1, Ordering::Relaxed));
        self.optimistic_writes.lock().insert(
            id,
            OptimisticWrite {
                snapshot: result.snapshot,
                changed_refs: result.changed.clone(),
            },
        );
        self.notify_subscribers(&result.changed)?;
        Ok(id)
    }

    /// Undo a previous `write_optimistic` call: restores all snapshotted cache
    /// keys to their pre-write values and notifies affected subscribers.
    /// No-op if `id` is not found (already rolled back or never written).
    pub fn rollback_optimistic(&self, id: OptimisticWriteId) -> anyhow::Result<()> {
        let write = match self.optimistic_writes.lock().remove(&id) {
            Some(w) => w,
            None => return Ok(()),
        };
        {
            let cache = self.cache();
            let mut cache = cache.lock();
            for (key, maybe_record) in write.snapshot {
                match maybe_record {
                    Some(record) => cache.insert(key, record),
                    None => {
                        cache.remove(&key);
                    }
                }
            }
        }
        self.notify_subscribers(&write.changed_refs)?;
        Ok(())
    }

    // -----------------------------------------------------------------------
    // Subscription lifecycle
    // -----------------------------------------------------------------------

    /// The default retry delay configured via [`RuntimeConfig::default_retry_delay`].
    pub fn default_retry_delay(&self) -> Option<Duration> {
        self.default_retry_delay
    }

    /// Whether a subscription is still active (i.e. hasn't been [`unsubscribe`]d).
    pub fn subscription_exists(&self, id: &SubscriptionId) -> bool {
        self.subscriptions.lock().subscriptions.contains_key(id)
    }

    pub fn unsubscribe(&self, id: &SubscriptionId) {
        let removed = {
            let mut manager = self.subscriptions.lock();
            manager.remove(id)
        };
        if let Some(state) = removed {
            // Wake any in-flight network request driving this subscription
            // (see `execute_operation`) so it aborts immediately instead of
            // waiting on the next stream item. `notify_one` stores a permit if
            // the task isn't waiting yet, so the cancellation isn't lost.
            state.cancel.notify_one();
            self.subscription_tracker.lock().unsubscribe(state.keys);
        }
    }

    pub fn collect_garbage(&self) -> Vec<String> {
        let active_keys = self.subscription_tracker.lock().active_keys();
        let cache = self.cache();
        let mut cache = cache.lock();
        collect_garbage(&mut cache, &active_keys)
    }

    pub fn subscription_stream(
        &self,
        id: &SubscriptionId,
    ) -> anyhow::Result<RuntimeResponseStream> {
        let receiver = {
            let mut manager = self.subscriptions.lock();
            manager
                .subscriptions
                .get_mut(id)
                .and_then(|state| state.receiver.take())
                .ok_or_else(|| {
                    anyhow::anyhow!("subscription {id:?} not found or already streaming")
                })?
        };
        Ok(Box::pin(UnboundedReceiverStream::new(receiver)))
    }

    /// Push a subscription error to a subscription so the Dart side sees it.
    pub fn push_subscription_error(&self, id: SubscriptionId, err: SubscriptionError) {
        let mut manager = self.subscriptions.lock();
        self.send_or_remove(&mut manager, id, Err(err));
    }

    /// Clear this operation's last error even if its successful response did
    /// not change the cache. Healthy observers still use normal key filtering.
    fn recover_subscription_after_success(
        &self,
        id: SubscriptionId,
        op_ctx: &SharedOpCtx,
        variables: Option<&Map<String, Value>>,
    ) {
        if !self
            .subscriptions
            .lock()
            .subscriptions
            .get(&id)
            .is_some_and(|state| state.last_result_was_error)
        {
            return;
        }
        let Ok(result) = self.read_result_op(op_ctx, variables) else {
            return;
        };
        if !result.missing_refs.is_empty() {
            return;
        }
        let mut manager = self.subscriptions.lock();
        if manager
            .subscriptions
            .get(&id)
            .is_some_and(|state| state.last_result_was_error)
        {
            self.send_or_remove(
                &mut manager,
                id,
                Ok(RuntimeResponse {
                    data: result.data,
                    operation_id: Some(op_ctx.get_operation_name().to_string()),
                }),
            );
        }
    }

    // -----------------------------------------------------------------------
    // Debug / inspection helpers (pub for the FRB layer)
    // -----------------------------------------------------------------------

    /// Returns a map of cache-key → active subscriber count.
    pub fn subscription_counts(&self) -> HashMap<String, usize> {
        self.subscription_tracker.lock().counts().clone()
    }

    /// Returns info about every active observer that watches [key].
    pub fn key_subscribers(&self, key: &str) -> Vec<KeySubscriberInfo> {
        let manager = self.subscriptions.lock();
        let ids = manager.subscriptions_by_key.get(key);
        Self::build_observer_list(
            ids.into_iter()
                .flatten()
                .filter_map(|id| manager.subscriptions.get_key_value(id)),
        )
    }

    /// Returns info about every active observer, regardless of which keys it watches.
    pub fn all_observers(&self) -> Vec<KeySubscriberInfo> {
        let manager = self.subscriptions.lock();
        Self::build_observer_list(manager.subscriptions.iter())
    }

    fn build_observer_list<'a>(
        iter: impl Iterator<Item = (&'a SubscriptionId, &'a SubscriptionState)>,
    ) -> Vec<KeySubscriberInfo> {
        iter.map(|(id, state)| {
            let (kind, name, op_type, anchor) = match &state.target {
                SubscriptionTarget::Operation(op_ctx) => {
                    let op_type = match op_ctx.op_type() {
                        shalom_core::operation::types::OperationType::Query => "query",
                        shalom_core::operation::types::OperationType::Mutation => "mutation",
                        shalom_core::operation::types::OperationType::Subscription => {
                            "subscription"
                        }
                    };
                    (
                        "operation",
                        op_ctx.get_operation_name().to_string(),
                        Some(op_type.to_string()),
                        None,
                    )
                }
                SubscriptionTarget::Fragment { fragment, anchor } => (
                    "fragment",
                    fragment.get_fragment_name().to_string(),
                    None,
                    Some(anchor.clone()),
                ),
            };
            let variables_json = state
                .variables
                .as_ref()
                .and_then(|v| serde_json::to_string(v).ok());
            let watched_keys = {
                let mut keys: Vec<String> = state.keys.iter().cloned().collect();
                keys.sort();
                keys
            };
            KeySubscriberInfo {
                id: id.0,
                kind: kind.to_string(),
                name,
                op_type,
                anchor,
                variables_json,
                watched_keys,
            }
        })
        .collect()
    }

    // -----------------------------------------------------------------------
    // Cache read helpers (pub for the FRB layer)
    // -----------------------------------------------------------------------

    pub fn read_from_cache(
        &self,
        op_ctx: &SharedOpCtx,
        variables: Option<&Map<String, Value>>,
    ) -> anyhow::Result<RuntimeResponse> {
        let result = self.read_result_op(op_ctx, variables)?;
        Ok(RuntimeResponse {
            data: result.data,
            operation_id: Some(op_ctx.get_operation_name().to_string()),
        })
    }

    /// Read the cache for a named operation. Returns `None` when data is absent
    /// or incomplete (missing refs), so callers don't need to handle partial reads.
    pub fn try_read_operation(
        &self,
        op_name: &str,
        variables: Option<&Map<String, Value>>,
    ) -> anyhow::Result<Option<Value>> {
        let op_ctx = self.operation_by_name(op_name)?;
        let result = self.read_result_op(&op_ctx, variables)?;
        if result.missing_refs.is_empty() {
            Ok(Some(result.data))
        } else {
            Ok(None)
        }
    }

    /// Read a caller-owned cache using this runtime's registered operation.
    /// The caller controls the lifetime and threading of its scalar storage.
    pub fn read_operation_from_cache<S, O>(
        &self,
        cache: &NormalizedCache<S>,
        op_name: &str,
        anchor: Option<&str>,
        variables: Option<&Map<String, Value>>,
        output: O,
        plans: std::rc::Rc<crate::selection::SelectionPlans>,
    ) -> anyhow::Result<crate::read::ReadResult<O::Value>>
    where
        S: crate::json_value::CacheScalar,
        O: crate::json_value::JsonOutput<S>,
    {
        let reader = CacheReader::with_output(self.engine.global_ctx(), cache, variables, output)
            .with_plans(plans);
        match anchor {
            Some(key) => reader.read_fragment(&self.fragment_by_name(op_name)?, key),
            None => reader.read_operation(&self.operation_by_name(op_name)?),
        }
    }

    /// Normalize into a caller-owned cache without building a response tree.
    pub fn write_operation_to_cache<I: crate::json_value::JsonInput>(
        &self,
        cache: &mut NormalizedCache<I::Scalar>,
        op_name: &str,
        anchor: Option<&str>,
        variables: Option<&Map<String, Value>>,
        input: I,
        plans: std::rc::Rc<crate::selection::SelectionPlans>,
    ) -> anyhow::Result<HashSet<String>> {
        let ctx = self.engine.global_ctx();
        let (root, selections) = if let Some(key) = anchor {
            let fragment = self.fragment_by_name(op_name)?;
            (key, resolve_object_selections(fragment.get_root(), &ctx))
        } else {
            let op = self.operation_by_name(op_name)?;
            (
                crate::normalization::operation_root(&op),
                resolve_object_selections(op.get_root(), &ctx),
            )
        };
        crate::normalization::Normalizer::write_input(
            ctx, cache, variables, root, selections, input, plans,
        )
    }

    /// Normalize one absolute list window into an unpublished staging cache.
    pub fn write_operation_window<I: crate::json_value::JsonInput>(
        &self,
        cache: &mut NormalizedCache<I::Scalar>,
        name: &str,
        variables: Option<&Map<String, Value>>,
        input: I,
        range: std::ops::Range<usize>,
        plans: std::rc::Rc<crate::selection::SelectionPlans>,
    ) -> anyhow::Result<HashSet<String>> {
        crate::normalization::Normalizer::write_window(
            self.engine.global_ctx(),
            cache,
            variables,
            &self.operation_by_name(name)?,
            input,
            range,
            plans,
        )
    }

    /// Normalize [data] into the cache for [op_name] and notify all affected
    /// subscribers.  Unlike `write_optimistic`, this write is permanent and
    /// cannot be rolled back.
    pub fn write_operation(
        &self,
        op_name: &str,
        data: Value,
        variables: Option<&Map<String, Value>>,
    ) -> anyhow::Result<()> {
        let op_ctx = self.operation_by_name(op_name)?;
        let data = self.resolve_observed_fragment_refs(data)?;
        self.normalize(&op_ctx, data, variables)?;
        Ok(())
    }

    /// Evict operation [op_name]'s root field(s) (matched with [variables])
    /// from the cache, notify affected subscribers, and signal active
    /// subscriptions to refetch fresh data from the network.
    ///
    /// This only unlinks the operation's root entry(ies) — entities it referenced
    /// are reclaimed by the next GC sweep if nothing else keeps them reachable.
    /// Subscriptions remain active so their streams receive the new network data.
    ///
    /// Returns `false` (and does nothing) if no matching cache entry exists.
    pub fn evict_operation(
        &self,
        op_name: &str,
        variables: Option<&Map<String, Value>>,
    ) -> anyhow::Result<bool> {
        let op_ctx = self.operation_by_name(op_name)?;
        let root_key = match op_ctx.op_type() {
            shalom_core::operation::types::OperationType::Query => "ROOT_QUERY",
            shalom_core::operation::types::OperationType::Mutation => "ROOT_MUTATION",
            shalom_core::operation::types::OperationType::Subscription => "ROOT_SUBSCRIPTION",
        };
        let selections = resolve_object_selections(op_ctx.get_root(), &self.engine.global_ctx());

        // The variable sets whose root entries get evicted. A broad invalidation
        // (`variables == None`) must also evict the entry of every matched
        // subscription's own variable set, not just the `None` key.
        let mut variable_sets: Vec<Option<Map<String, Value>>> = vec![variables.cloned()];
        let mut refetches: Vec<Arc<Notify>> = Vec::new();

        {
            let manager = self.subscriptions.lock();
            for state in manager.subscriptions.values() {
                if let SubscriptionTarget::Operation(ctx) = &state.target
                    && ctx.get_operation_name() == op_name
                    && (variables.is_none() || state.variables.as_ref() == variables)
                {
                    refetches.push(state.refetch.clone());
                    if variables.is_none() && !variable_sets.contains(&state.variables) {
                        variable_sets.push(state.variables.clone());
                    }
                }
            }
        }

        let mut changed = HashSet::new();
        {
            let cache = self.cache();
            let mut cache = cache.lock();
            if let Some(record) = cache.get_mut(root_key) {
                for vars in &variable_sets {
                    for selection in &selections {
                        let field_name = selection.self_selection_name();
                        if field_name == "__typename" {
                            continue;
                        }
                        let cache_key =
                            field_cache_key(field_name, &selection.arguments, vars.as_ref());
                        let field_segment =
                            field_path_segment(field_name, &selection.arguments, vars.as_ref());
                        if record.remove(&cache_key).is_some() {
                            changed.insert(format!("{root_key}.{field_segment}"));
                        }
                    }
                }
            }
        }

        // Trigger refetch for matching active subscriptions so they fetch fresh data
        // from the network without closing their stream.
        for refetch in &refetches {
            refetch.notify_one();
        }

        if changed.is_empty() {
            return Ok(false);
        }
        self.notify_subscribers(&changed)?;
        Ok(true)
    }

    /// Deletes an entity record by its [id].
    ///
    /// Removes the record from the cache, unlinks any references to it across other
    /// cached records and lists, and notifies all affected subscribers.
    ///
    /// Returns `true` if an entity with the given id was present and removed,
    /// or `false` if no matching entity existed in the cache.
    pub fn delete(&self, id: &str) -> anyhow::Result<bool> {
        let (changed, entity_key) = {
            let cache = self.cache();
            let mut cache = cache.lock();
            match cache.delete(id) {
                Some((changed, entity_key)) => (changed, entity_key),
                None => return Ok(false),
            }
        };

        {
            let mut optimistic_writes = self.optimistic_writes.lock();
            for write in optimistic_writes.values_mut() {
                write.snapshot.remove(&entity_key);
                for record in write.snapshot.values_mut().flatten() {
                    unlink_record_target(record, &entity_key);
                }
            }
        }

        self.notify_subscribers(&changed)?;
        Ok(true)
    }

    /// Look up a pre-registered (or remembered) operation by name.
    pub fn operation_by_name(&self, name: &str) -> anyhow::Result<SharedOpCtx> {
        self.engine.global_ctx().get_operation(name).ok_or_else(|| {
            anyhow::anyhow!("operation '{name}' not registered — call registerOperation first")
        })
    }

    pub fn evict_from_cache<S: crate::json_value::CacheScalar>(
        &self,
        cache: &mut NormalizedCache<S>,
        name: &str,
        variables: Option<&Map<String, Value>>,
    ) -> anyhow::Result<HashSet<String>> {
        let op = self.operation_by_name(name)?;
        let root = crate::normalization::operation_root(&op);
        let mut changed = HashSet::new();
        if let Some(record) = cache.get_mut(root) {
            for selection in resolve_object_selections(op.get_root(), &self.engine.global_ctx()) {
                let name = selection.self_selection_name();
                if name != "__typename" {
                    let key = field_cache_key(name, &selection.arguments, variables);
                    if record.remove(&key).is_some() {
                        changed.insert(format!("{root}.{key}"));
                    }
                }
            }
        }
        Ok(changed)
    }

    fn fragment_by_name(&self, name: &str) -> anyhow::Result<SharedFragmentContext> {
        self.engine
            .global_ctx()
            .get_fragment(name)
            .ok_or_else(|| anyhow::anyhow!("fragment '{name}' not registered"))
    }

    /// Read the entity at [entity_key] through [fragment_name]'s selection set.
    ///
    /// Returns `None` when the entity is absent or has missing refs.
    pub fn try_read_fragment(
        &self,
        fragment_name: &str,
        entity_key: &str,
    ) -> anyhow::Result<Option<Value>> {
        let fragment = self.fragment_by_name(fragment_name)?;
        let result = self.read_result_fragment(&fragment, entity_key)?;
        if result.missing_refs.is_empty() {
            Ok(Some(result.data))
        } else {
            Ok(None)
        }
    }

    /// Normalize [data] into the cache at [entity_key] using [fragment_name]'s
    /// selection set and notify all affected subscribers.
    pub fn write_fragment(
        &self,
        fragment_name: &str,
        entity_key: &str,
        data: Value,
    ) -> anyhow::Result<()> {
        let fragment = self.fragment_by_name(fragment_name)?;
        let data = self.resolve_observed_fragment_refs(data)?;
        let result = self
            .engine
            .normalize_fragment_response(&fragment, entity_key, data)?;
        self.notify_subscribers(&result.changed)?;
        Ok(())
    }

    // -----------------------------------------------------------------------
    // Private helpers
    // -----------------------------------------------------------------------

    fn subscribe_with_target(
        &self,
        target: SubscriptionTarget,
        variables: Option<Map<String, Value>>,
        refs: HashSet<String>,
    ) -> SubscriptionId {
        let keys = refs.clone();
        let (sender, receiver) = mpsc::unbounded_channel();
        let mut manager = self.subscriptions.lock();
        let id = SubscriptionId(manager.next_id);
        manager.next_id += 1;
        manager.insert(
            id,
            SubscriptionState {
                target,
                variables,
                keys: refs,
                sender,
                receiver: Some(receiver),
                cancel: Arc::new(Notify::new()),
                refetch: Arc::new(Notify::new()),
                has_emitted: false,
                last_result_was_error: false,
            },
        );
        drop(manager);
        self.subscription_tracker.lock().subscribe(keys);
        id
    }

    /// Send `msg` on subscription `id`'s channel and mark it as emitted.
    ///
    /// If the receiver has been dropped (send fails), the subscription is
    /// removed from `manager` and its keys released from the tracker — a
    /// dead subscription left behind here would otherwise pin its cache keys
    /// forever, since nothing else would ever call `unsubscribe` for it.
    fn send_or_remove(
        &self,
        manager: &mut SubscriptionManager,
        id: SubscriptionId,
        msg: Result<RuntimeResponse, SubscriptionError>,
    ) {
        let Some(state) = manager.subscriptions.get_mut(&id) else {
            return;
        };
        let old_keys = state.keys.clone();
        let is_error = msg.is_err();
        match state.sender.send(msg) {
            Ok(()) => {
                state.has_emitted = true;
                state.last_result_was_error = is_error;
                manager.reindex(id, &old_keys);
            }
            Err(_) => {
                if let Some(state) = manager.remove(&id) {
                    state.cancel.notify_one();
                    self.subscription_tracker.lock().unsubscribe(state.keys);
                }
            }
        }
    }

    /// The cancellation signal for a subscription, fired when it's unsubscribed.
    /// Used by [`Self::execute_operation`] to abort an in-flight network
    /// request promptly instead of waiting on the next stream item.
    fn subscription_cancel_signal(&self, id: &SubscriptionId) -> Option<Arc<Notify>> {
        self.subscriptions
            .lock()
            .subscriptions
            .get(id)
            .map(|state| state.cancel.clone())
    }

    /// The refetch signal for a subscription, fired when its operation's cache
    /// is evicted. Used by [`Self::execute_operation`] to re-issue the network
    /// request on the same active subscription.
    fn subscription_refetch_signal(&self, id: &SubscriptionId) -> Option<Arc<Notify>> {
        self.subscriptions
            .lock()
            .subscriptions
            .get(id)
            .map(|state| state.refetch.clone())
    }

    fn notify_subscribers(&self, changed: &HashSet<String>) -> anyhow::Result<()> {
        let affected: Vec<AffectedSubscription> = {
            let manager = self.subscriptions.lock();
            manager.affected(changed)
        };

        for (id, target, variables) in affected {
            let (result, operation_id) = match &target {
                SubscriptionTarget::Operation(op_ctx) => {
                    let result = self.read_result_op(op_ctx, variables.as_ref())?;
                    (result, op_ctx.get_operation_name().to_string())
                }
                SubscriptionTarget::Fragment { fragment, anchor } => {
                    let result = self.read_result_fragment(fragment, anchor)?;
                    (result, fragment.get_fragment_name().to_string())
                }
            };

            let new_refs = subscription_refs_for_result(&result);
            let response = result.missing_refs.is_empty().then(|| {
                log::debug!("result yielded for: {operation_id}");
                RuntimeResponse {
                    data: result.data,
                    operation_id: Some(operation_id),
                }
            });

            let mut old_keys = None;
            let mut removed = false;

            {
                let mut manager = self.subscriptions.lock();
                if let Some(state) = manager.subscriptions.get_mut(&id) {
                    old_keys = Some(state.keys.clone());
                    state.keys = new_refs.clone();
                    if let Some(response) = response {
                        match state.sender.send(Ok(response)) {
                            Ok(()) => {
                                state.has_emitted = true;
                                state.last_result_was_error = false;
                            }
                            Err(_) => {
                                removed = true;
                            }
                        }
                    } else if let SubscriptionTarget::Fragment { anchor, .. } = &target
                        && state.has_emitted
                        && result.missing_refs.contains(anchor)
                    {
                        let _ = state
                            .sender
                            .send(Err(SubscriptionError::entity_deleted(anchor)));
                        removed = true;
                    }
                }
                if let Some(old_keys) = &old_keys {
                    manager.reindex(id, old_keys);
                    if removed {
                        manager.remove(&id);
                    }
                }
            }

            if let Some(old_keys) = old_keys {
                let mut tracker = self.subscription_tracker.lock();
                tracker.unsubscribe(old_keys);
                if !removed {
                    tracker.subscribe(new_refs);
                }
            }
        }

        Ok(())
    }

    fn read_result_op(
        &self,
        op_ctx: &SharedOpCtx,
        variables: Option<&Map<String, Value>>,
    ) -> anyhow::Result<crate::read::ReadResult> {
        let cache = self.cache();
        let cache_guard = cache.lock();
        let reader = CacheReader::new(self.engine.global_ctx(), &cache_guard, variables);
        reader.read_operation(op_ctx)
    }

    fn read_result_fragment(
        &self,
        fragment: &SharedFragmentContext,
        root_ref: &str,
    ) -> anyhow::Result<crate::read::ReadResult> {
        let cache = self.cache();
        let cache_guard = cache.lock();
        let reader = CacheReader::new(self.engine.global_ctx(), &cache_guard, None);
        reader.read_fragment(fragment, root_ref)
    }

    fn resolve_observed_fragment_refs(&self, data: Value) -> anyhow::Result<Value> {
        let cache = self.cache();
        let cache_guard = cache.lock();
        let reader = CacheReader::new(self.engine.global_ctx(), &cache_guard, None);
        let mut stack = HashSet::new();
        self.resolve_observed_fragment_refs_with_reader(data, &reader, &mut stack)
    }

    fn resolve_observed_fragment_refs_with_reader(
        &self,
        data: Value,
        reader: &CacheReader<'_>,
        stack: &mut HashSet<(String, String)>,
    ) -> anyhow::Result<Value> {
        match data {
            Value::Array(items) => items
                .into_iter()
                .map(|item| self.resolve_observed_fragment_refs_with_reader(item, reader, stack))
                .collect::<anyhow::Result<Vec<_>>>()
                .map(Value::Array),
            Value::Object(map) => {
                if let Some((observable_id, anchor)) = observed_ref_from_json_object(&map) {
                    let ref_key = (observable_id.clone(), anchor.clone());
                    if !stack.insert(ref_key.clone()) {
                        return Err(anyhow::anyhow!(
                            "cyclic observed fragment reference '{}:{}'",
                            observable_id,
                            anchor
                        ));
                    }
                    let fragment = self
                        .engine
                        .global_ctx()
                        .get_fragment(&observable_id)
                        .ok_or_else(|| anyhow::anyhow!("fragment '{}' not found", observable_id))?;
                    let result = reader.read_fragment(&fragment, &anchor)?;
                    if !result.missing_refs.is_empty() {
                        return Err(anyhow::anyhow!(
                            "observed fragment '{}' at '{}' is incomplete; missing refs: {:?}",
                            observable_id,
                            anchor,
                            result.missing_refs
                        ));
                    }
                    let resolved =
                        self.resolve_observed_fragment_refs_with_reader(result.data, reader, stack);
                    stack.remove(&ref_key);
                    return resolved;
                }

                map.into_iter()
                    .map(|(key, value)| {
                        self.resolve_observed_fragment_refs_with_reader(value, reader, stack)
                            .map(|value| (key, value))
                    })
                    .collect::<anyhow::Result<Map<_, _>>>()
                    .map(Value::Object)
            }
            other => Ok(other),
        }
    }

    fn remember_operation_vars(
        &self,
        op_ctx: &SharedOpCtx,
        variables: Option<&Map<String, Value>>,
    ) {
        let op_id = op_ctx.get_operation_name().to_string();
        let mut vars_map = self.operation_vars.lock();
        match variables {
            Some(vars) => {
                vars_map.insert(op_id, vars.clone());
            }
            None => {
                vars_map.remove(&op_id);
            }
        }
    }
}

fn observed_ref_from_json_object(map: &Map<String, Value>) -> Option<(String, String)> {
    if map.len() != 1 {
        return None;
    }
    let ref_obj = map.get("__shalom_observed_ref")?.as_object()?;
    let observable_id = ref_obj.get("observable_id")?.as_str()?.to_string();
    let anchor = ref_obj.get("anchor")?.as_str()?.to_string();
    Some((observable_id, anchor))
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/// Returns true if `document` contains any fragment whose name is already
/// registered in `ctx`.  Used to decide whether to invalidate the cache on
/// hot-reload re-registration.
fn is_fragment_overwrite(
    ctx: &shalom_core::context::SharedShalomGlobalContext,
    document: &str,
) -> bool {
    // Quick text scan: fragment definitions start with `fragment <Name>`.
    // We don't need full parsing here — a false positive (rare) just causes an
    // extra (harmless) cache clear; a false negative would leave stale data.
    for token in document.split_whitespace() {
        if ctx.fragment_exists(token) {
            return true;
        }
    }
    false
}

fn subscription_refs_for_result(result: &crate::read::ReadResult) -> HashSet<String> {
    if result.missing_refs.is_empty() {
        return result.used_refs.clone();
    }

    let mut refs = result.used_refs.clone();
    refs.extend(result.missing_refs.iter().cloned());
    refs
}

fn to_link_op_type(op_type: shalom_core::operation::types::OperationType) -> LinkOperationType {
    match op_type {
        shalom_core::operation::types::OperationType::Query => LinkOperationType::Query,
        shalom_core::operation::types::OperationType::Mutation => LinkOperationType::Mutation,
        shalom_core::operation::types::OperationType::Subscription => {
            LinkOperationType::Subscription
        }
    }
}
