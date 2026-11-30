use std::collections::HashSet;
use std::path::PathBuf;
use std::time::Duration;

use serde_json::json;
use shalom_core::context::ShalomGlobalContext;
use shalom_core::entrypoint::{parse_document, parse_schema, register_fragments_from_document};
use shalom_core::operation::context::SharedOpCtx;
use shalom_core::shalom_config::ShalomConfig;
use shalom_runtime::cache::{CacheLocator, CacheRecord, CacheValue, NormalizedCache};
use shalom_runtime::gc::{SubscriptionTracker, collect_garbage};
use shalom_runtime::{ExecutionPolicy, RuntimeConfig, ShalomRuntime};

#[test]
fn runtime_rejects_zero_gc_interval() {
    let result = ShalomRuntime::init(
        "type Query { version: String }",
        Vec::new(),
        RuntimeConfig {
            gc_interval: Duration::ZERO,
            ..RuntimeConfig::default()
        },
    );

    assert_eq!(
        result
            .err()
            .expect("zero GC interval should fail")
            .to_string(),
        "gc_interval must be nonzero"
    );
}

fn make_entity(name: &str) -> CacheRecord {
    let mut record = CacheRecord::new();
    record.insert(
        "id".to_string(),
        CacheValue::Scalar(serde_json::Value::String(name.to_string())),
    );
    record
}

fn build_runtime(schema: &str, operation: &str) -> (ShalomRuntime, SharedOpCtx) {
    let schema_ctx = parse_schema(schema).expect("schema parse failed");
    let config = ShalomConfig::default();
    let global_ctx = ShalomGlobalContext::new(schema_ctx, config, PathBuf::from("schema.graphql"));
    register_fragments_from_document(&global_ctx, operation, &PathBuf::from("ops.graphql"), false)
        .expect("register fragments");
    let ops = parse_document(&global_ctx, operation, &PathBuf::from("ops.graphql"))
        .expect("operation parse failed");
    let op_ctx = ops.values().next().expect("missing op").clone();
    let runtime = ShalomRuntime::new(global_ctx);
    (runtime, op_ctx)
}

#[test]
fn gc_eviction_respects_active_keys() {
    let mut cache = NormalizedCache::new();
    let mut root = CacheRecord::new();
    root.insert("user".to_string(), CacheValue::Ref("User:1".to_string()));
    cache.insert("ROOT_QUERY".to_string(), root);
    cache.insert("User:1".to_string(), make_entity("User:1"));
    cache.insert("User:2".to_string(), make_entity("User:2"));

    let active = HashSet::from(["User:1_name".to_string()]);
    let evicted = collect_garbage(&mut cache, &active);

    assert!(evicted.contains(&"User:2".to_string()));
    assert!(cache.get("User:1").is_some());
    assert!(cache.get("User:2").is_none());
}

#[test]
fn gc_keeps_referenced_entity_for_root_subscription() {
    let mut cache = NormalizedCache::new();
    let mut root = CacheRecord::new();
    root.insert("user".to_string(), CacheValue::Ref("User:1".to_string()));
    cache.insert("ROOT_QUERY".to_string(), root);
    cache.insert("User:1".to_string(), make_entity("User:1"));

    let active = HashSet::from(["ROOT_QUERY.user".to_string()]);
    let evicted = collect_garbage(&mut cache, &active);

    assert!(evicted.is_empty());
    assert!(cache.get("User:1").is_some());
}

#[test]
fn gc_keeps_every_cached_prefix_of_a_legacy_watched_key() {
    let mut cache = NormalizedCache::new();
    cache.insert("User".to_string(), make_entity("User"));
    cache.insert("User_Profile:1".to_string(), make_entity("User_Profile:1"));

    let active = HashSet::from(["User_Profile:1_name".to_string()]);
    let evicted = collect_garbage(&mut cache, &active);

    assert!(evicted.is_empty());
    assert!(cache.get("User").is_some());
    assert!(cache.get("User_Profile:1").is_some());
}

#[test]
fn gc_removes_path_refs_whose_value_was_evicted() {
    let mut cache = NormalizedCache::new();
    let mut root = CacheRecord::new();
    root.insert(
        "orphan".to_string(),
        CacheValue::Object(make_entity("inline-orphan")),
    );
    cache.insert("ROOT_QUERY".to_string(), root);
    cache.record_ref(
        "ROOT_QUERY.orphan".to_string(),
        CacheLocator::root("ROOT_QUERY".to_string()).child_field("orphan".to_string()),
    );

    collect_garbage(&mut cache, &HashSet::new());

    assert!(cache.get("ROOT_QUERY").is_some());
    assert!(cache.ref_locator("ROOT_QUERY.orphan").is_none());
}

