use std::path::PathBuf;
use std::time::Duration;

use serde_json::{Map, Value, json};
use tokio::runtime::Builder;
use tokio_stream::StreamExt;

use shalom_core::context::ShalomGlobalContext;
use shalom_core::entrypoint::{parse_document, parse_schema, register_fragments_from_document};
use shalom_core::operation::context::SharedOpCtx;
use shalom_core::shalom_config::ShalomConfig;
use shalom_runtime::cache::{CacheRecord, CacheValue};
use shalom_runtime::normalization::NormalizationResult;
use shalom_runtime::{
    ExecutionPolicy, ObservedRef, ShalomRuntime, SubscriptionError, SubscriptionId,
};

fn build_ctx(schema: &str, operation: &str) -> (ShalomRuntime, SharedOpCtx) {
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

fn normalize(
    runtime: &ShalomRuntime,
    op_ctx: &SharedOpCtx,
    data: Value,
    variables: Option<Map<String, Value>>,
) -> NormalizationResult {
    runtime
        .normalize(op_ctx, data, variables.as_ref())
        .expect("normalize")
}

fn subscribe(
    runtime: &ShalomRuntime,
    op_ctx: &SharedOpCtx,
    _result: &NormalizationResult,
) -> SubscriptionId {
    runtime.create_operation_subscription(op_ctx.clone(), None, ExecutionPolicy::NetworkFirst)
}

fn yield_update_sync(runtime: &ShalomRuntime, id: SubscriptionId) -> Value {
    yield_nth_update_sync(runtime, id, 1)
}

/// Reads `n` items from the subscription stream and returns the last one.
/// Use n=2 when `observe_fragment` already emitted an initial cache value.
fn yield_nth_update_sync(runtime: &ShalomRuntime, id: SubscriptionId, n: usize) -> Value {
    assert!(n >= 1);
    let mut stream = runtime
        .subscription_stream(&id)
        .expect("subscription stream");
    let tokio_rt = Builder::new_current_thread()
        .enable_all()
        .build()
        .expect("tokio runtime");
    let data = tokio_rt.block_on(async {
        let mut last = None;
        for _ in 0..n {
            last = stream.next().await;
        }
        last
    });
    runtime.unsubscribe(&id);
    data.expect("missing update")
        .expect("subscription error")
        .data
}

fn record(runtime: &ShalomRuntime, key: &str) -> CacheRecord {
    runtime
        .cache()
        .lock()
        .get(key)
        .cloned()
        .unwrap_or_else(|| panic!("record {key} missing"))
}

fn has_record(runtime: &ShalomRuntime, key: &str) -> bool {
    runtime.cache().lock().get(key).is_some()
}

fn root_record(runtime: &ShalomRuntime) -> CacheRecord {
    record(runtime, "ROOT_QUERY")
}

fn expect_ref(value: &CacheValue, expected: &str) {
    match value {
        CacheValue::Ref(key) => assert_eq!(key, expected),
        other => panic!("expected ref {expected}, got {other:?}"),
    }
}

fn expect_object(value: &CacheValue) -> &CacheRecord {
    match value {
        CacheValue::Object(record) => record,
        other => panic!("expected object, got {other:?}"),
    }
}

fn expect_list(value: &CacheValue) -> &Vec<CacheValue> {
    match value {
        CacheValue::List(list) => list,
        other => panic!("expected list, got {other:?}"),
    }
}

fn expect_scalar(record: &CacheRecord, key: &str, expected: Value) {
    let value = record.get(key).expect("missing field");
    match value {
        CacheValue::Scalar(actual) => assert_eq!(actual, &expected),
        other => panic!("expected scalar {expected:?}, got {other:?}"),
    }
}

fn vars(pairs: &[(&str, Value)]) -> Map<String, Value> {
    let mut map = Map::new();
    for (key, value) in pairs {
        map.insert((*key).to_string(), value.clone());
    }
    map
}

fn normalize_input_case(schema: &str, operation: &str, variables: Map<String, Value>, key: &str) {
    let (global_ctx, op_ctx) = build_ctx(schema, operation);
    normalize(
        &global_ctx,
        &op_ctx,
        json!({ "result": { "id": "r1" } }),
        Some(variables),
    );
    assert!(root_record(&global_ctx).contains_key(key));
}

mod scalars {
    use super::*;

    #[test]
    fn test_normalize() {
        let schema = r#"
            type Query { value: Int }
        "#;
        let operation = r#"
            query TestOp { value }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(&global_ctx, &op_ctx, json!({ "value": 5 }), None);

        let root = root_record(&global_ctx);
        expect_scalar(&root, "value", json!(5));
    }

    #[test]
    fn test_read() {
        let schema = r#"
            type Query { value: String }
        "#;
        let operation = r#"
            query TestOp { value }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(&global_ctx, &op_ctx, json!({ "value": "hello" }), None);

        let root = root_record(&global_ctx);
        expect_scalar(&root, "value", json!("hello"));
    }

    #[test]
    fn test_subscribe() {
        let schema = r#"
            type Query { value: Int }
        "#;
        let operation = r#"
            query TestOp { value }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        let initial = normalize(&global_ctx, &op_ctx, json!({ "value": 1 }), None);
        let sub_id = subscribe(&global_ctx, &op_ctx, &initial);
        normalize(&global_ctx, &op_ctx, json!({ "value": 2 }), None);

        let data = yield_update_sync(&global_ctx, sub_id);
        assert_eq!(data.get("value"), Some(&json!(2)));
    }
}

mod custom_scalars {
    use super::*;

    #[test]
    fn test_normalize() {
        let schema = r#"
            scalar Point
            type Query { point: Point }
        "#;
        let operation = r#"
            query TestOp { point }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "point": "POINT (1,2)" }),
            None,
        );

        let root = root_record(&global_ctx);
        expect_scalar(&root, "point", json!("POINT (1,2)"));
    }

    #[test]
    fn test_read() {
        let schema = r#"
            scalar Point
            type Query { point: Point }
        "#;
        let operation = r#"
            query TestOp { point }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "point": "POINT (9,9)" }),
            None,
        );

        let root = root_record(&global_ctx);
        expect_scalar(&root, "point", json!("POINT (9,9)"));
    }

    #[test]
    fn test_subscribe() {
        let schema = r#"
            scalar Point
            type Query { point: Point }
        "#;
        let operation = r#"
            query TestOp { point }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        let initial = normalize(
            &global_ctx,
            &op_ctx,
            json!({ "point": "POINT (1,1)" }),
            None,
        );
        let sub_id = subscribe(&global_ctx, &op_ctx, &initial);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "point": "POINT (2,2)" }),
            None,
        );

        let data = yield_update_sync(&global_ctx, sub_id);
        assert_eq!(data.get("point"), Some(&json!("POINT (2,2)")));
    }
}

mod enums {
    use super::*;

    #[test]
    fn test_normalize() {
        let schema = r#"
            enum Status { OPEN CLOSED }
            type Query { status: Status }
        "#;
        let operation = r#"
            query TestOp { status }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(&global_ctx, &op_ctx, json!({ "status": "OPEN" }), None);

        let root = root_record(&global_ctx);
        expect_scalar(&root, "status", json!("OPEN"));
    }

    #[test]
    fn test_read() {
        let schema = r#"
            enum Status { OPEN CLOSED }
            type Query { status: Status }
        "#;
        let operation = r#"
            query TestOp { status }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(&global_ctx, &op_ctx, json!({ "status": "CLOSED" }), None);

        let root = root_record(&global_ctx);
        expect_scalar(&root, "status", json!("CLOSED"));
    }

    #[test]
    fn test_subscribe() {
        let schema = r#"
            enum Status { OPEN CLOSED }
            type Query { status: Status }
        "#;
        let operation = r#"
            query TestOp { status }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        let initial = normalize(&global_ctx, &op_ctx, json!({ "status": "OPEN" }), None);
        let sub_id = subscribe(&global_ctx, &op_ctx, &initial);
        normalize(&global_ctx, &op_ctx, json!({ "status": "CLOSED" }), None);

        let data = yield_update_sync(&global_ctx, sub_id);
        assert_eq!(data.get("status"), Some(&json!("CLOSED")));
    }
}

mod object_selection {
    use super::*;

    #[test]
    fn test_normalize() {
        let schema = r#"
            type Query { user: User }
            type User { id: ID!, name: String!, age: Int }
        "#;
        let operation = r#"
            query TestOp { user { id name age } }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "user": { "id": "u1", "name": "Ada", "age": 30 } }),
            None,
        );

        let root = root_record(&global_ctx);
        expect_ref(root.get("user").expect("user missing"), "User:u1");
        let user = record(&global_ctx, "User:u1");
        expect_scalar(&user, "name", json!("Ada"));
    }

    #[test]
    fn test_read() {
        let schema = r#"
            type Query { user: User }
            type User { id: ID!, name: String!, age: Int }
        "#;
        let operation = r#"
            query TestOp { user { id name age } }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "user": { "id": "u1", "name": "Ada", "age": 30 } }),
            None,
        );

        let user = record(&global_ctx, "User:u1");
        expect_scalar(&user, "age", json!(30));
    }

    #[test]
    fn test_subscribe() {
        let schema = r#"
            type Query { user: User }
            type User { id: ID!, name: String!, age: Int }
        "#;
        let operation = r#"
            query TestOp { user { id name age } }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        let initial = normalize(
            &global_ctx,
            &op_ctx,
            json!({ "user": { "id": "u1", "name": "Ada", "age": 30 } }),
            None,
        );
        let sub_id = subscribe(&global_ctx, &op_ctx, &initial);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "user": { "id": "u1", "name": "Grace", "age": 30 } }),
            None,
        );

        let data = yield_update_sync(&global_ctx, sub_id);
        let user = data
            .get("user")
            .and_then(|value| value.as_object())
            .expect("user missing");
        assert_eq!(user.get("name"), Some(&json!("Grace")));
    }
}

mod nested_objects {
    use super::*;

    #[test]
    fn test_normalize() {
        let schema = r#"
            type Query { user: User }
            type User { id: ID!, profile: Profile }
            type Profile { age: Int!, bio: String }
        "#;
        let operation = r#"
            query TestOp { user { id profile { age bio } } }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "user": { "id": "u1", "profile": { "age": 32, "bio": "Rustacean" } } }),
            None,
        );

        let user = record(&global_ctx, "User:u1");
        let profile = expect_object(user.get("profile").expect("profile missing"));
        expect_scalar(profile, "age", json!(32));
    }

    #[test]
    fn test_read() {
        let schema = r#"
            type Query { user: User }
            type User { id: ID!, profile: Profile }
            type Profile { age: Int!, bio: String }
        "#;
        let operation = r#"
            query TestOp { user { id profile { age bio } } }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "user": { "id": "u1", "profile": { "age": 32, "bio": "Rustacean" } } }),
            None,
        );

        let user = record(&global_ctx, "User:u1");
        let profile = expect_object(user.get("profile").expect("profile missing"));
        expect_scalar(profile, "bio", json!("Rustacean"));
    }

    #[test]
    fn test_subscribe() {
        let schema = r#"
            type Query { user: User }
            type User { id: ID!, profile: Profile }
            type Profile { age: Int!, bio: String }
        "#;
        let operation = r#"
            query TestOp { user { id profile { age bio } } }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        let initial = normalize(
            &global_ctx,
            &op_ctx,
            json!({ "user": { "id": "u1", "profile": { "age": 32, "bio": "Rustacean" } } }),
            None,
        );
        let sub_id = subscribe(&global_ctx, &op_ctx, &initial);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "user": { "id": "u1", "profile": { "age": 33, "bio": "Rustacean" } } }),
            None,
        );

        let data = yield_update_sync(&global_ctx, sub_id);
        let user = data
            .get("user")
            .and_then(|value| value.as_object())
            .expect("user missing");
        let profile = user
            .get("profile")
            .and_then(|value| value.as_object())
            .expect("profile missing");
        assert_eq!(profile.get("age"), Some(&json!(33)));
    }
}

