//! A fragment resolves its field arguments with the variables of the
//! operation it is read or written through.

use serde_json::{Map, Value, json};
use shalom_runtime::cache::{CacheValue, NormalizedCache};
use shalom_runtime::json_value::SerdeOutput;
use shalom_runtime::selection::SelectionPlans;
use shalom_runtime::{CacheRegistry, RuntimeConfig, ShalomRuntime};

const SCHEMA: &str = "
type Query {
  sites: [Site!]!
  labels(lang: String): [Label!]!
}
type Site {
  id: ID!
  name: String!
  label(lang: String): String
  labels(langs: [String]): [String!]
  search(filter: LabelFilter): String
}
type Label { id: ID!, text: String! }
input LabelFilter { lang: String }
";

const DOCUMENT: &str = r#"
query Q($lang: String) { sites { id ...L } }
fragment L on Site { label(lang: $lang) }
"#;

fn vars(lang: &str) -> Map<String, Value> {
    Map::from_iter([("lang".to_string(), json!(lang))])
}

fn site(label: &str) -> Value {
    json!({ "sites": [{ "id": "1", "label": label }] })
}

struct Harness {
    registry: CacheRegistry,
    cache: NormalizedCache,
    plans: SelectionPlans,
}

impl Harness {
    fn new(document: &str) -> Self {
        let registry = CacheRegistry::from_schema(SCHEMA).unwrap();
        registry.register_operation(document).unwrap();
        Self {
            registry,
            cache: NormalizedCache::new(),
            plans: SelectionPlans::default(),
        }
    }

    fn write(&mut self, name: &str, variables: Option<&Map<String, Value>>, data: Value) {
        self.registry
            .write_operation_to_cache(&mut self.cache, name, None, variables, &data, &self.plans)
            .unwrap();
    }

    /// `None` when the cache does not hold the whole result.
    fn read(&self, name: &str, variables: Option<&Map<String, Value>>) -> Option<Value> {
        let result = self
            .registry
            .read_operation_from_cache(&self.cache, name, None, variables, SerdeOutput, &self.plans)
            .unwrap();
        result.missing_refs.is_empty().then_some(result.data)
    }

    fn site_keys(&self) -> Vec<String> {
        let mut keys: Vec<String> = self.cache.get("Site:1").unwrap().keys().cloned().collect();
        keys.retain(|key| key != "id" && key != "__typename");
        keys.sort();
        keys
    }
}