#[test]
fn gc_evicts_unsubscribed_root_field_and_its_entity() {
    let mut cache = NormalizedCache::new();
    let mut root = CacheRecord::new();
    root.insert("user".to_string(), CacheValue::Ref("User:1".to_string()));
    root.insert("posts".to_string(), CacheValue::Ref("Post:1".to_string()));
    cache.insert("ROOT_QUERY".to_string(), root);
    cache.insert("User:1".to_string(), make_entity("User:1"));
    cache.insert("Post:1".to_string(), make_entity("Post:1"));

    // Only "posts" is still observed; "user" has no active subscription.
    let active = HashSet::from(["ROOT_QUERY.posts".to_string()]);
    let evicted = collect_garbage(&mut cache, &active);

    assert!(evicted.contains(&"User:1".to_string()));
    assert!(cache.get("User:1").is_none());
    assert!(cache.get("Post:1").is_some());
    assert!(
        !cache
            .get("ROOT_QUERY")
            .expect("root query should still exist")
            .contains_key("user"),
        "stale root field should be pruned even though ROOT_QUERY itself is kept"
    );
}

#[test]
fn subscription_tracker_counts_refs() {
    let mut tracker = SubscriptionTracker::new(Duration::ZERO);
    tracker.subscribe(["User:1".to_string(), "User:1_name".to_string()]);
    tracker.subscribe(["User:1".to_string()]);
    tracker.unsubscribe(["User:1".to_string()]);

    let active = tracker.active_keys();
    assert!(active.contains("User:1"));
    assert!(active.contains("User:1_name"));

    tracker.unsubscribe(["User:1".to_string()]);
    let active = tracker.active_keys();
    assert!(!active.contains("User:1"));
    assert!(active.contains("User:1_name"));
}

#[test]
fn subscription_tracker_retention_grace_delays_eviction() {
    let mut tracker = SubscriptionTracker::new(Duration::from_millis(50));
    tracker.subscribe(["User:1".to_string()]);
    tracker.unsubscribe(["User:1".to_string()]);

    // Still within the grace window — key stays "active" via the fake subscriber.
    assert!(tracker.active_keys().contains("User:1"));

    std::thread::sleep(Duration::from_millis(80));
    assert!(!tracker.active_keys().contains("User:1"));
}

#[test]
fn subscription_tracker_resubscribe_cancels_grace() {
    let mut tracker = SubscriptionTracker::new(Duration::from_millis(50));
    tracker.subscribe(["User:1".to_string()]);
    tracker.unsubscribe(["User:1".to_string()]);
    assert!(tracker.active_keys().contains("User:1"));

    // Re-subscribing before the grace period elapses should cancel eviction
    // entirely, not just delay it.
    tracker.subscribe(["User:1".to_string()]);
    std::thread::sleep(Duration::from_millis(80));
    assert!(tracker.active_keys().contains("User:1"));
}

#[test]
fn runtime_gc_respects_subscription_tracker() {
    let schema = r#"
        type Query { user: User }
        type User { id: ID!, name: String }
    "#;
    let operation = r#"
        query GetUser { user { id name } }
    "#;
    let (runtime, op_ctx) = build_runtime(schema, operation);

    runtime
        .normalize(
            &op_ctx,
            json!({ "user": { "id": "1", "name": "Ana" } }),
            None,
        )
        .expect("normalize response");
    let subscription =
        runtime.create_operation_subscription(op_ctx.clone(), None, ExecutionPolicy::NetworkFirst);

    {
        let cache = runtime.cache();
        let mut cache = cache.lock();
        cache.insert("Orphan:1".to_string(), make_entity("Orphan:1"));
    }

    let evicted = runtime.collect_garbage();
    assert!(
        evicted.contains(&"Orphan:1".to_string()),
        "orphan entity should be evicted"
    );
    assert!(
        runtime.cache().lock().get("User:1").is_some(),
        "User:1 should be kept by ROOT_QUERY"
    );

    runtime.unsubscribe(&subscription);
    let evicted = runtime.collect_garbage();
    assert!(
        evicted.contains(&"User:1".to_string()),
        "User:1 should be evicted once nothing subscribes to ROOT_QUERY.user anymore"
    );
}
