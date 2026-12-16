use crate::api::json::ShalomJsonValue;
use flutter_rust_bridge::frb;

use serde_json::Value;
use shalom_runtime::CacheRegistry;
use shalom_runtime::sansio_protocols::GraphQLResponse;

// ---------------------------------------------------------------------------
// Types
// ---------------------------------------------------------------------------

/// Dart-facing representation of an observed fragment reference.
///
/// `observable_id` is the fragment name; `anchor` is the cache key (e.g. `"User:1"`).
#[frb(unignore)]
pub struct ObservedRefInput {
    pub observable_id: String,
    pub anchor: String,
}

/// Dart-facing runtime configuration.
#[frb]
pub struct RuntimeConfigInput {
    /// How often (in milliseconds) the background task sweeps the cache for
    /// unreferenced entries. Must be positive; defaults to 2000ms if not set.
    pub gc_interval_ms: Option<u64>,
    /// How long (in milliseconds) a cache key is kept alive via a "fake"
    /// subscriber after its last real subscriber unsubscribes, before it
    /// becomes eligible for GC eviction. Defaults to 0 (no grace period).
    pub retention_grace_ms: Option<u64>,
    /// Default delay (in milliseconds) before retrying an operation after a
    /// transport error, for operations that don't override it via `request`'s
    /// `retry_delay` param. Defaults to no auto-retry.
    pub default_retry_delay_ms: Option<u64>,
}

#[frb]
pub enum LogLevel {
    Error,
    Warn,
    Info,
    Debug,
    Trace,
}

impl From<LogLevel> for log::LevelFilter {
    fn from(level: LogLevel) -> Self {
        match level {
            LogLevel::Error => log::LevelFilter::Error,
            LogLevel::Warn => log::LevelFilter::Warn,
            LogLevel::Info => log::LevelFilter::Info,
            LogLevel::Debug => log::LevelFilter::Debug,
            LogLevel::Trace => log::LevelFilter::Trace,
        }
    }
}

/// Set the global log level filter for all Rust-side logging.
#[frb(sync)]
pub fn set_log_level(level: LogLevel) {
    log::set_max_level(level.into());
}

#[frb(unignore)]
pub enum ExecutionPolicyInput {
    NetworkFirst,
    CacheFirst,
}

/// Compatibility representation for explicitly materialized protocol responses.
#[frb]
pub enum GraphQlResponseInput {
    Data {
        data: ShalomJsonValue,
        errors: Option<Vec<ShalomJsonValue>>,
        extensions: Option<ShalomJsonValue>,
    },
    Error {
        errors: Vec<ShalomJsonValue>,
        extensions: Option<ShalomJsonValue>,
    },
    TransportError {
        message: String,
        code: String,
        details: Option<ShalomJsonValue>,
    },
}

/// A parsed transport response kept in Rust while Dart routes it to a request.
/// Legacy consumers may explicitly materialize it; caches receive Dart values.
#[frb(opaque)]
pub struct BufferedGraphQlResponse {
    pub(crate) inner: GraphQLResponse,
}

impl BufferedGraphQlResponse {
    /// Materialize a copy only when a link consumer needs to inspect the payload.
    #[frb(sync)]
    pub fn materialize(&self) -> GraphQlResponseInput {
        self.inner.clone().into()
    }
}

impl From<GraphQLResponse> for GraphQlResponseInput {
    fn from(response: GraphQLResponse) -> Self {
        match response {
            GraphQLResponse::Data {
                data,
                errors,
                extensions,
            } => Self::Data {
                data: ShalomJsonValue::from(Value::Object(data)),
                errors: errors.map(|errors| {
                    errors
                        .into_iter()
                        .map(|error| ShalomJsonValue::from(Value::Object(error)))
                        .collect()
                }),
                extensions: extensions
                    .map(|extensions| ShalomJsonValue::from(Value::Object(extensions))),
            },
            GraphQLResponse::Error { errors, extensions } => Self::Error {
                errors: errors
                    .into_iter()
                    .map(|error| ShalomJsonValue::from(Value::Object(error)))
                    .collect(),
                extensions: extensions
                    .map(|extensions| ShalomJsonValue::from(Value::Object(extensions))),
            },
            GraphQLResponse::TransportError(error) => Self::TransportError {
                message: error.message,
                code: error.code,
                details: error.details.map(ShalomJsonValue::from),
            },
        }
    }
}

#[frb(opaque)]
pub struct RuntimeHandle {
    pub(crate) runtime: CacheRegistry,
}

// ---------------------------------------------------------------------------
// Init
// ---------------------------------------------------------------------------

#[flutter_rust_bridge::frb(init)]
pub async fn init_app() {
    // An async initializer runs on the browser event loop without an FRB worker.
    flutter_rust_bridge::setup_default_user_utils();
}

/// Initialise the runtime with the schema SDL.
/// Fragment and operation SDLs are registered separately via
/// `register_operation` / `register_fragment` after init.
#[frb(sync)]
pub fn init_runtime(
    schema_sdl: String,
    config: Option<RuntimeConfigInput>,
) -> anyhow::Result<RuntimeHandle> {
    anyhow::ensure!(
        !config.is_some_and(|c| c.gc_interval_ms == Some(0)),
        "gc_interval must be nonzero"
    );
    let runtime = CacheRegistry::from_schema(&schema_sdl)?;
    Ok(RuntimeHandle { runtime })
}

// ---------------------------------------------------------------------------
// Registration
// ---------------------------------------------------------------------------

/// Pre-register a query/mutation SDL so it can be executed by name via `request`.
#[frb(sync)]
pub fn register_operation(handle: &RuntimeHandle, document: String) -> anyhow::Result<()> {
    handle.runtime.register_operation(&document)?;
    Ok(())
}

/// Pre-register a fragment SDL so it can be subscribed to via `observe_fragment`.
#[frb(sync)]
pub fn register_fragment(handle: &RuntimeHandle, document: String) -> anyhow::Result<()> {
    handle.runtime.register_fragment(&document)
}

/// Replace the GraphQL schema with a new SDL string.
///
/// Clears all registered operations/fragments and invalidates the cache.
/// Call this before `registerShalomDefinitions` on hot-reload when the schema
/// file has changed.
#[frb(sync)]
pub fn reload_schema(handle: &RuntimeHandle, schema_sdl: String) -> anyhow::Result<()> {
    handle.runtime.reload_schema(&schema_sdl)
}

/// Info about a single active observer (operation or fragment subscription).
#[frb(unignore)]
pub struct ObserverInfo {
    pub id: u64,
    /// `"operation"` or `"fragment"`
    pub kind: String,
    pub name: String,
    /// For operation observers: `"query"`, `"mutation"`, or `"subscription"`.
    pub op_type: Option<String>,
    /// For fragment observers: the anchor cache key.
    pub anchor: Option<String>,
    /// Serialised JSON of the observer's variables, if any.
    pub variables_json: Option<String>,
    /// All cache keys this observer is currently watching.
    pub watched_keys: Vec<String>,
}