mod unions {
    use super::*;

    #[test]
    fn test_normalize() {
        let schema = r#"
            type Query { search: SearchResult }
            union SearchResult = User | Admin
            type User { id: ID!, name: String! }
            type Admin { id: ID!, level: Int! }
        "#;
        let operation = r#"
            query TestOp {
                search {
                    __typename
                    ... on User { id name }
                    ... on Admin { id level }
                }
            }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        let result = normalize(
            &global_ctx,
            &op_ctx,
            json!({ "search": { "__typename": "User", "id": "u1", "name": "Ada" } }),
            None,
        );

        let root = root_record(&global_ctx);
        expect_ref(root.get("search").expect("search missing"), "User:u1");
        assert!(result.used_refs.contains("ROOT_QUERY.search"));
    }

    #[test]
    fn test_read() {
        let schema = r#"
            type Query { search: SearchResult }
            union SearchResult = User | Admin
            type User { id: ID!, name: String! }
            type Admin { id: ID!, level: Int! }
        "#;
        let operation = r#"
            query TestOp {
                search {
                    __typename
                    ... on User { id name }
                    ... on Admin { id level }
                }
            }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "search": { "__typename": "Admin", "id": "a1", "level": 5 } }),
            None,
        );

        let admin = record(&global_ctx, "Admin:a1");
        expect_scalar(&admin, "level", json!(5));
    }

    #[test]
    fn test_subscribe() {
        let schema = r#"
            type Query { search: SearchResult }
            union SearchResult = User | Admin
            type User { id: ID!, name: String! }
            type Admin { id: ID!, level: Int! }
        "#;
        let operation = r#"
            query TestOp {
                search {
                    __typename
                    ... on User { id name }
                    ... on Admin { id level }
                }
            }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        let initial = normalize(
            &global_ctx,
            &op_ctx,
            json!({ "search": { "__typename": "User", "id": "u1", "name": "Ada" } }),
            None,
        );
        let sub_id = subscribe(&global_ctx, &op_ctx, &initial);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "search": { "__typename": "Admin", "id": "a1", "level": 7 } }),
            None,
        );

        let data = yield_update_sync(&global_ctx, sub_id);
        let search = data
            .get("search")
            .and_then(|value| value.as_object())
            .expect("search missing");
        assert_eq!(search.get("__typename"), Some(&json!("Admin")));
        assert_eq!(search.get("level"), Some(&json!(7)));
    }

    /// An inline fragment keyed by an interface shared by every union member must
    /// still contribute its fields when resolving/reading each concrete member.
    #[test]
    fn test_interface_typed_inline_fragment_inside_union() {
        let schema = r#"
            interface ErrorInterface { id: ID!, message: String! }
            type DoesNotExistErr implements ErrorInterface { id: ID!, message: String! }
            type AlreadyExistsErr implements ErrorInterface { id: ID!, message: String! }
            union MutationError = DoesNotExistErr | AlreadyExistsErr
            type Query { search: MutationError }
        "#;
        let operation = r#"
            query TestOp {
                search {
                    __typename
                    ... on ErrorInterface { id message }
                }
            }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);

        let result = normalize(
            &global_ctx,
            &op_ctx,
            json!({ "search": { "__typename": "DoesNotExistErr", "id": "e1", "message": "not found" } }),
            None,
        );
        assert!(result.used_refs.contains("ROOT_QUERY.search"));

        let not_found = record(&global_ctx, "DoesNotExistErr:e1");
        expect_scalar(&not_found, "message", json!("not found"));

        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "search": { "__typename": "AlreadyExistsErr", "id": "e2", "message": "already there" } }),
            None,
        );
        let already_exists = record(&global_ctx, "AlreadyExistsErr:e2");
        expect_scalar(&already_exists, "message", json!("already there"));
    }
}

mod interfaces {
    use super::*;

    #[test]
    fn test_normalize() {
        let schema = r#"
            interface Node { id: ID! }
            type User implements Node { id: ID!, name: String! }
            type Query { node: Node }
        "#;
        let operation = r#"
            query TestOp {
                node {
                    __typename
                    id
                    ... on User { name }
                }
            }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        let result = normalize(
            &global_ctx,
            &op_ctx,
            json!({ "node": { "__typename": "User", "id": "u1", "name": "Ada" } }),
            None,
        );

        assert!(result.used_refs.contains("ROOT_QUERY.node"));
        assert!(has_record(&global_ctx, "User:u1"));
    }

    #[test]
    fn test_read() {
        let schema = r#"
            interface Node { id: ID! }
            type User implements Node { id: ID!, name: String! }
            type Query { node: Node }
        "#;
        let operation = r#"
            query TestOp {
                node {
                    __typename
                    id
                    ... on User { name }
                }
            }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "node": { "__typename": "User", "id": "u1", "name": "Ada" } }),
            None,
        );

        let user = record(&global_ctx, "User:u1");
        expect_scalar(&user, "name", json!("Ada"));
    }

    #[test]
    fn test_subscribe() {
        let schema = r#"
            interface Node { id: ID! }
            type User implements Node { id: ID!, name: String! }
            type Query { node: Node }
        "#;
        let operation = r#"
            query TestOp {
                node {
                    __typename
                    id
                    ... on User { name }
                }
            }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        let initial = normalize(
            &global_ctx,
            &op_ctx,
            json!({ "node": { "__typename": "User", "id": "u1", "name": "Ada" } }),
            None,
        );
        let sub_id = subscribe(&global_ctx, &op_ctx, &initial);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "node": { "__typename": "User", "id": "u1", "name": "Grace" } }),
            None,
        );

        let data = yield_update_sync(&global_ctx, sub_id);
        let node = data
            .get("node")
            .and_then(|value| value.as_object())
            .expect("node missing");
        assert_eq!(node.get("name"), Some(&json!("Grace")));
    }

    /// An inline fragment keyed by a union name (rather than an interface) must
    /// still recurse into its nested type conditions for members that belong to
    /// that union, e.g. `... on Pet { ... on Cat { color } }` inside an
    /// interface selection.
    #[test]
    fn test_nested_union_typed_inline_fragment() {
        let schema = r#"
            interface Node { id: ID! }
            type Cat implements Node { id: ID!, color: String! }
            type Dog implements Node { id: ID! }
            union Pet = Cat | Dog
            type Query { node: Node }
        "#;
        let operation = r#"
            query TestOp {
                node {
                    __typename
                    id
                    ... on Pet {
                        __typename
                        ... on Cat { color }
                    }
                }
            }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "node": { "__typename": "Cat", "id": "c1", "color": "orange" } }),
            None,
        );

        let cat = record(&global_ctx, "Cat:c1");
        expect_scalar(&cat, "color", json!("orange"));
    }
}

mod fragments {
    use super::*;

    #[test]
    fn test_normalize() {
        let schema = r#"
            type Query { post: Post }
            type Post { id: ID!, title: String!, author: User }
            type User { id: ID!, name: String! }
        "#;
        let operation = r#"
            fragment PostFields on Post {
                id
                title
                author { id name }
            }
            query TestOp {
                post { ...PostFields }
            }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({
                "post": {
                    "id": "p1",
                    "title": "Hello",
                    "author": { "id": "u1", "name": "Ada" }
                }
            }),
            None,
        );

        let post = record(&global_ctx, "Post:p1");
        expect_scalar(&post, "title", json!("Hello"));
        expect_ref(post.get("author").expect("author missing"), "User:u1");
    }

    #[test]
    fn test_read() {
        let schema = r#"
            type Query { post: Post }
            type Post { id: ID!, title: String!, author: User }
            type User { id: ID!, name: String! }
        "#;
        let operation = r#"
            fragment PostFields on Post {
                id
                title
                author { id name }
            }
            query TestOp {
                post { ...PostFields }
            }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({
                "post": {
                    "id": "p1",
                    "title": "Hello",
                    "author": { "id": "u1", "name": "Ada" }
                }
            }),
            None,
        );

        let author = record(&global_ctx, "User:u1");
        expect_scalar(&author, "name", json!("Ada"));
    }

    #[test]
    fn test_subscribe() {
        let schema = r#"
            type Query { post: Post }
            type Post { id: ID!, title: String!, author: User }
            type User { id: ID!, name: String! }
        "#;
        let operation = r#"
            fragment PostFields on Post {
                id
                title
                author { id name }
            }
            query TestOp {
                post { ...PostFields }
            }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        let initial = normalize(
            &global_ctx,
            &op_ctx,
            json!({
                "post": {
                    "id": "p1",
                    "title": "Hello",
                    "author": { "id": "u1", "name": "Ada" }
                }
            }),
            None,
        );
        let sub_id = subscribe(&global_ctx, &op_ctx, &initial);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({
                "post": {
                    "id": "p1",
                    "title": "Hello",
                    "author": { "id": "u1", "name": "Grace" }
                }
            }),
            None,
        );

        let data = yield_update_sync(&global_ctx, sub_id);
        let post = data
            .get("post")
            .and_then(|value| value.as_object())
            .expect("post missing");
        let author = post
            .get("author")
            .and_then(|value| value.as_object())
            .expect("author missing");
        assert_eq!(author.get("name"), Some(&json!("Grace")));
    }
}

mod list_of_scalars {
    use super::*;

    #[test]
    fn test_normalize() {
        let schema = r#"
            type Query { tags: [String!]! }
        "#;
        let operation = r#"
            query TestOp { tags }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(&global_ctx, &op_ctx, json!({ "tags": ["a", "b"] }), None);

        let root = root_record(&global_ctx);
        let tags = expect_list(root.get("tags").expect("tags missing"));
        assert_eq!(tags.len(), 2);
    }

    #[test]
    fn test_read() {
        let schema = r#"
            type Query { tags: [String!]! }
        "#;
        let operation = r#"
            query TestOp { tags }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(&global_ctx, &op_ctx, json!({ "tags": ["a", "b"] }), None);

        let root = root_record(&global_ctx);
        let tags = expect_list(root.get("tags").expect("tags missing"));
        assert!(matches!(tags[0], CacheValue::Scalar(_)));
    }

    #[test]
    fn test_subscribe() {
        let schema = r#"
            type Query { tags: [String!]! }
        "#;
        let operation = r#"
            query TestOp { tags }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        let initial = normalize(&global_ctx, &op_ctx, json!({ "tags": ["a", "b"] }), None);
        let sub_id = subscribe(&global_ctx, &op_ctx, &initial);
        normalize(&global_ctx, &op_ctx, json!({ "tags": ["a", "c"] }), None);

        let data = yield_update_sync(&global_ctx, sub_id);
        assert_eq!(data.get("tags"), Some(&json!(["a", "c"])));
    }
}

mod list_of_custom_scalars {
    use super::*;

