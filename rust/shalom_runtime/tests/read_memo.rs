//! A read that reuses unchanged list entities must be indistinguishable from a
//! full read: same data, same dependencies, same missing keys.

use std::cell::Cell;

use serde_json::{Map, Value, json};
use shalom_runtime::CacheRegistry;
use shalom_runtime::cache::{CacheValue, NormalizedCache};
use shalom_runtime::gc::collect_garbage;
use shalom_runtime::json_value::{JsonOutput, SerdeOutput};
use shalom_runtime::read_memo::{KeepOutput, ReadMemo};
use shalom_runtime::selection::SelectionPlans;

const SCHEMA: &str = "
type Query { alerts(site: ID!): [Alert], tags: [Tag!]! }
type Alert { id: ID!, level: Int!, note: String, source: Source!, tags: [Tag!]!, detail: Detail, related: Alert }
type Source { siteId: ID!, unit: Unit }
type Unit { id: ID!, name: String! }
type Tag { id: ID!, name: String!, owner: Unit }
union Detail = Movement | Fault
type Movement { speed: Float!, by: Unit }
type Fault { code: Int! }
";

const DOCUMENT: &str = r#"
fragment TagName on Tag @observe { name }
query Q($site: ID!) {
  alerts(site: $site) {
    id
    level
    note
    source { siteId unit { id name } }
    tags { id ...TagName }
    detail {
      __typename
      ... on Movement { speed by { id name } }
      ... on Fault { code }
    }
    related { id level tags { id name owner { name } } }
  }
}
"#;

/// Counts the reused items.
#[derive(Default)]
struct Counting {
    restored: Cell<usize>,
}

impl JsonOutput<Value> for &Counting {
    type Value = Value;
    fn scalar(&self, value: &Value) -> anyhow::Result<Value> {
        SerdeOutput.scalar(value)
    }
    fn object(&self, fields: Vec<(String, Value)>) -> anyhow::Result<Value> {
        SerdeOutput.object(fields)
    }
    fn list(&self, items: Vec<Value>) -> anyhow::Result<Value> {
        SerdeOutput.list(items)
    }
}

impl KeepOutput<Value> for &Counting {
    type Kept = Value;
    fn keep(&self, value: Value) -> anyhow::Result<(Value, Option<Value>)> {
        SerdeOutput.keep(value)
    }
    fn restore(&self, kept: &Value) -> anyhow::Result<Value> {
        self.restored.set(self.restored.get() + 1);
        Ok(kept.clone())
    }
}

struct Harness {
    registry: CacheRegistry,
    cache: NormalizedCache,
    plans: SelectionPlans,
    memo: ReadMemo<Value>,
    counting: Counting,
    vars: Map<String, Value>,
}

impl Harness {
    fn new() -> Self {
        let registry = CacheRegistry::from_schema(SCHEMA).unwrap();
        registry.register_operation(DOCUMENT).unwrap();
        Self {
            registry,
            cache: NormalizedCache::new(),
            plans: SelectionPlans::default(),
            memo: ReadMemo::default(),
            counting: Counting::default(),
            vars: Map::from_iter([("site".to_string(), json!("s"))]),
        }
    }

    fn write(&mut self, data: Value) {
        self.registry
            .write_operation_to_cache(
                &mut self.cache,
                "Q",
                None,
                Some(&self.vars),
                &data,
                &self.plans,
            )
            .unwrap();
    }

    /// Write in two slices to a staged copy, as large responses are.
    fn write_sliced(&mut self, data: Value, split: usize) {
        let length = data["alerts"].as_array().unwrap().len();
        let mut stage = self.cache.clone();
        for range in [0..split, split..length] {
            self.registry
                .write_operation_window(
                    &mut stage,
                    "Q",
                    Some(&self.vars),
                    &data,
                    range,
                    &self.plans,
                )
                .unwrap();
        }
        stage.keep_unchanged_stamps(&self.cache);
        self.cache = stage;
    }

    fn upsert(&mut self, item: Value) {
        self.registry
            .upsert_list_item(
                &mut self.cache,
                "Q",
                &["alerts".to_string()],
                None,
                Some(&self.vars),
                &item,
                &self.plans,
            )
            .unwrap();
    }