#[test]
fn variable_used_only_in_a_fragment_selects_the_cache_entry() {
    let mut h = Harness::new(DOCUMENT);
    h.write("Q", Some(&vars("en")), site("Hello"));
    h.write("Q", Some(&vars("fr")), site("Bonjour"));

    assert_eq!(
        h.site_keys(),
        [r#"label({"lang":"en"})"#, r#"label({"lang":"fr"})"#]
    );
    assert_eq!(h.read("Q", Some(&vars("en"))), Some(site("Hello")));
    assert_eq!(h.read("Q", Some(&vars("fr"))), Some(site("Bonjour")));
    assert_eq!(h.read("Q", Some(&vars("de"))), None);
}

#[test]
fn runtime_registers_normalizes_and_reads_through_the_fragment() {
    let runtime = ShalomRuntime::init(SCHEMA, Vec::new(), RuntimeConfig::default()).unwrap();
    let op = runtime.register_operation(DOCUMENT).unwrap();
    assert!(op.query.contains("label(lang: $lang)"));

    runtime
        .normalize(&op, site("Hello"), Some(&vars("en")))
        .unwrap();

    let cache = runtime.cache();
    let record = cache.lock().get("Site:1").cloned().unwrap();
    assert_eq!(
        record.get(r#"label({"lang":"en"})"#),
        Some(&CacheValue::Scalar(json!("Hello")))
    );
    assert_eq!(
        runtime.try_read_operation("Q", Some(&vars("en"))).unwrap(),
        Some(site("Hello"))
    );
    assert_eq!(
        runtime.try_read_operation("Q", Some(&vars("fr"))).unwrap(),
        None
    );
}

#[test]
fn variable_in_the_operation_and_in_nested_fragments() {
    let mut h = Harness::new(
        "query Q($lang: String) { labels(lang: $lang) { id text } sites { id ...Outer } }
         fragment Outer on Site { name ...L }
         fragment L on Site { ... on Site { label(lang: $lang) } }",
    );
    let data = json!({
        "labels": [{ "id": "l", "text": "Hello" }],
        "sites": [{ "id": "1", "name": "Site", "label": "Hello" }],
    });
    h.write("Q", Some(&vars("en")), data.clone());

    assert!(
        h.cache
            .get("ROOT_QUERY")
            .unwrap()
            .contains_key(r#"labels({"lang":"en"})"#)
    );
    assert_eq!(h.site_keys(), [r#"label({"lang":"en"})"#, "name"]);
    assert_eq!(h.read("Q", Some(&vars("en"))), Some(data));
}

#[test]
fn variable_nested_in_a_list_or_an_input_object() {
    let mut h = Harness::new(
        "query Q($lang: String) { sites { id ...L } }
         fragment L on Site { labels(langs: [$lang, \"de\"]) search(filter: {lang: $lang}) }",
    );
    let data = json!({ "sites": [{ "id": "1", "labels": ["Hello"], "search": "hit" }] });
    h.write("Q", Some(&vars("en")), data.clone());

    assert_eq!(
        h.site_keys(),
        [
            r#"labels({"langs":["en","de"]})"#,
            r#"search({"filter":{"lang":"en"}})"#
        ]
    );
    assert_eq!(h.read("Q", Some(&vars("en"))), Some(data));
    assert_eq!(h.read("Q", Some(&vars("fr"))), None);
}

#[test]
fn each_operation_resolves_a_shared_fragment_with_its_own_declaration() {
    let mut h = Harness::new(
        r#"query WithDefault($lang: String = "en") { sites { id ...L } }
           query Required($lang: String!) { sites { id ...L } }
           query Nullable($lang: String) { sites { id ...L } }
           fragment L on Site { label(lang: $lang) }"#,
    );

    // An omitted variable is the declared default of the operation at hand.
    h.write("WithDefault", None, site("Hello"));
    assert_eq!(h.site_keys(), [r#"label({"lang":"en"})"#]);
    assert_eq!(h.read("WithDefault", None), Some(site("Hello")));
    assert_eq!(h.read("Required", Some(&vars("en"))), Some(site("Hello")));
    assert_eq!(h.read("Nullable", Some(&vars("en"))), Some(site("Hello")));

    // The default of one operation is not used for another.
    assert_eq!(h.read("Nullable", None), None);
    h.write("Nullable", None, site("None"));
    assert_eq!(
        h.site_keys(),
        [r#"label({"lang":"en"})"#, r#"label({"lang":null})"#]
    );

    // A passed value wins over the default.
    h.write("WithDefault", Some(&vars("fr")), site("Bonjour"));
    assert_eq!(h.read("Required", Some(&vars("fr"))), Some(site("Bonjour")));
    assert_eq!(h.read("WithDefault", None), Some(site("Hello")));
}

#[test]
fn eviction_uses_the_default_of_an_omitted_variable() {
    let mut h =
        Harness::new(r#"query Q($lang: String = "en") { labels(lang: $lang) { id text } }"#);
    let data = json!({ "labels": [{ "id": "l", "text": "Hello" }] });
    h.write("Q", None, data.clone());
    assert_eq!(h.read("Q", Some(&vars("en"))), Some(data));

    let changed = h
        .registry
        .evict_from_cache(&mut h.cache, "Q", None)
        .unwrap();
    assert_eq!(changed.len(), 1);
    assert_eq!(h.read("Q", None), None);
}

#[test]
fn inline_fragment_without_a_type_condition() {
    let mut h =
        Harness::new("query Q($show: Boolean!) { sites { id ... @include(if: $show) { name } } }");
    let data = json!({ "sites": [{ "id": "1", "name": "Site" }] });
    let variables = Map::from_iter([("show".to_string(), json!(true))]);
    h.write("Q", Some(&variables), data.clone());
    assert_eq!(h.read("Q", Some(&variables)), Some(data));
}

fn registration_error(document: &str) -> String {
    let registry = CacheRegistry::from_schema(SCHEMA).unwrap();
    format!("{:#}", registry.register_operation(document).unwrap_err())
}

#[test]
fn undeclared_variable_is_a_registration_error() {
    let message = registration_error(
        "query Q { sites { id ...L } }
         fragment L on Site { label(lang: $lang) }",
    );
    for part in ["operation `Q`", "fragment `L`", "`$lang`"] {
        assert!(message.contains(part), "{part} is missing from: {message}");
    }
}

#[test]
fn observed_fragment_cannot_pass_a_variable_to_an_argument() {
    let message = registration_error(
        "query Q($lang: String) { sites { id ...Card } }
         fragment Card on Site @observe { name ...L }
         fragment L on Site { label(lang: $lang) }",
    );
    for part in ["fragment `Card`", "`$lang`", "fragment `L`", "observed"] {
        assert!(message.contains(part), "{part} is missing from: {message}");
    }

    // A directive argument is not part of a cache key.
    let registry = CacheRegistry::from_schema(SCHEMA).unwrap();
    registry
        .register_operation(
            "query Q($show: Boolean!) { sites { id ...Card } }
             fragment Card on Site @observe { id name @include(if: $show) }",
        )
        .unwrap();
}