    #[test]
    fn test_normalize() {
        let schema = r#"
            scalar Point
            type Query { points: [Point!]! }
        "#;
        let operation = r#"
            query TestOp { points }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "points": ["POINT (1,1)", "POINT (2,2)"] }),
            None,
        );

        let root = root_record(&global_ctx);
        let points = expect_list(root.get("points").expect("points missing"));
        assert_eq!(points.len(), 2);
    }

    #[test]
    fn test_read() {
        let schema = r#"
            scalar Point
            type Query { points: [Point!]! }
        "#;
        let operation = r#"
            query TestOp { points }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "points": ["POINT (1,1)", "POINT (2,2)"] }),
            None,
        );

        let root = root_record(&global_ctx);
        let points = expect_list(root.get("points").expect("points missing"));
        match &points[1] {
            CacheValue::Scalar(Value::String(val)) => assert_eq!(val, "POINT (2,2)"),
            other => panic!("expected scalar point, got {other:?}"),
        }
    }

    #[test]
    fn test_subscribe() {
        let schema = r#"
            scalar Point
            type Query { points: [Point!]! }
        "#;
        let operation = r#"
            query TestOp { points }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        let initial = normalize(
            &global_ctx,
            &op_ctx,
            json!({ "points": ["POINT (1,1)", "POINT (2,2)"] }),
            None,
        );
        let sub_id = subscribe(&global_ctx, &op_ctx, &initial);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "points": ["POINT (1,1)", "POINT (3,3)"] }),
            None,
        );

        let data = yield_update_sync(&global_ctx, sub_id);
        assert_eq!(
            data.get("points"),
            Some(&json!(["POINT (1,1)", "POINT (3,3)"]))
        );
    }
}

mod list_of_objects {
    use super::*;

    #[test]
    fn test_normalize() {
        let schema = r#"
            type Query { users: [User!]! }
            type User { id: ID!, name: String! }
        "#;
        let operation = r#"
            query TestOp { users { id name } }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "users": [{ "id": "u1", "name": "Ada" }] }),
            None,
        );

        let root = root_record(&global_ctx);
        let users = expect_list(root.get("users").expect("users missing"));
        expect_ref(&users[0], "User:u1");
    }

    #[test]
    fn test_read() {
        let schema = r#"
            type Query { users: [User!]! }
            type User { id: ID!, name: String! }
        "#;
        let operation = r#"
            query TestOp { users { id name } }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "users": [{ "id": "u1", "name": "Ada" }] }),
            None,
        );

        let user = record(&global_ctx, "User:u1");
        expect_scalar(&user, "name", json!("Ada"));
    }

    #[test]
    fn test_subscribe() {
        let schema = r#"
            type Query { users: [User!]! }
            type User { id: ID!, name: String! }
        "#;
        let operation = r#"
            query TestOp { users { id name } }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        let initial = normalize(
            &global_ctx,
            &op_ctx,
            json!({
                "users": [
                    { "id": "u1", "name": "Ada" },
                    { "id": "u2", "name": "Grace" }
                ]
            }),
            None,
        );
        let sub_id = subscribe(&global_ctx, &op_ctx, &initial);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({
                "users": [
                    { "id": "u2", "name": "Grace" },
                    { "id": "u1", "name": "Ada" }
                ]
            }),
            None,
        );

        let data = yield_update_sync(&global_ctx, sub_id);
        let users = data
            .get("users")
            .and_then(|value| value.as_array())
            .expect("users missing");
        let first = users
            .first()
            .and_then(|value| value.as_object())
            .expect("first user missing");
        assert_eq!(first.get("id"), Some(&json!("u2")));
    }
}

mod list_of_enums {
    use super::*;

    #[test]
    fn test_normalize() {
        let schema = r#"
            enum Status { OPEN CLOSED }
            type Query { statuses: [Status!]! }
        "#;
        let operation = r#"
            query TestOp { statuses }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "statuses": ["OPEN", "CLOSED"] }),
            None,
        );

        let root = root_record(&global_ctx);
        let statuses = expect_list(root.get("statuses").expect("statuses missing"));
        assert_eq!(statuses.len(), 2);
    }

    #[test]
    fn test_read() {
        let schema = r#"
            enum Status { OPEN CLOSED }
            type Query { statuses: [Status!]! }
        "#;
        let operation = r#"
            query TestOp { statuses }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "statuses": ["OPEN", "CLOSED"] }),
            None,
        );

        let root = root_record(&global_ctx);
        let statuses = expect_list(root.get("statuses").expect("statuses missing"));
        match &statuses[0] {
            CacheValue::Scalar(Value::String(val)) => assert_eq!(val, "OPEN"),
            other => panic!("expected enum scalar, got {other:?}"),
        }
    }

    #[test]
    fn test_subscribe() {
        let schema = r#"
            enum Status { OPEN CLOSED }
            type Query { statuses: [Status!]! }
        "#;
        let operation = r#"
            query TestOp { statuses }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        let initial = normalize(
            &global_ctx,
            &op_ctx,
            json!({ "statuses": ["OPEN", "CLOSED"] }),
            None,
        );
        let sub_id = subscribe(&global_ctx, &op_ctx, &initial);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "statuses": ["OPEN", "OPEN"] }),
            None,
        );

        let data = yield_update_sync(&global_ctx, sub_id);
        assert_eq!(data.get("statuses"), Some(&json!(["OPEN", "OPEN"])));
    }
}

mod list_of_unions {
    use super::*;

    #[test]
    fn test_normalize() {
        let schema = r#"
            type Query { results: [SearchResult!]! }
            union SearchResult = User | Admin
            type User { id: ID!, name: String! }
            type Admin { id: ID!, level: Int! }
        "#;
        let operation = r#"
            query TestOp {
                results {
                    __typename
                    ... on User { id name }
                    ... on Admin { id level }
                }
            }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({
                "results": [
                    { "__typename": "User", "id": "u1", "name": "Ada" },
                    { "__typename": "Admin", "id": "a1", "level": 5 }
                ]
            }),
            None,
        );

        let root = root_record(&global_ctx);
        let results = expect_list(root.get("results").expect("results missing"));
        expect_ref(&results[0], "User:u1");
        expect_ref(&results[1], "Admin:a1");
    }

    #[test]
    fn test_read() {
        let schema = r#"
            type Query { results: [SearchResult!]! }
            union SearchResult = User | Admin
            type User { id: ID!, name: String! }
            type Admin { id: ID!, level: Int! }
        "#;
        let operation = r#"
            query TestOp {
                results {
                    __typename
                    ... on User { id name }
                    ... on Admin { id level }
                }
            }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({
                "results": [
                    { "__typename": "User", "id": "u1", "name": "Ada" }
                ]
            }),
            None,
        );

        let user = record(&global_ctx, "User:u1");
        expect_scalar(&user, "name", json!("Ada"));
    }

    #[test]
    fn test_subscribe() {
        let schema = r#"
            type Query { results: [SearchResult!]! }
            union SearchResult = User | Admin
            type User { id: ID!, name: String! }
            type Admin { id: ID!, level: Int! }
        "#;
        let operation = r#"
            query TestOp {
                results {
                    __typename
                    ... on User { id name }
                    ... on Admin { id level }
                }
            }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        let initial = normalize(
            &global_ctx,
            &op_ctx,
            json!({
                "results": [
                    { "__typename": "User", "id": "u1", "name": "Ada" },
                    { "__typename": "Admin", "id": "a1", "level": 5 }
                ]
            }),
            None,
        );
        let sub_id = subscribe(&global_ctx, &op_ctx, &initial);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({
                "results": [
                    { "__typename": "Admin", "id": "a1", "level": 5 },
                    { "__typename": "User", "id": "u1", "name": "Ada" }
                ]
            }),
            None,
        );

        let data = yield_update_sync(&global_ctx, sub_id);
        let results = data
            .get("results")
            .and_then(|value| value.as_array())
            .expect("results missing");
        let first = results
            .first()
            .and_then(|value| value.as_object())
            .expect("first result missing");
        assert_eq!(first.get("__typename"), Some(&json!("Admin")));
    }
}

mod list_of_interfaces {
    use super::*;

    #[test]
    fn test_normalize() {
        let schema = r#"
            interface Node { id: ID! }
            type User implements Node { id: ID!, name: String! }
            type Query { nodes: [Node!]! }
        "#;
        let operation = r#"
            query TestOp {
                nodes {
                    __typename
                    id
                    ... on User { name }
                }
            }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({
                "nodes": [
                    { "__typename": "User", "id": "u1", "name": "Ada" }
                ]
            }),
            None,
        );

        let root = root_record(&global_ctx);
        let nodes = expect_list(root.get("nodes").expect("nodes missing"));
        expect_ref(&nodes[0], "User:u1");
    }

    #[test]
    fn test_read() {
        let schema = r#"
            interface Node { id: ID! }
            type User implements Node { id: ID!, name: String! }
            type Query { nodes: [Node!]! }
        "#;
        let operation = r#"
            query TestOp {
                nodes {
                    __typename
                    id
                    ... on User { name }
                }
            }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({
                "nodes": [
                    { "__typename": "User", "id": "u1", "name": "Ada" }
                ]
            }),
            None,
        );

        let user = record(&global_ctx, "User:u1");
        expect_scalar(&user, "name", json!("Ada"));
    }

    #[test]
    fn test_subscribe() {
        let schema = r#"
            interface Node { id: ID! }
            type User implements Node { id: ID!, name: String! }
            type Query { nodes: [Node!]! }
        "#;
        let operation = r#"
            query TestOp {
                nodes {
                    __typename
                    id
                    ... on User { name }
                }
            }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        let initial = normalize(
            &global_ctx,
            &op_ctx,
            json!({
                "nodes": [
                    { "__typename": "User", "id": "u1", "name": "Ada" }
                ]
            }),
            None,
        );
        let sub_id = subscribe(&global_ctx, &op_ctx, &initial);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({
                "nodes": [
                    { "__typename": "User", "id": "u1", "name": "Grace" }
                ]
            }),
            None,
        );

        let data = yield_update_sync(&global_ctx, sub_id);
        let nodes = data
            .get("nodes")
            .and_then(|value| value.as_array())
            .expect("nodes missing");
        let first = nodes
            .first()
            .and_then(|value| value.as_object())
            .expect("node missing");
        assert_eq!(first.get("name"), Some(&json!("Grace")));
    }
}

mod list_of_fragments {
    use super::*;

    #[test]
    fn test_normalize() {
        let schema = r#"
            type Query { users: [User!]! }
            type User { id: ID!, name: String! }
        "#;
        let operation = r#"
            fragment UserFields on User { id name }
            query TestOp { users { ...UserFields } }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "users": [{ "id": "u1", "name": "Ada" }] }),
            None,
        );

        let root = root_record(&global_ctx);
        let users = expect_list(root.get("users").expect("users missing"));
        expect_ref(&users[0], "User:u1");
    }

    #[test]
    fn test_read() {
        let schema = r#"
            type Query { users: [User!]! }
            type User { id: ID!, name: String! }
        "#;
        let operation = r#"
            fragment UserFields on User { id name }
            query TestOp { users { ...UserFields } }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "users": [{ "id": "u1", "name": "Ada" }] }),
            None,
        );

        let user = record(&global_ctx, "User:u1");
        expect_scalar(&user, "name", json!("Ada"));
    }

    #[test]
    fn test_subscribe() {
        let schema = r#"
            type Query { users: [User!]! }
            type User { id: ID!, name: String! }
        "#;
        let operation = r#"
            fragment UserFields on User { id name }
            query TestOp { users { ...UserFields } }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        let initial = normalize(
            &global_ctx,
            &op_ctx,
            json!({ "users": [{ "id": "u1", "name": "Ada" }] }),
            None,
        );
        let sub_id = subscribe(&global_ctx, &op_ctx, &initial);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "users": [{ "id": "u1", "name": "Grace" }] }),
            None,
        );

        let data = yield_update_sync(&global_ctx, sub_id);
        let users = data
            .get("users")
            .and_then(|value| value.as_array())
            .expect("users missing");
        let first = users
            .first()
            .and_then(|value| value.as_object())
            .expect("user missing");
        assert_eq!(first.get("name"), Some(&json!("Grace")));
    }
}