    /// Returns how many items were reused.
    fn check(&mut self, context: &str) -> usize {
        self.counting.restored.set(0);
        let reused = self.registry.read_operation_reusing(
            &self.cache,
            "Q",
            None,
            Some(&self.vars),
            &self.counting,
            &self.plans,
            &mut self.memo,
        );
        let full = self.registry.read_operation_from_cache(
            &self.cache,
            "Q",
            None,
            Some(&self.vars),
            SerdeOutput,
            &self.plans,
        );
        match (reused, full) {
            (Ok(reused), Ok(full)) => {
                assert_eq!(reused.data, full.data, "data differs after {context}");
                assert_eq!(
                    reused.used_refs, full.used_refs,
                    "dependencies differ after {context}"
                );
                assert_eq!(
                    reused.missing_refs, full.missing_refs,
                    "missing keys differ after {context}"
                );
            }
            (Err(_), Err(_)) => {}
            (reused, full) => panic!("only one read failed after {context}: {reused:?} {full:?}"),
        }
        self.counting.restored.get()
    }
}

/// Deterministic, so a failure reproduces.
struct Random(u64);

impl Random {
    fn below(&mut self, bound: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 % bound as u64) as usize
    }
}

fn unit(r: &mut Random) -> Value {
    if r.below(6) == 0 {
        return Value::Null;
    }
    json!({"id": format!("u{}", r.below(3)), "name": format!("unit {}", r.below(3))})
}

fn tag(r: &mut Random) -> Value {
    json!({"id": format!("t{}", r.below(4)), "name": format!("tag {}", r.below(3))})
}

fn alert(r: &mut Random, id: usize) -> Value {
    let tags: Vec<Value> = (0..r.below(3)).map(|_| tag(r)).collect();
    let detail = match r.below(3) {
        0 => Value::Null,
        1 => json!({"__typename": "Movement", "speed": r.below(3), "by": unit(r)}),
        _ => json!({"__typename": "Fault", "code": r.below(3)}),
    };
    let related = if r.below(3) == 0 {
        let owner = json!({"name": format!("unit {}", r.below(3)), "id": "unused"});
        json!({
            "id": format!("{}", r.below(6)),
            "level": r.below(3),
            "tags": [{"id": format!("t{}", r.below(4)), "name": "shared", "owner": owner}],
        })
    } else {
        Value::Null
    };
    json!({
        "id": format!("{id}"),
        "level": r.below(3),
        "note": if r.below(2) == 0 { Value::Null } else { json!("note") },
        "source": {"siteId": format!("s{}", r.below(2)), "unit": unit(r)},
        "tags": tags,
        "detail": detail,
        "related": related,
    })
}

fn seed(r: &mut Random, size: usize) -> Value {
    let alerts: Vec<Value> = (0..size).map(|id| alert(r, id)).collect();
    json!({"alerts": alerts})
}

#[test]
fn reusing_reads_match_full_reads_across_random_changes() {
    let mut reused = 0;
    for run in 1..=60u64 {
        let mut r = Random(run.wrapping_mul(0x9E37_79B9_7F4A_7C15));
        let mut h = Harness::new();
        let data = seed(&mut r, 8);
        h.write(data);
        h.check("the first write");
        h.check("no change");
        let mut checkpoint = h.cache.clone();
        for step in 0..150 {
            let change = r.below(12);
            match change {
                0..=3 => {
                    let id = r.below(10);
                    let item = alert(&mut r, id);
                    h.upsert(item);
                }
                4 => {
                    let size = r.below(9);
                    let data = seed(&mut r, size);
                    h.write(data);
                }
                5 => {
                    let id = match r.below(3) {
                        0 => format!("{}", r.below(10)),
                        1 => format!("u{}", r.below(3)),
                        _ => format!("t{}", r.below(4)),
                    };
                    h.cache.delete(&id);
                }
                6 => checkpoint = h.cache.clone(),
                7 => h.cache = checkpoint.clone(),
                8 => {
                    // Edit a record in place, as a host is free to do.
                    let key = format!("Unit:u{}", r.below(3));
                    if let Some(record) = h.cache.get_mut(&key) {
                        record.insert("name".into(), CacheValue::Scalar(json!("edited")));
                    }
                }
                9 => {
                    let keys = h.cache.keys().cloned().collect::<Vec<_>>();
                    if !keys.is_empty() {
                        let key = keys[r.below(keys.len())].clone();
                        if key != "ROOT_QUERY" {
                            h.cache.remove(&key);
                        }
                    }
                }
                10 => {
                    let size = r.below(9);
                    let data = seed(&mut r, size);
                    let split = r.below(size + 1);
                    h.write_sliced(data, split);
                }
                _ => {
                    let active = std::iter::once("ROOT_QUERY.alerts({\"site\":\"s\"})".to_string());
                    collect_garbage(&mut h.cache, &active.collect());
                }
            }
            reused += h.check(&format!("run {run} step {step} change {change}"));
        }
    }
    assert!(reused > 5_000, "reuse barely happened: {reused}");
}

#[test]
fn sparse_read_tracks_aliases_variables_and_shared_dependencies() {
    let registry = CacheRegistry::from_schema(SCHEMA).unwrap();
    registry
        .register_operation(
            r#"query Feed($site: ID!) {
        rows: alerts(site: $site) { id level source { siteId unit { id name } } }
    }"#,
        )
        .unwrap();
    let mut cache = NormalizedCache::new();
    let plans = SelectionPlans::default();
    let mut memo = ReadMemo::default();
    let vars = Map::from_iter([("site".to_string(), json!("s"))]);
    let row = |id, unit, name: &str| {
        json!({"id":id,"level":1,
        "source":{"siteId":"s","unit":{"id":unit,"name":name}}})
    };
    let initial = json!({"rows":[row(1,1,"a"),row(2,2,"b"),row(3,1,"a"),row(1,1,"a")]});
    registry
        .write_operation_to_cache(&mut cache, "Feed", None, Some(&vars), &initial, &plans)
        .unwrap();
    let read = registry
        .read_operation_reusing(
            &cache,
            "Feed",
            None,
            Some(&vars),
            SerdeOutput,
            &plans,
            &mut memo,
        )
        .unwrap();
    let index = registry
        .index_list(&cache, "Feed", Some(&vars), &plans, &memo, None)
        .unwrap();
    // A scalar-only full write changes record stamps while keeping every
    // dependency in place. The next upsert must still reach all occurrences.
    let mut rewritten = initial.clone();
    rewritten["rows"][1]["level"] = json!(2);
    registry
        .write_operation_to_cache(&mut cache, "Feed", None, Some(&vars), &rewritten, &plans)
        .unwrap();
    let refreshed = registry
        .read_operation_reusing(
            &cache,
            "Feed",
            None,
            Some(&vars),
            SerdeOutput,
            &plans,
            &mut memo,
        )
        .unwrap();
    assert_eq!(read.used_refs, refreshed.used_refs);
    let index = registry
        .index_list(&cache, "Feed", Some(&vars), &plans, &memo, Some(index))
        .unwrap();
    let apply = |cache: &mut NormalizedCache, item: Value, variables: &Map<String, Value>| {
        let changed = registry
            .upsert_list_item(
                cache,
                "Feed",
                &["rows".into()],
                None,
                Some(&vars),
                &item,
                &plans,
            )
            .unwrap()
            .unwrap();
        registry
            .list_patch(
                cache,
                Some(variables),
                SerdeOutput,
                &plans,
                &index,
                &changed,
                &read.used_refs,
            )
            .unwrap()
    };
    let patch = apply(&mut cache, row(1, 1, "updated"), &vars).unwrap();
    assert_eq!(
        patch,
        json!({"rows":{"0":row(1,1,"updated"),"2":row(3,1,"updated"),"3":row(1,1,"updated")}})
    );
    let other = Map::from_iter([("site".to_string(), json!("other"))]);
    assert!(apply(&mut cache, row(2, 2, "updated"), &other).is_none());
    // Replacing a reference changes the dependencies; appending changes membership.
    assert!(apply(&mut cache, row(1, 4, "new"), &vars).is_none());
    assert!(apply(&mut cache, row(4, 4, "new"), &vars).is_none());
}