mod nested_list {
    use super::*;

    #[test]
    fn test_normalize() {
        let schema = r#"
            type Query { matrix: [[Int!]!]! }
        "#;
        let operation = r#"
            query TestOp { matrix }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "matrix": [[1, 2], [3, 4]] }),
            None,
        );

        let root = root_record(&global_ctx);
        let matrix = expect_list(root.get("matrix").expect("matrix missing"));
        assert_eq!(matrix.len(), 2);
    }

    #[test]
    fn test_read() {
        let schema = r#"
            type Query { matrix: [[Int!]!]! }
        "#;
        let operation = r#"
            query TestOp { matrix }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "matrix": [[1, 2], [3, 4]] }),
            None,
        );

        let root = root_record(&global_ctx);
        let matrix = expect_list(root.get("matrix").expect("matrix missing"));
        let row = expect_list(&matrix[0]);
        match &row[1] {
            CacheValue::Scalar(Value::Number(val)) => assert_eq!(val.as_i64(), Some(2)),
            other => panic!("expected scalar int, got {other:?}"),
        }
    }

    #[test]
    fn test_subscribe() {
        let schema = r#"
            type Query { matrix: [[Int!]!]! }
        "#;
        let operation = r#"
            query TestOp { matrix }
        "#;
        let (global_ctx, op_ctx) = build_ctx(schema, operation);
        let initial = normalize(
            &global_ctx,
            &op_ctx,
            json!({ "matrix": [[1, 2], [3, 4]] }),
            None,
        );
        let sub_id = subscribe(&global_ctx, &op_ctx, &initial);
        normalize(
            &global_ctx,
            &op_ctx,
            json!({ "matrix": [[1, 3], [3, 4]] }),
            None,
        );

        let data = yield_update_sync(&global_ctx, sub_id);
        assert_eq!(data.get("matrix"), Some(&json!([[1, 3], [3, 4]])));
    }
}

mod input_scalar {
    use super::*;

    #[test]
    fn test_normalize() {
        let schema = r#"
            type Query { result(term: String!): Result }
            type Result { id: ID! }
        "#;
        let operation = r#"
            query TestOp($term: String!) {
                result(term: $term) { id }
            }
        "#;
        normalize_input_case(
            schema,
            operation,
            vars(&[("term", Value::String("foo".to_string()))]),
            r#"result({"term":"foo"})"#,
        );
    }
}

mod input_custom_scalar {
    use super::*;

    #[test]
    fn test_normalize() {
        let schema = r#"
            scalar Point
            type Query { result(point: Point!): Result }
            type Result { id: ID! }
        "#;
        let operation = r#"
            query TestOp($point: Point!) {
                result(point: $point) { id }
            }
        "#;
        normalize_input_case(
            schema,
            operation,
            vars(&[("point", Value::String("POINT (1,2)".to_string()))]),
            r#"result({"point":"POINT (1,2)"})"#,
        );
    }
}

mod input_object {
    use super::*;

    #[test]
    fn test_normalize() {
        let schema = r#"
            input Filter { limit: Int!, active: Boolean! }
            type Query { result(filter: Filter!): Result }
            type Result { id: ID! }
        "#;
        let operation = r#"
            query TestOp($filter: Filter!) {
                result(filter: $filter) { id }
            }
        "#;
        normalize_input_case(
            schema,
            operation,
            vars(&[("filter", json!({ "limit": 10, "active": true }))]),
            r#"result({"filter":{"active":true,"limit":10}})"#,
        );
    }
}

mod input_enum {
    use super::*;

    #[test]
    fn test_normalize() {
        let schema = r#"
            enum Status { OPEN CLOSED }
            type Query { result(status: Status!): Result }
            type Result { id: ID! }
        "#;
        let operation = r#"
            query TestOp($status: Status!) {
                result(status: $status) { id }
            }
        "#;
        normalize_input_case(
            schema,
            operation,
            vars(&[("status", Value::String("OPEN".to_string()))]),
            r#"result({"status":"OPEN"})"#,
        );
    }
}

mod input_list_scalar {
    use super::*;

    #[test]
    fn test_normalize() {
        let schema = r#"
            type Query { result(values: [Int!]!): Result }
            type Result { id: ID! }
        "#;
        let operation = r#"
            query TestOp($values: [Int!]!) {
                result(values: $values) { id }
            }
        "#;
        normalize_input_case(
            schema,
            operation,
            vars(&[("values", json!([1, 2, 3]))]),
            r#"result({"values":[1,2,3]})"#,
        );
    }
}

mod input_list_custom_scalar {
    use super::*;

    #[test]
    fn test_normalize() {
        let schema = r#"
            scalar Point
            type Query { result(points: [Point!]!): Result }
            type Result { id: ID! }
        "#;
        let operation = r#"
            query TestOp($points: [Point!]!) {
                result(points: $points) { id }
            }
        "#;
        normalize_input_case(
            schema,
            operation,
            vars(&[("points", json!(["POINT (1,1)", "POINT (2,2)"]))]),
            r#"result({"points":["POINT (1,1)","POINT (2,2)"]})"#,
        );
    }
}

mod input_list_object {
    use super::*;

    #[test]
    fn test_normalize() {
        let schema = r#"
            input Filter { limit: Int!, active: Boolean! }
            type Query { result(filters: [Filter!]!): Result }
            type Result { id: ID! }
        "#;
        let operation = r#"
            query TestOp($filters: [Filter!]!) {
                result(filters: $filters) { id }
            }
        "#;
        normalize_input_case(
            schema,
            operation,
            vars(&[(
                "filters",
                json!([
                    { "limit": 1, "active": true },
                    { "limit": 2, "active": false }
                ]),
            )]),
            r#"result({"filters":[{"active":true,"limit":1},{"active":false,"limit":2}]})"#,
        );
    }
}

mod input_list_enum {
    use super::*;

    #[test]
    fn test_normalize() {
        let schema = r#"
            enum Status { OPEN CLOSED }
            type Query { result(statuses: [Status!]!): Result }
            type Result { id: ID! }
        "#;
        let operation = r#"
            query TestOp($statuses: [Status!]!) {
                result(statuses: $statuses) { id }
            }
        "#;
        normalize_input_case(
            schema,
            operation,
            vars(&[("statuses", json!(["OPEN", "CLOSED"]))]),
            r#"result({"statuses":["OPEN","CLOSED"]})"#,
        );
    }
}

mod fragment_subscriptions {
    use super::*;