#[test]
fn one_changed_entity_rebuilds_only_the_items_that_use_it() {
    let mut r = Random(7);
    let mut h = Harness::new();
    let alerts: Vec<Value> = (0..100)
        .map(|id| {
            json!({
                "id": format!("{id}"),
                "level": 1,
                "note": null,
                "source": {"siteId": "s", "unit": {"id": format!("own{id}"), "name": "n"}},
                "tags": [{"id": "common", "name": "shared by all"}],
                "detail": null,
                "related": null,
            })
        })
        .collect();
    let data = json!({"alerts": alerts});
    h.write(data.clone());
    // The shared tag is built for the first item and reused by the other 99.
    assert_eq!(h.check("the first write"), 99);
    assert_eq!(h.check("no change"), 100);
    h.write(data.clone());
    assert_eq!(h.check("an identical write"), 100);
    h.write_sliced(data, 40);
    // Nothing is rebuilt, the shared tag included.
    assert_eq!(h.check("an identical sliced write"), 100);

    // The `false` fails the upsert after it has renamed the shared tag.
    let mut invalid = alert(&mut r, 5);
    invalid["tags"] = json!([{"id": "common", "name": "renamed"}, false]);
    let failed = h.registry.upsert_list_item(
        &mut h.cache,
        "Q",
        &["alerts".to_string()],
        None,
        Some(&h.vars),
        &invalid,
        &h.plans,
    );
    assert!(failed.is_err());
    assert_eq!(h.check("a rolled back upsert"), 100);

    let mut item = alert(&mut r, 5);
    item["level"] = json!(2);
    item["source"]["unit"] = json!({"id": "own5", "name": "n"});
    item["detail"] = Value::Null;
    item["related"] = Value::Null;
    // Rewriting the shared entity unchanged must not rebuild its other users.
    item["tags"] = json!([{"id": "common", "name": "shared by all"}]);
    h.upsert(item);
    // 99 items, and the shared tag while rebuilding the changed one.
    assert_eq!(h.check("one upsert"), 100);

    h.cache
        .get_mut("Unit:own7")
        .unwrap()
        .insert("name".into(), CacheValue::Scalar(json!("renamed")));
    assert_eq!(h.check("one nested entity edit"), 100);
}

#[test]
fn changed_variables_are_not_answered_from_the_memo() {
    let registry = CacheRegistry::from_schema(
        "type Query { items: [Item!]! } type Item { id: ID!, label(lang: String!): String! }",
    )
    .unwrap();
    registry
        .register_operation("query Q($lang: String!) { items { id label(lang: $lang) } }")
        .unwrap();
    let mut cache: NormalizedCache = NormalizedCache::new();
    let plans = SelectionPlans::default();
    let mut memo = ReadMemo::default();
    let vars = |lang: &str| Map::from_iter([("lang".to_string(), json!(lang))]);
    for lang in ["en", "fr"] {
        let data = json!({"items": [{"id": "1", "label": lang}]});
        registry
            .write_operation_to_cache(&mut cache, "Q", None, Some(&vars(lang)), &data, &plans)
            .unwrap();
    }
    for lang in ["en", "en", "fr", "en"] {
        let result = registry
            .read_operation_reusing(
                &cache,
                "Q",
                None,
                Some(&vars(lang)),
                SerdeOutput,
                &plans,
                &mut memo,
            )
            .unwrap();
        assert_eq!(result.data["items"][0]["label"], json!(lang));
    }
}

/// `-0.0 == 0.0`, yet a full read tells them apart.
#[test]
fn a_change_of_float_sign_is_not_reused() {
    let registry = CacheRegistry::from_schema(
        "type Query { items: [Item!]! } type Item { id: ID!, value: Float! }",
    )
    .unwrap();
    registry
        .register_operation("query Q { items { id value } }")
        .unwrap();
    for sliced in [false, true] {
        let mut cache: NormalizedCache = NormalizedCache::new();
        let plans = SelectionPlans::default();
        let mut memo = ReadMemo::default();
        for value in [-0.0_f64, -0.0, 0.0] {
            let data = json!({"items": [{"id": "1", "value": value}]});
            if sliced {
                let mut stage = cache.clone();
                registry
                    .write_operation_window(&mut stage, "Q", None, &data, 0..1, &plans)
                    .unwrap();
                stage.keep_unchanged_stamps(&cache);
                cache = stage;
            } else {
                registry
                    .write_operation_to_cache(&mut cache, "Q", None, None, &data, &plans)
                    .unwrap();
            }
            let result = registry
                .read_operation_reusing(&cache, "Q", None, None, SerdeOutput, &plans, &mut memo)
                .unwrap();
            let read = result.data["items"][0]["value"].as_f64().unwrap();
            assert_eq!(read.to_bits(), value.to_bits(), "sliced: {sliced}");
        }
    }
}