    fn anchor_from_observed_ref<'a>(
        obj: &'a serde_json::Map<String, Value>,
        frag_name: &str,
    ) -> &'a str {
        obj.get(&format!("${frag_name}"))
            .and_then(|v| v.as_object())
            .and_then(|o| o.get("__shalom_observed_ref"))
            .and_then(|v| v.as_object())
            .and_then(|o| o.get("anchor"))
            .and_then(|v| v.as_str())
            .unwrap_or_else(|| panic!("${frag_name} anchor missing"))
    }

    #[test]
    fn nested_observed_fragments_keep_dependencies_with_their_owners() {
        let schema = r#"
            type Query { items: [Item!]! }
            type Item { id: ID!, name: String!, pet: Pet! }
            type Pet { name: String! }
        "#;
        let operation = r#"
            fragment PetFields on Pet @observe { name }
            fragment ItemFields on Item @observe { id name pet { ...PetFields } }
            query Items { items { ...ItemFields } }
        "#;
        let (runtime, op_ctx) = build_ctx(schema, operation);
        let initial = normalize(
            &runtime,
            &op_ctx,
            json!({ "items": [{ "id": "1", "name": "Ada", "pet": { "name": "Milo" } }] }),
            None,
        );
        let item = initial.data["items"][0].as_object().unwrap();
        let item_anchor = anchor_from_observed_ref(item, "ItemFields");
        let pet_anchor =
            anchor_from_observed_ref(item["pet"].as_object().expect("pet object"), "PetFields");

        let operation_id =
            runtime.create_operation_subscription(op_ctx, None, ExecutionPolicy::CacheFirst);
        let item_id = runtime
            .observe_fragment(ObservedRef {
                observable_id: "ItemFields".to_string(),
                anchor: item_anchor.to_string(),
            })
            .unwrap();
        let pet_id = runtime
            .observe_fragment(ObservedRef {
                observable_id: "PetFields".to_string(),
                anchor: pet_anchor.to_string(),
            })
            .unwrap();

        let observers = runtime.all_observers();
        let operation = observers
            .iter()
            .find(|observer| observer.name == "Items")
            .unwrap();
        assert_eq!(operation.watched_keys, ["ROOT_QUERY.items"]);
        let item = observers
            .iter()
            .find(|observer| observer.name == "ItemFields")
            .unwrap();
        assert!(item.watched_keys.contains(&"Item:1.name".to_string()));
        assert!(!item.watched_keys.contains(&"Item:1.pet.name".to_string()));
        let pet = observers
            .iter()
            .find(|observer| observer.name == "PetFields")
            .unwrap();
        assert!(pet.watched_keys.contains(&"Item:1.pet.name".to_string()));

        runtime.unsubscribe(&operation_id);
        runtime.unsubscribe(&item_id);
        runtime.unsubscribe(&pet_id);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn parent_keeps_watching_a_field_also_read_by_a_nested_observed_fragment() {
        let schema = r#"
            type Query { item: Item! }
            type Item { id: ID!, aObserved: Pet!, zDirect: Pet! }
            type Pet { id: ID!, name: String! }
        "#;
        let operation = r#"
            fragment PetFields on Pet @observe { id name }
            fragment ItemFields on Item @observe {
                id
                aObserved { ...PetFields }
                zDirect { id name }
            }
            query Item { item { ...ItemFields } }
        "#;
        let (runtime, op_ctx) = build_ctx(schema, operation);
        let data = |name: &str| {
            json!({
                "item": {
                    "id": "1",
                    "aObserved": { "id": "1", "name": name },
                    "zDirect": { "id": "1", "name": name }
                }
            })
        };
        normalize(&runtime, &op_ctx, data("Milo"), None);
        let item_id = runtime
            .observe_fragment(ObservedRef {
                observable_id: "ItemFields".into(),
                anchor: "Item:1".into(),
            })
            .unwrap();
        let pet_id = runtime
            .observe_fragment(ObservedRef {
                observable_id: "PetFields".into(),
                anchor: "Pet:1".into(),
            })
            .unwrap();
        let mut item_stream = runtime.subscription_stream(&item_id).unwrap();
        let mut pet_stream = runtime.subscription_stream(&pet_id).unwrap();
        item_stream.next().await.unwrap().unwrap();
        pet_stream.next().await.unwrap().unwrap();

        let observers = runtime.all_observers();
        let item = observers.iter().find(|o| o.name == "ItemFields").unwrap();
        assert!(item.watched_keys.contains(&"Pet:1.name".into()));

        normalize(&runtime, &op_ctx, data("Luna"), None);
        let item_update = tokio::time::timeout(Duration::from_secs(1), item_stream.next())
            .await
            .expect("parent should invalidate on its shared field")
            .unwrap()
            .unwrap();
        assert_eq!(item_update.data["zDirect"]["name"], "Luna");
        let pet_update = tokio::time::timeout(Duration::from_secs(1), pet_stream.next())
            .await
            .expect("nested fragment should still invalidate")
            .unwrap()
            .unwrap();
        assert_eq!(pet_update.data["name"], "Luna");
        runtime.unsubscribe(&item_id);
        runtime.unsubscribe(&pet_id);
    }

    #[test]
    fn test_fragment_subscription_by_id() {
        let schema = r#"
            type Query { person: Person }
            type Person { id: ID!, name: String }
        "#;
        let operation = r#"
            fragment PersonFrag on Person @observe { id name }
            query GetPerson { person { ...PersonFrag } }
        "#;
        let (runtime, op_ctx) = build_ctx(schema, operation);
        let initial = normalize(
            &runtime,
            &op_ctx,
            json!({ "person": { "id": "1", "name": "Ana" } }),
            None,
        );
        let data = initial.data;
        let person = data.get("person").expect("person missing");
        let person_obj = person.as_object().expect("person object");
        let anchor_ref = anchor_from_observed_ref(person_obj, "PersonFrag").to_string();
        let sub_id = runtime
            .observe_fragment(ObservedRef {
                observable_id: "PersonFrag".to_string(),
                anchor: anchor_ref.clone(),
            })
            .expect("subscribe");
        // trigger an update
        normalize(
            &runtime,
            &op_ctx,
            json!({ "person": { "id": "1", "name": "Bea" } }),
            None,
        );

        // n=2: observe_fragment emits initial cached value first, then the update
        let data = yield_nth_update_sync(&runtime, sub_id, 2);
        let obj = data.as_object().expect("fragment data object");
        assert_eq!(obj.get("name"), Some(&json!("Bea")));
    }

    #[test]
    fn test_fragment_subscription_by_path() {
        let schema = r#"
            type Query { person: Person }
            type Person { id: ID!, pet: Pet }
            type Pet { name: String }
        "#;
        let operation = r#"
            fragment PetFrag on Pet @observe { name }
            query GetPerson { person { id pet { ...PetFrag } } }
        "#;
        let (runtime, op_ctx) = build_ctx(schema, operation);
        let initial = normalize(
            &runtime,
            &op_ctx,
            json!({ "person": { "id": "1", "pet": { "name": "Coco" } } }),
            None,
        );
        let data = initial.data;
        let person = data.get("person").expect("person missing");
        let person_obj = person.as_object().expect("person object");
        let pet = person_obj.get("pet").expect("pet missing");
        let pet_obj = pet.as_object().expect("pet object");
        let root_ref = anchor_from_observed_ref(pet_obj, "PetFrag").to_string();
        let sub_id = runtime
            .observe_fragment(ObservedRef {
                observable_id: "PetFrag".to_string(),
                anchor: root_ref.clone(),
            })
            .expect("subscribe");
        normalize(
            &runtime,
            &op_ctx,
            json!({ "person": { "id": "1", "pet": { "name": "Milo" } } }),
            None,
        );

        // n=2: observe_fragment emits initial cached value first, then the update
        let data = yield_nth_update_sync(&runtime, sub_id, 2);
        let obj = data.as_object().expect("fragment data object");
        assert_eq!(obj.get("name"), Some(&json!("Milo")));
    }

    #[test]
    fn operation_with_observed_fragment_emits_after_warmed_entity_is_completed() {
        let schema = r#"
            type Query { site(id: ID!): Site }
            type Site {
                id: ID!
                name: String!
                routes: String!
                equipment: [String!]!
            }
        "#;

        let operations = r#"
            fragment SiteInfo on Site @observe {
                id
                name
                routes
                equipment
            }

            query SiteSummary {
                site(id: "1") {
                    id
                    name
                }
            }

            query SiteDetails {
                site(id: "1") {
                    ...SiteInfo
                }
            }
        "#;

        let schema_ctx = parse_schema(schema).unwrap();
        let config = ShalomConfig::default();
        let global_ctx = ShalomGlobalContext::new(schema_ctx, config, std::path::PathBuf::from(""));
        register_fragments_from_document(
            &global_ctx,
            operations,
            &std::path::PathBuf::from("ops.graphql"),
            false,
        )
        .expect("register fragments");
        let ops = parse_document(
            &global_ctx,
            operations,
            &std::path::PathBuf::from("ops.graphql"),
        )
        .unwrap();
        let site_summary = ops.get("SiteSummary").unwrap().clone();
        let site_details = ops.get("SiteDetails").unwrap().clone();
        let runtime = ShalomRuntime::new(global_ctx);

        normalize(
            &runtime,
            &site_summary,
            json!({ "site": { "id": "1", "name": "North" } }),
            None,
        );

        let sub_id =
            runtime.create_operation_subscription(site_details, None, ExecutionPolicy::CacheFirst);
        let mut updates = runtime.subscription_stream(&sub_id).unwrap();

        normalize(
            &runtime,
            &ops.get("SiteDetails").unwrap().clone(),
            json!({
                "site": {
                    "id": "1",
                    "name": "North",
                    "routes": "main",
                    "equipment": ["horn"]
                }
            }),
            None,
        );

        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let update = rt
            .block_on(async {
                tokio::time::timeout(Duration::from_millis(50), updates.next()).await
            })
            .expect("observed-fragment operation should emit when missing fields are filled")
            .expect("stream should yield")
            .expect("stream error");

        assert_eq!(update.operation_id.as_deref(), Some("SiteDetails"));
        let site = update
            .data
            .get("site")
            .and_then(|value| value.as_object())
            .expect("site object");
        assert_eq!(anchor_from_observed_ref(site, "SiteInfo"), "Site:1",);

        runtime.unsubscribe(&sub_id);
    }

    #[test]
    fn test_updates_across_different_operations() {
        let schema = r#"
            type Query {
                sharedValue: Int
                otherValue: String
            }
        "#;

        let operations = r#"
            query Op1 { sharedValue }
            query Op2 { sharedValue otherValue }
        "#;

        let schema_ctx = parse_schema(schema).unwrap();
        let config = ShalomConfig::default();
        let global_ctx = ShalomGlobalContext::new(schema_ctx, config, std::path::PathBuf::from(""));
        let ops = parse_document(
            &global_ctx,
            operations,
            &std::path::PathBuf::from("ops.graphql"),
        )
        .unwrap();

        let op1 = ops.get("Op1").unwrap().clone();
        let op2 = ops.get("Op2").unwrap().clone();

        let runtime = ShalomRuntime::new(global_ctx);

        let result1 = normalize(
            &runtime,
            &op1,
            serde_json::json!({ "sharedValue": 42 }),
            None,
        );
        assert!(result1.changed.contains("ROOT_QUERY.sharedValue"));

        let sub_id =
            runtime.create_operation_subscription(op1.clone(), None, ExecutionPolicy::NetworkFirst);
        let mut updates = runtime.subscription_stream(&sub_id).unwrap();

        let result2 = normalize(
            &runtime,
            &op2,
            serde_json::json!({ "sharedValue": 99, "otherValue": "hello" }),
            None,
        );
        assert!(result2.changed.contains("ROOT_QUERY.sharedValue"));
        assert!(result2.changed.contains("ROOT_QUERY.otherValue"));

        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            use tokio_stream::StreamExt;
            let update = updates
                .next()
                .await
                .expect("Stream should yield")
                .expect("Stream error");

            assert_eq!(
                update.data,
                serde_json::json!({
                    "sharedValue": 99
                })
            );
            assert_eq!(update.operation_id.as_deref(), Some("Op1"));
        });
    }
}

mod incomplete_cache_emissions {
    use super::*;

    #[test]
    fn operation_update_is_skipped_when_cache_shape_is_incomplete() {
        let schema = r#"
            type Query {
                siteActivationModeConfigs: [SiteActivationModeConfig!]!
            }

            type SiteActivationModeConfig {
                id: ID!
                name: String!
                levels: [ActivationLevel!]!
            }

            type ActivationLevel {
                name: String!
                nvr: NvrActivationMode!
            }

            union NvrActivationMode = NvrActivationModeActive | NvrActivationModeNeutral

            type NvrActivationModeActive {
                systemType: String!
                ignoredChannels: [Int!]!
            }

            type NvrActivationModeNeutral {
                systemType: String!
            }
        "#;
        let operations = r#"
            query ShallowConfigs {
                siteActivationModeConfigs {
                    id
                    name
                }
            }

            query FullConfigs {
                siteActivationModeConfigs {
                    id
                    name
                    levels {
                        name
                        nvr {
                            __typename
                            ... on NvrActivationModeActive {
                                systemType
                                ignoredChannels
                            }
                            ... on NvrActivationModeNeutral {
                                systemType
                            }
                        }
                    }
                }
            }
        "#;

        let schema_ctx = parse_schema(schema).unwrap();
        let config = ShalomConfig::default();
        let global_ctx = ShalomGlobalContext::new(schema_ctx, config, std::path::PathBuf::from(""));
        let ops = parse_document(
            &global_ctx,
            operations,
            &std::path::PathBuf::from("ops.graphql"),
        )
        .unwrap();

        let shallow_configs = ops.get("ShallowConfigs").unwrap().clone();
        let full_configs = ops.get("FullConfigs").unwrap().clone();
        let runtime = ShalomRuntime::new(global_ctx);

        normalize(
            &runtime,
            &shallow_configs,
            json!({
                "siteActivationModeConfigs": [
                    { "id": "cfg1", "name": "regular" }
                ]
            }),
            None,
        );

        let sub_id = runtime.create_operation_subscription(
            full_configs,
            None,
            ExecutionPolicy::NetworkFirst,
        );
        let mut updates = runtime.subscription_stream(&sub_id).unwrap();

        normalize(
            &runtime,
            &shallow_configs,
            json!({
                "siteActivationModeConfigs": [
                    { "id": "cfg1", "name": "regular changed" }
                ]
            }),
            None,
        );

        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let update = rt.block_on(async {
            tokio::time::timeout(Duration::from_millis(50), updates.next()).await
        });
        assert!(
            update.is_err(),
            "incomplete cached FullConfigs shape should not be emitted"
        );

        runtime.unsubscribe(&sub_id);
    }
}

#[test]
fn subscriber_index_notifies_only_the_changed_operation() {
    let schema = r#"
        type Query { a: Int, b: Int }
    "#;
    let operations = r#"
        query A { a }
        query B { b }
    "#;

    let schema_ctx = parse_schema(schema).unwrap();
    let global_ctx = ShalomGlobalContext::new(
        schema_ctx,
        ShalomConfig::default(),
        std::path::PathBuf::from("schema.graphql"),
    );
    let ops = parse_document(
        &global_ctx,
        operations,
        &std::path::PathBuf::from("ops.graphql"),
    )
    .unwrap();
    let op_a = ops.get("A").unwrap().clone();
    let op_b = ops.get("B").unwrap().clone();
    let runtime = ShalomRuntime::new(global_ctx);

    normalize(&runtime, &op_a, json!({ "a": 1 }), None);
    normalize(&runtime, &op_b, json!({ "b": 1 }), None);
    let sub_a =
        runtime.create_operation_subscription(op_a.clone(), None, ExecutionPolicy::CacheFirst);
    let sub_b = runtime.create_operation_subscription(op_b, None, ExecutionPolicy::CacheFirst);
    let mut updates_a = runtime.subscription_stream(&sub_a).unwrap();
    let mut updates_b = runtime.subscription_stream(&sub_b).unwrap();

    normalize(&runtime, &op_a, json!({ "a": 2 }), None);

    let tokio_rt = Builder::new_current_thread().enable_all().build().unwrap();
    tokio_rt.block_on(async {
        updates_a.next().await.unwrap().unwrap();
        updates_b.next().await.unwrap().unwrap();
        let update_a = updates_a.next().await.unwrap().unwrap();
        assert_eq!(update_a.data["a"], json!(2));
        assert!(
            tokio::time::timeout(Duration::from_millis(20), updates_b.next())
                .await
                .is_err(),
            "the unchanged operation must not be notified"
        );
    });

    assert_eq!(runtime.key_subscribers("ROOT_QUERY.a").len(), 1);
    assert_eq!(runtime.key_subscribers("ROOT_QUERY.b").len(), 1);
    runtime.unsubscribe(&sub_a);
    runtime.unsubscribe(&sub_b);
    assert!(runtime.key_subscribers("ROOT_QUERY.a").is_empty());
    assert!(runtime.key_subscribers("ROOT_QUERY.b").is_empty());
}

#[test]
fn invalid_nested_response_preserves_existing_cache_records() {
    let schema = r#"
        type Query { user: User }
        type User {
            id: ID!
            name: String!
            friends: [User!]!
        }
    "#;
    let operation = r#"
        query GetUser {
            user {
                id
                name
                friends { id name }
            }
        }
    "#;
    let (runtime, op_ctx) = build_ctx(schema, operation);
    normalize(
        &runtime,
        &op_ctx,
        json!({
            "user": {
                "id": "1",
                "name": "Ada",
                "friends": [{ "id": "2", "name": "Grace" }]
            }
        }),
        None,
    );
    let root_before = record(&runtime, "ROOT_QUERY");
    let user_before = record(&runtime, "User:1");

    let error = runtime
        .normalize(
            &op_ctx,
            json!({
                "user": {
                    "id": "1",
                    "name": "corrupt",
                    "friends": { "id": "not-a-list" }
                }
            }),
            None,
        )
        .expect_err("invalid nested data must fail normalization");

    assert!(
        error
            .to_string()
            .contains("expected list for field friends")
    );
    assert_eq!(record(&runtime, "ROOT_QUERY"), root_before);
    assert_eq!(record(&runtime, "User:1"), user_before);
    assert_eq!(
        runtime.read_from_cache(&op_ctx, None).unwrap().data,
        json!({
            "user": {
                "id": "1",
                "name": "Ada",
                "friends": [{ "id": "2", "name": "Grace" }]
            }
        })
    );
}

#[test]
fn partial_query_does_not_drop_unselected_fields_from_existing_entity() {
    let schema = r#"
        type User {
            id: ID!
            name: String!
            description: String
        }
        type Company {
            id: ID!
            employees: [User!]!
        }
        type Query {
            users: [User!]!
            company: Company!
        }
    "#;
    let ops = r#"
        query GetUsers {
            users {
                id
                name
                description
            }
        }
        query GetCompany {
            company {
                id
                employees {
                    id
                }
            }
        }
    "#;
    let schema_ctx = parse_schema(schema).expect("schema parse failed");
    let global_ctx = ShalomGlobalContext::new(
        schema_ctx,
        ShalomConfig::default(),
        PathBuf::from("schema.graphql"),
    );
    let parsed_ops = parse_document(&global_ctx, ops, &PathBuf::from("ops.graphql")).unwrap();
    let runtime = ShalomRuntime::new(global_ctx);
    runtime.register_operation(ops).unwrap();

    let get_users_op = parsed_ops.get("GetUsers").unwrap();
    let get_company_op = parsed_ops.get("GetCompany").unwrap();

    // 1. First query normalizes User:1 with all fields
    runtime
        .normalize(
            get_users_op,
            json!({
                "users": [
                    { "id": "1", "name": "Ada", "description": "Mathematician" }
                ]
            }),
            None,
        )
        .expect("normalize users");

    let user_record_initial = record(&runtime, "User:1");
    expect_scalar(&user_record_initial, "name", json!("Ada"));
    expect_scalar(&user_record_initial, "description", json!("Mathematician"));

    // 2. Second query reaches User:1 under company.employees with ONLY `id`
    runtime
        .normalize(
            get_company_op,
            json!({
                "company": {
                    "id": "100",
                    "employees": [
                        { "id": "1" }
                    ]
                }
            }),
            None,
        )
        .expect("normalize company");

    // 3. User:1 must still have `name` and `description`!
    let user_record_after = record(&runtime, "User:1");
    expect_scalar(&user_record_after, "name", json!("Ada"));
    expect_scalar(&user_record_after, "description", json!("Mathematician"));

    // 4. Reading GetUsers from cache must succeed with zero missing refs
    let cached_users = runtime
        .try_read_operation("GetUsers", None)
        .expect("try_read_operation")
        .expect("cache hit");

    assert_eq!(
        cached_users,
        json!({
            "users": [
                { "id": "1", "name": "Ada", "description": "Mathematician" }
            ]
        })
    );
}

#[test]
fn test_keyed_entity_replaces_inline_object_without_field_leak() {
    let schema = r#"
        schema { query: Query }
        type Query {
            currentProfile: Profile
        }
        type Profile {
            id: ID
            name: String
            bio: String
        }
    "#;

    let op1 = r#"
        query GetFullProfile {
            currentProfile {
                name
                bio
            }
        }
    "#;
    let op2 = r#"
        query GetPartialProfile {
            currentProfile {
                id
                name
            }
        }
    "#;

    let ops = format!("{}\n{}", op1, op2);
    let schema_ctx = parse_schema(schema).expect("schema parse failed");
    let global_ctx = ShalomGlobalContext::new(
        schema_ctx,
        ShalomConfig::default(),
        PathBuf::from("schema.graphql"),
    );
    let parsed_ops = parse_document(&global_ctx, &ops, &PathBuf::from("ops.graphql")).unwrap();
    let runtime = ShalomRuntime::new(global_ctx);
    runtime.register_operation(&ops).unwrap();

    let get_full_op = parsed_ops.get("GetFullProfile").unwrap();
    let get_partial_op = parsed_ops.get("GetPartialProfile").unwrap();

    // 1. Initial response has an inline profile without an id
    runtime
        .normalize(
            get_full_op,
            json!({
                "currentProfile": {
                    "name": "Anonymous Guest",
                    "bio": "Visiting the site"
                }
            }),
            None,
        )
        .expect("normalize full profile");

    // 2. Next response replaces it with a new entity that has an ID, using a query that only selects id and name
    runtime
        .normalize(
            get_partial_op,
            json!({
                "currentProfile": {
                    "id": "user-42",
                    "name": "Alice"
                }
            }),
            None,
        )
        .expect("normalize partial profile");

    // 3. The newly keyed entity Profile:user-42 must NOT have inherited "bio" from the inline object
    let profile_record = record(&runtime, "Profile:user-42");
    expect_scalar(&profile_record, "name", json!("Alice"));
    assert!(
        profile_record.get("bio").is_none(),
        "Fields from unkeyed inline object must not leak into newly keyed entity"
    );
}

// ---------------------------------------------------------------------------
// delete — entity deletion from normalized cache
// ---------------------------------------------------------------------------

#[tokio::test]
async fn delete_removes_entity_and_notifies_list_observers() {
    let schema = r#"
        type Query { users: [User!]! }
        type User { id: ID!, name: String! }
    "#;
    let operation = r#"
        query GetUsers @observe {
            users { id name }
        }
    "#;
    let runtime = ShalomRuntime::init(schema, vec![], Default::default()).unwrap();
    runtime.register_operation(operation).unwrap();

    let query_op = runtime.operation_by_name("GetUsers").unwrap();
    runtime
        .normalize(
            &query_op,
            json!({
                "users": [
                    { "id": "1", "name": "Alice" },
                    { "id": "2", "name": "Bob" }
                ]
            }),
            None,
        )
        .unwrap();

    let sub_id =
        runtime.create_operation_subscription(query_op.clone(), None, ExecutionPolicy::CacheFirst);

    let mut stream = runtime.subscription_stream(&sub_id).unwrap();
    let initial = stream.next().await.unwrap().unwrap();
    assert_eq!(initial.data["users"].as_array().unwrap().len(), 2);

    assert!(!runtime.delete("999").unwrap());
    assert!(runtime.delete("1").unwrap());

    let update = stream.next().await.unwrap().unwrap();
    let remaining_users = update.data["users"].as_array().unwrap();
    assert_eq!(remaining_users.len(), 1);
    assert_eq!(remaining_users[0]["id"], "2");
    assert_eq!(remaining_users[0]["name"], "Bob");

    let cache = runtime.cache();
    let cache = cache.lock();
    assert!(cache.get("User:1").is_none());
    assert!(cache.get("User:2").is_some());
    drop(cache);

    assert!(!runtime.delete("1").unwrap());
}

#[tokio::test]
async fn delete_removes_entity_and_notifies_single_item_observers() {
    let schema = r#"
        type Query { user(id: ID!): User }
        type User { id: ID! name: String! }
    "#;
    let query_op = r#"
        query GetUser($id: ID!) @observe {
            user(id: $id) { id name }
        }
    "#;
    let runtime = ShalomRuntime::init(schema, vec![], Default::default()).unwrap();
    runtime.register_operation(query_op).unwrap();
    let query_op = runtime.operation_by_name("GetUser").unwrap();
    let query_vars = vars(&[("id", json!("1"))]);

    runtime
        .normalize(
            &query_op,
            json!({ "user": { "id": "1", "name": "Alice" } }),
            Some(&query_vars),
        )
        .unwrap();

    let sub_id = runtime.create_operation_subscription(
        query_op.clone(),
        Some(query_vars.clone()),
        ExecutionPolicy::CacheFirst,
    );

    let mut stream = runtime.subscription_stream(&sub_id).unwrap();
    let initial = stream.next().await.unwrap().unwrap();
    assert_eq!(initial.data["user"]["name"], "Alice");

    assert!(runtime.delete("1").unwrap());
    assert!(!runtime.delete("1").unwrap());

    let update = stream.next().await.unwrap().unwrap();
    assert!(update.data["user"].is_null());

    let cache = runtime.cache();
    let cache = cache.lock();
    assert!(cache.get("User:1").is_none());
}

#[tokio::test]
async fn delete_shifts_subsequent_list_path_locators() {
    let schema = r#"
        type Query { nodes: [Node!]! }
        union Node = User | Note
        type User { id: ID!, name: String! }
        type Note { text: String! }
    "#;
    let operation = r#"
        query GetNodes @observe {
            nodes {
                __typename
                ... on User { id name }
                ... on Note { text }
            }
        }
    "#;
    let runtime = ShalomRuntime::init(schema, vec![], Default::default()).unwrap();
    runtime.register_operation(operation).unwrap();

    let query_op = runtime.operation_by_name("GetNodes").unwrap();
    runtime
        .normalize(
            &query_op,
            json!({
                "nodes": [
                    { "__typename": "User", "id": "1", "name": "Alice" },
                    { "__typename": "Note", "text": "Hello" }
                ]
            }),
            None,
        )
        .unwrap();

    let cache = runtime.cache();
    {
        let cache_guard = cache.lock();
        let loc = cache_guard
            .ref_locator("ROOT_QUERY.nodes[1]")
            .expect("locator for index 1");
        assert_eq!(
            loc.path,
            vec![
                shalom_runtime::cache::LocatorSegment::Field("nodes".into()),
                shalom_runtime::cache::LocatorSegment::Index(1),
            ]
        );
    }

    assert!(runtime.delete("1").unwrap());

    {
        let cache_guard = cache.lock();
        assert!(cache_guard.ref_locator("ROOT_QUERY.nodes[1]").is_none());
        let shifted_loc = cache_guard
            .ref_locator("ROOT_QUERY.nodes[0]")
            .expect("shifted locator for index 0");
        assert_eq!(
            shifted_loc.path,
            vec![
                shalom_runtime::cache::LocatorSegment::Field("nodes".into()),
                shalom_runtime::cache::LocatorSegment::Index(0),
            ]
        );
        let resolved = cache_guard
            .resolve_locator_ref(shifted_loc)
            .expect("resolved value");
        if let shalom_runtime::cache::CacheValue::Object(map) = resolved {
            assert_eq!(
                map.get("text"),
                Some(&shalom_runtime::cache::CacheValue::Scalar(json!("Hello")))
            );
        } else {
            panic!("expected Object");
        }
    }
}

#[tokio::test]
async fn delete_non_null_reference_suppresses_broken_emission() {
    let schema = r#"
        type Query { post(id: ID!): Post }
        type Post { id: ID! author: User! }
        type User { id: ID! name: String! }
    "#;
    let operation = r#"
        query GetPost($id: ID!) @observe {
            post(id: $id) {
                id
                author { id name }
            }
        }
    "#;
    let runtime = ShalomRuntime::init(schema, vec![], Default::default()).unwrap();
    runtime.register_operation(operation).unwrap();

    let query_op = runtime.operation_by_name("GetPost").unwrap();
    let query_vars = vars(&[("id", json!("1"))]);
    runtime
        .normalize(
            &query_op,
            json!({
                "post": {
                    "id": "1",
                    "author": { "id": "7", "name": "Alice" }
                }
            }),
            Some(&query_vars),
        )
        .unwrap();

    let sub_id = runtime.create_operation_subscription(
        query_op.clone(),
        Some(query_vars.clone()),
        ExecutionPolicy::CacheFirst,
    );
    let mut stream = runtime.subscription_stream(&sub_id).unwrap();
    let initial = stream.next().await.unwrap().unwrap();
    assert_eq!(initial.data["post"]["author"]["name"], "Alice");

    assert!(runtime.delete("7").unwrap());

    // Subscription must not emit an illegal payload where author is null.
    let timeout = tokio::time::timeout(std::time::Duration::from_millis(50), stream.next()).await;
    assert!(
        timeout.is_err(),
        "broken non-null emission must be suppressed"
    );
}

#[tokio::test]
async fn absent_fragment_survives_unrelated_normalization() {
    let schema = r#"
        type Query { user(id: ID!): User }
        type User { id: ID! name: String! }
    "#;
    let fragment = "fragment UserFields on User @observe { id name }";
    let runtime =
        ShalomRuntime::init(schema, vec![fragment.to_string()], Default::default()).unwrap();
    let query_op = runtime
        .register_operation("query GetUser($id: ID!) { user(id: $id) { id name } }")
        .unwrap();
    let sub_id = runtime
        .observe_fragment(ObservedRef {
            observable_id: "UserFields".to_string(),
            anchor: "User:7".to_string(),
        })
        .unwrap();
    let mut stream = runtime.subscription_stream(&sub_id).unwrap();

    runtime
        .normalize(
            &query_op,
            json!({ "user": { "id": "8", "name": "Bob" } }),
            Some(&vars(&[("id", json!("8"))])),
        )
        .unwrap();

    assert!(
        tokio::time::timeout(std::time::Duration::from_millis(50), stream.next())
            .await
            .is_err(),
        "an absent fragment must keep waiting without emitting an error or closing"
    );
    assert!(runtime.subscription_exists(&sub_id));

    runtime
        .normalize(
            &query_op,
            json!({ "user": { "id": "7", "name": "Alice" } }),
            Some(&vars(&[("id", json!("7"))])),
        )
        .unwrap();
    let response = tokio::time::timeout(std::time::Duration::from_millis(50), stream.next())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    assert_eq!(response.data["name"], "Alice");
}

#[tokio::test]
async fn delete_entity_notifies_fragment_observer_with_deleted_error() {
    let schema = r#"
        type Query { user(id: ID!): User }
        type User { id: ID! name: String! }
    "#;
    let fragment = r#"
        fragment UserFields on User @observe {
            id
            name
        }
    "#;
    let runtime =
        ShalomRuntime::init(schema, vec![fragment.to_string()], Default::default()).unwrap();
    let query_op = runtime
        .register_operation("query GetUser($id: ID!) { user(id: $id) { id name } }")
        .unwrap();
    let query_vars = vars(&[("id", json!("7"))]);
    runtime
        .normalize(
            &query_op,
            json!({
                "user": { "id": "7", "name": "Alice" }
            }),
            Some(&query_vars),
        )
        .unwrap();

    let sub_id = runtime
        .observe_fragment(ObservedRef {
            observable_id: "UserFields".to_string(),
            anchor: "User:7".to_string(),
        })
        .unwrap();
    let mut stream = runtime.subscription_stream(&sub_id).unwrap();

    let initial = stream.next().await.unwrap().unwrap();
    assert_eq!(initial.data["name"], "Alice");

    assert!(runtime.delete("7").unwrap());

    let next = stream.next().await.unwrap();
    match next {
        Err(SubscriptionError::GraphQL { errors, extensions }) => {
            assert_eq!(errors[0]["message"], "entity deleted: User:7");
            assert_eq!(extensions.unwrap()["code"], "ENTITY_DELETED");
        }
        other => panic!("expected GraphQL error, got {other:?}"),
    }

    assert!(stream.next().await.is_none());
    assert!(!runtime.subscription_exists(&sub_id));
}

#[tokio::test]
async fn delete_unlinks_nested_references_inside_embedded_objects_and_lists() {
    let schema = r#"
        type Query { post: Post }
        type Post {
            id: ID!
            title: String!
            metadata: PostMetadata!
        }
        type PostMetadata {
            leadAuthor: User
            coauthors: [User!]!
        }
        type User { id: ID! name: String! }
    "#;
    let operation = r#"
        query GetPost @observe {
            post {
                id
                title
                metadata {
                    leadAuthor { id name }
                    coauthors { id name }
                }
            }
        }
    "#;
    let runtime = ShalomRuntime::init(schema, vec![], Default::default()).unwrap();
    runtime.register_operation(operation).unwrap();
    let query_op = runtime.operation_by_name("GetPost").unwrap();

    runtime
        .normalize(
            &query_op,
            json!({
                "post": {
                    "id": "100",
                    "title": "Nested Entities",
                    "metadata": {
                        "leadAuthor": { "id": "1", "name": "Alice" },
                        "coauthors": [
                            { "id": "1", "name": "Alice" },
                            { "id": "2", "name": "Bob" }
                        ]
                    }
                }
            }),
            None,
        )
        .unwrap();

    let sub_id =
        runtime.create_operation_subscription(query_op.clone(), None, ExecutionPolicy::CacheFirst);
    let mut stream = runtime.subscription_stream(&sub_id).unwrap();
    let initial = stream.next().await.unwrap().unwrap();
    assert_eq!(
        initial.data["post"]["metadata"]["leadAuthor"]["name"],
        "Alice"
    );
    assert_eq!(
        initial.data["post"]["metadata"]["coauthors"]
            .as_array()
            .unwrap()
            .len(),
        2
    );

    assert!(runtime.delete("1").unwrap());

    let update = stream.next().await.unwrap().unwrap();
    assert!(update.data["post"]["metadata"]["leadAuthor"].is_null());
    let coauthors = update.data["post"]["metadata"]["coauthors"]
        .as_array()
        .unwrap();
    assert_eq!(coauthors.len(), 1);
    assert_eq!(coauthors[0]["id"], "2");
    assert_eq!(coauthors[0]["name"], "Bob");
}

#[tokio::test]
async fn delete_removes_polymorphic_entity_from_interface_list() {
    let schema = r#"
        type Query { search: [SearchResult!]! }
        interface SearchResult { id: ID! }
        type User implements SearchResult { id: ID! name: String! }
        type Post implements SearchResult { id: ID! title: String! }
    "#;
    let operation = r#"
        query GetSearch @observe {
            search {
                id
                __typename
                ... on User { name }
                ... on Post { title }
            }
        }
    "#;
    let runtime = ShalomRuntime::init(schema, vec![], Default::default()).unwrap();
    runtime.register_operation(operation).unwrap();
    let query_op = runtime.operation_by_name("GetSearch").unwrap();

    runtime
        .normalize(
            &query_op,
            json!({
                "search": [
                    { "__typename": "User", "id": "1", "name": "Alice" },
                    { "__typename": "Post", "id": "2", "title": "GraphQL" }
                ]
            }),
            None,
        )
        .unwrap();

    let sub_id =
        runtime.create_operation_subscription(query_op.clone(), None, ExecutionPolicy::CacheFirst);
    let mut stream = runtime.subscription_stream(&sub_id).unwrap();
    let initial = stream.next().await.unwrap().unwrap();
    assert_eq!(initial.data["search"].as_array().unwrap().len(), 2);

    assert!(runtime.delete("1").unwrap());

    let update = stream.next().await.unwrap().unwrap();
    let remaining = update.data["search"].as_array().unwrap();
    assert_eq!(remaining.len(), 1);
    assert_eq!(remaining[0]["id"], "2");
    assert_eq!(remaining[0]["__typename"], "Post");
    assert_eq!(remaining[0]["title"], "GraphQL");
}

#[tokio::test]
async fn reregistered_unwrapped_operation_observes_status_changes() {
    let schema = r#"
        type Query { recordings: [Recording!]! }
        type Recording { id: ID!, status: String! }
    "#;
    let fragment = "fragment RecordingFields on Recording @observe { id status }";
    let source = format!(
        "{fragment} query Recordings @observe @updateable {{ recordings {{ ...RecordingFields @unwrap }} }}"
    );
    let (_, parsed) = build_ctx(schema, &source);
    // Codegen registers this parsed SDL, separately from the fragment.
    assert!(parsed.op_sdl.contains("@unwrap"));
    assert!(parsed.op_sdl.contains("@updateable"));
    assert!(!parsed.query.contains("@unwrap"));
    assert!(!parsed.query.contains("@observe"));
    assert!(!parsed.query.contains("@updateable"));

    let runtime = ShalomRuntime::init(schema, vec![], Default::default()).unwrap();
    runtime.register_fragment(fragment).unwrap();
    runtime
        .register_operation(&parsed.op_sdl.replacen('{', "@observe {", 1))
        .unwrap();
    let operation = runtime.operation_by_name("Recordings").unwrap();
    assert!(operation.updateable);
    let id = runtime.create_operation_subscription(
        operation.clone(),
        None,
        ExecutionPolicy::NetworkFirst,
    );
    let mut stream = runtime.subscription_stream(&id).unwrap();
    normalize(
        &runtime,
        &operation,
        json!({"recordings": [{"id": "1", "status": "PENDING"}]}),
        None,
    );
    assert_eq!(
        stream.next().await.unwrap().unwrap().data["recordings"][0]["status"],
        "PENDING"
    );
    normalize(
        &runtime,
        &operation,
        json!({"recordings": [{"id": "1", "status": "COMPLETED"}]}),
        None,
    );
    let changed = tokio::time::timeout(Duration::from_secs(1), stream.next())
        .await
        .expect("unwrapped status update was not observed")
        .unwrap()
        .unwrap();
    assert_eq!(changed.data["recordings"][0]["status"], "COMPLETED");
}

#[test]
fn serde_cache_helpers_are_send() {
    fn require_send<T: Send>() {}
    require_send::<shalom_runtime::normalization::Normalizer<'static>>();
    require_send::<shalom_runtime::read::CacheReader<'static>>();
}

#[test]
fn rejected_external_write_preserves_selected_and_unrelated_root_fields() {
    let seed = "query Seed { version users { id name } }";
    let (rt, _) = build_ctx(
        "type Query { version: String users: [User!]! } type User { id: ID!, name: String }",
        seed,
    );
    rt.register_operation(seed).unwrap();
    rt.register_operation("query Users { users { id name } }")
        .unwrap();
    let mut cache = shalom_runtime::cache::NormalizedCache::new();
    let plans = Default::default();
    let original = json!({"version":"v1","users":[{"id":"1","name":"Alice"}]});
    rt.write_operation_to_cache(&mut cache, "Seed", None, None, &original, &plans)
        .unwrap();
    let invalid = json!({"users":[{"id":"1","name":"staged"},{"id":"2","name":"new"},false]});
    assert!(
        rt.write_operation_to_cache(&mut cache, "Users", None, None, &invalid, &plans)
            .is_err()
    );
    assert!(cache.get("User:2").is_none());
    assert_eq!(
        rt.read_operation_from_cache(
            &cache,
            "Seed",
            None,
            None,
            shalom_runtime::json_value::SerdeOutput,
            &plans
        )
        .unwrap()
        .data,
        original
    );
}

#[test]
fn list_delta_preserves_duplicates_and_rolls_back_nested_writes() {
    let registry = shalom_runtime::CacheRegistry::from_schema(
        "type Query { messages: [Message] } type Message { id: ID!, tags: [Tag] } type Tag { id: ID!, name: String }",
    ).unwrap();
    registry
        .register_operation("query Q { messages { id tags { id name } } }")
        .unwrap();
    let mut cache = shalom_runtime::cache::NormalizedCache::new();
    let plans = Default::default();
    let path = ["messages".to_string()];
    let delta = |cache: &mut _, item: &Value| {
        registry.upsert_list_item(cache, "Q", &path, None, None, item, &plans)
    };
    let row = json!({"id":"1","tags":[{"id":"a","name":"old"}]});
    assert_eq!(delta(&mut cache, &row).unwrap(), None);
    assert!(cache.get("Message:1").is_none());
    let seed = json!({"messages":[null,row,row]});
    registry
        .write_operation_to_cache(&mut cache, "Q", None, None, &seed, &plans)
        .unwrap();
    assert!(
        delta(
            &mut cache,
            &json!({"id":"2","tags":[{"id":"a","name":"changed"},false]})
        )
        .is_err()
    );
    assert!(cache.get("Message:2").is_none());
    assert_eq!(
        delta(&mut cache, &row).unwrap().unwrap(),
        Default::default()
    );
    assert_eq!(
        registry
            .read_operation_from_cache(
                &cache,
                "Q",
                None,
                None,
                shalom_runtime::json_value::SerdeOutput,
                &plans
            )
            .unwrap()
            .data,
        seed
    );
}

#[test]
fn list_delta_targets_the_response_alias_and_only_invalidates_affected_reads() {
    let registry = shalom_runtime::CacheRegistry::from_schema(
        "type Query { chatRoom: ChatRoom } type ChatRoom { id: ID!, messages(kind: String!): [Message!] } type Message { id: ID!, text: String! }"
    ).unwrap();
    registry
        .register_operation(
            r#"query Lists($kind: String!) { chatRoom {
        id unread: messages(kind: $kind) { id text } archived: messages(kind: "archived") { id text }
    } }"#,
        )
        .unwrap();
    registry
        .register_operation(
            "query Watch($kind: String!) { chatRoom { id messages(kind: $kind) { id text } } }",
        )
        .unwrap();
    let mut cache = shalom_runtime::cache::NormalizedCache::new();
    let plans = Default::default();
    let unread = json!({"kind":"unread"});
    let archived = json!({"kind":"archived"});
    let first = json!({"id":"1","text":"First"});
    let second = json!({"id":"2","text":"Second"});
    let updated = json!({"id":"1","text":"Updated"});
    let delta = |cache: &mut _, field: &str, item: &Value| {
        registry.upsert_list_item(
            cache,
            "Lists",
            &["chatRoom".into(), field.into()],
            Some("general"),
            unread.as_object(),
            item,
            &plans,
        )
    };
    let read = |cache: &_, vars: &Value| {
        registry
            .read_operation_from_cache(
                cache,
                "Watch",
                None,
                vars.as_object(),
                shalom_runtime::json_value::SerdeOutput,
                &plans,
            )
            .unwrap()
    };
    assert_eq!(delta(&mut cache, "unread", &first).unwrap(), None);
    registry
        .write_operation_to_cache(
            &mut cache,
            "Lists",
            None,
            unread.as_object(),
            &json!({"chatRoom":{"id":"general","unread":[first],"archived":[first]}}),
            &plans,
        )
        .unwrap();
    let before = read(&cache, &unread);
    let other = read(&cache, &archived);
    assert!(delta(&mut cache, "messages", &second).is_err());
    let inserted = delta(&mut cache, "unread", &second).unwrap().unwrap();
    assert!(!inserted.is_disjoint(&before.used_refs));
    assert!(inserted.is_disjoint(&other.used_refs));
    assert!(
        delta(&mut cache, "unread", &second)
            .unwrap()
            .unwrap()
            .is_empty()
    );
    let changed = delta(&mut cache, "archived", &updated).unwrap().unwrap();
    assert!(!changed.is_disjoint(&before.used_refs));
    assert!(!changed.is_disjoint(&other.used_refs));
    assert_eq!(before.data["chatRoom"]["messages"], json!([first]));
    assert_eq!(
        read(&cache, &unread).data["chatRoom"]["messages"],
        json!([updated, second])
    );
    assert_eq!(
        read(&cache, &archived).data["chatRoom"]["messages"],
        json!([updated])
    );
}

#[test]
fn list_delta_invalidates_a_polymorphic_read_of_the_same_entity() {
    let registry = shalom_runtime::CacheRegistry::from_schema(
        "interface Node { id: ID! } type Message implements Node { id: ID!, text: String, child: Node } type Query { latest: Node messages: [Message] }",
    ).unwrap();
    registry
        .register_operation("query Latest { latest { __typename id } }")
        .unwrap();
    registry
        .register_operation(
            "query Tree { latest { ... on Message { child { ... on Message { text } } } } }",
        )
        .unwrap();
    registry
        .register_operation(
            "query Seed { messages { id child { __typename ... on Message { id text } } } }",
        )
        .unwrap();
    registry
        .register_operation("query Messages { messages { id text } }")
        .unwrap();
    let plans = Default::default();
    let mut cache = shalom_runtime::cache::NormalizedCache::new();
    let seed = json!({"latest":{"__typename":"Message","id":"1","text":"old"}});
    registry
        .write_operation_to_cache(&mut cache, "Latest", None, None, &seed, &plans)
        .unwrap();
    registry
        .write_operation_to_cache(
            &mut cache,
            "Seed",
            None,
            None,
            &json!({"messages":[{"id":"1","child":{"__typename":"Message","id":"2","text":"old"}}]}),
            &plans,
        )
        .unwrap();
    let watched = registry
        .read_operation_from_cache(
            &cache,
            "Tree",
            None,
            None,
            shalom_runtime::json_value::SerdeOutput,
            &plans,
        )
        .unwrap();
    let changed = registry
        .upsert_list_item(
            &mut cache,
            "Messages",
            &["messages".into()],
            None,
            None,
            &json!({"id":"2","text":"new"}),
            &plans,
        )
        .unwrap()
        .unwrap();
    assert!(watched.used_refs.contains("ROOT_QUERY.latest.child.text"));
    assert!(watched.used_refs.contains("Message:1.child.text"));
    assert!(watched.used_refs.contains("Message:2.text"));
    assert!(!changed.is_disjoint(&watched.used_refs));
}

#[test]
fn staged_windows_reject_invalid_ranges_before_editing_the_cache() {
    let (rt, _) = build_ctx(
        "type Query { users: [User!] } type User { id: ID! }",
        "query Q { users { id } }",
    );
    rt.register_operation("query Q { users { id } }").unwrap();
    let mut stage = shalom_runtime::cache::NormalizedCache::<Value>::default();
    let write = |stage: &mut _, data: &Value, range| {
        rt.write_operation_window(stage, "Q", None, data, range, &Default::default())
    };
    let users = json!({"users":[{"id":"1"},{"id":"2"}]});
    for input in [json!({"users":null}), json!({})] {
        assert!(write(&mut stage, &input, 0..1).is_err());
    }
    assert!(write(&mut stage, &users, 1..2).is_err());
    assert_eq!(stage.keys().count(), 0);
    write(&mut stage, &users, 0..1).unwrap();
    write(&mut stage, &users, 1..2).unwrap();
    assert!(stage.get("User:2").is_some());
}

#[test]
fn partial_fragment_replacement_invalidates_plans_even_on_registration_error() {
    let (rt, _) = build_ctx(
        "type Query { user: User } type User { id: ID!, age: Int }",
        "query Q { user { id } }",
    );
    rt.register_fragment("fragment A on User { id }").unwrap();
    let before = rt.cache_generation();
    assert!(rt.register_operation("fragment A on User { age } fragment User on User { ...A } query Bad { user { ...User } }").is_err());
    assert!(rt.cache_generation() > before);
}

#[test]
fn reusable_plans_follow_fragment_replacements_for_reads_writes_and_windows() {
    let (rt, _) = build_ctx(
        "type Query { users: [User!]! } type User { id: ID!, name: String!, age:Int }",
        "query Initial {users{id}}",
    );
    rt.register_operation("fragment A on User { id } query Q {users { ...A }}")
        .unwrap();
    let mut stage = shalom_runtime::cache::NormalizedCache::<Value>::default();
    let plans = shalom_runtime::selection::SelectionPlans::default();
    let data = json!({"users":[{"id":"1","name":"Alice","age":37}]});
    rt.write_operation_to_cache(&mut stage, "Q", None, None, &data, &plans)
        .unwrap();
    let read = || {
        rt.read_operation_from_cache(
            &stage,
            "Q",
            None,
            None,
            shalom_runtime::json_value::SerdeOutput,
            &plans,
        )
        .unwrap()
    };
    assert_eq!(read().data, json!({"users":[{"id":"1"}]}));
    rt.register_fragment("fragment A on User { name }").unwrap();
    assert!(!read().missing_refs.is_empty());
    rt.write_operation_to_cache(&mut stage, "Q", None, None, &data, &plans)
        .unwrap();
    assert_eq!(
        rt.read_operation_from_cache(
            &stage,
            "Q",
            None,
            None,
            shalom_runtime::json_value::SerdeOutput,
            &plans
        )
        .unwrap()
        .data,
        json!({"users":[{"id":"1","name":"Alice"}]})
    );
    rt.register_fragment("fragment A on User { age }").unwrap();
    rt.write_operation_window(&mut stage, "Q", None, &data, 0..1, &plans)
        .unwrap();
    assert_eq!(
        rt.read_operation_from_cache(
            &stage,
            "Q",
            None,
            None,
            shalom_runtime::json_value::SerdeOutput,
            &plans
        )
        .unwrap()
        .data,
        json!({"users":[{"id":"1","age":37}]})
    );
}
