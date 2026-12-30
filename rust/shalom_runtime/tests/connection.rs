//! `@connection`: one merged edge list per field and non-pagination arguments.
use std::collections::HashSet;

use serde_json::{Map, Value, json};
use shalom_runtime::cache::NormalizedCache;
use shalom_runtime::gc::collect_garbage;
use shalom_runtime::json_value::SerdeOutput;
use shalom_runtime::selection::SelectionPlans;
use shalom_runtime::{CacheRegistry, ShalomRuntime};

const SCHEMA: &str = r#"
    type Query {
        sites(filter: String, first: Int!, after: String): SiteConnection!
        version: String
    }
    type Mutation { rename(id: ID!, name: String!): Site! }
    type SiteConnection { totalCount: Int! pageInfo: PageInfo! edges: [SiteEdge!]! }
    type SiteEdge { cursor: String! node: Site! }
    type PageInfo { hasNextPage: Boolean! hasPreviousPage: Boolean! startCursor: String endCursor: String }
    type Site { id: ID! name: String! }
"#;

const SITES: &str = r#"
    query Sites($filter: String, $first: Int!, $after: String) {
        sites(filter: $filter, first: $first, after: $after) @connection {
            totalCount
            pageInfo { hasNextPage endCursor }
            edges { cursor node { id name } }
        }
    }
"#;

struct Fixture {
    registry: CacheRegistry,
    cache: NormalizedCache,
    plans: SelectionPlans,
}

fn fixture() -> Fixture {
    let registry = CacheRegistry::from_schema(SCHEMA).unwrap();
    registry.register_operation(SITES).unwrap();
    Fixture {
        registry,
        cache: NormalizedCache::new(),
        plans: SelectionPlans::default(),
    }
}

fn vars(filter: &str, after: Option<&str>) -> Map<String, Value> {
    let mut vars = Map::new();
    vars.insert("filter".into(), json!(filter));
    vars.insert("first".into(), json!(2));
    if let Some(after) = after {
        vars.insert("after".into(), json!(after));
    }
    vars
}

fn edge(id: &str) -> Value {
    json!({"cursor": format!("c{id}"), "node": {"id": id, "name": format!("site {id}")}})
}

/// A page whose `endCursor` is the cursor of its last edge.
fn page(ids: &[&str], has_next: bool, total: usize) -> Value {
    json!({"sites": {
        "totalCount": total,
        "pageInfo": {"hasNextPage": has_next, "endCursor": ids.last().map(|id| format!("c{id}"))},
        "edges": ids.iter().map(|id| edge(id)).collect::<Vec<_>>(),
    }})
}

impl Fixture {
    fn write(&mut self, vars: &Map<String, Value>, data: &Value) -> HashSet<String> {
        self.registry
            .write_operation_to_cache(
                &mut self.cache,
                "Sites",
                None,
                Some(vars),
                data,
                &self.plans,
            )
            .unwrap()
    }

    fn read(&self, filter: &str) -> shalom_runtime::read::ReadResult {
        self.registry
            .read_operation_from_cache(
                &self.cache,
                "Sites",
                None,
                Some(&vars(filter, None)),
                SerdeOutput,
                &self.plans,
            )
            .unwrap()
    }

    fn ids(&self, filter: &str) -> Vec<String> {
        let read = self.read(filter);
        assert!(read.missing_refs.is_empty(), "{:?}", read.missing_refs);
        read.data["sites"]["edges"]
            .as_array()
            .unwrap()
            .iter()
            .map(|edge| edge["node"]["id"].as_str().unwrap().to_owned())
            .collect()
    }

    fn page_info(&self, filter: &str) -> Value {
        self.read(filter).data["sites"]["pageInfo"].clone()
    }

    /// Two loaded pages: 1 2 | 3 4, more on the server.
    fn two_pages(&mut self) {
        self.write(&vars("a", None), &page(&["1", "2"], true, 6));
        self.write(&vars("a", Some("c2")), &page(&["3", "4"], true, 6));
        assert_eq!(self.ids("a"), ["1", "2", "3", "4"]);
    }

    fn insert(&mut self, edge: &Value, at_end: bool) -> Option<HashSet<String>> {
        self.registry
            .insert_connection_edge(
                &mut self.cache,
                "Sites",
                Some(&vars("a", None)),
                edge,
                at_end,
                &self.plans,
            )
            .unwrap()
    }
}

#[test]
fn the_directive_is_client_only_and_recorded_on_the_operation() {
    let f = fixture();
    let op = f.registry.operation_by_name("Sites").unwrap();
    assert!(!op.query.contains("@connection"));
    // Generated code registers this text with the runtime.
    assert!(op.op_sdl.contains("@connection"));
    let connection = op.connection.as_ref().unwrap();
    assert_eq!(connection.field, "sites");
    assert_eq!(connection.after_variable, "after");
    assert_eq!(connection.first_variable.as_deref(), Some("first"));

    f.registry
        .register_operation("query Plain { version }")
        .unwrap();
    assert!(
        f.registry
            .operation_by_name("Plain")
            .unwrap()
            .connection
            .is_none()
    );
}

#[test]
fn a_schema_that_declares_its_own_connection_directive_keeps_it() {
    let registry = CacheRegistry::from_schema(&format!(
        "{SCHEMA}\ndirective @connection(key: String!) on FIELD"
    ))
    .unwrap();
    // Not a shape Shalom could page, and not Shalom's directive to judge.
    let op = registry
        .register_operation(r#"query Q { version @connection(key: "v") }"#)
        .unwrap();
    assert!(op.connection.is_none());
    assert!(op.query.contains(r#"@connection(key: "v")"#));
    let mut cache = NormalizedCache::new();
    registry
        .write_operation_to_cache(
            &mut cache,
            "Q",
            None,
            None,
            &json!({"version": "1"}),
            &SelectionPlans::default(),
        )
        .unwrap();
    assert!(cache.get("ROOT_QUERY").unwrap().contains_key("version"));
}

#[test]
fn unsupported_placements_and_shapes_are_rejected_at_registration() {
    let registry = CacheRegistry::from_schema(
        r#"
        type Query {
            sites(first: Int, after: String, last: Int, before: String): SiteConnection!
            site: Site
            nodes(first: Int, after: String): NodeConnection!
            entities(first: Int, after: String): EntityConnection!
        }
        type Mutation { sites(first: Int, after: String): SiteConnection! }
        type SiteConnection { pageInfo: PageInfo! edges: [SiteEdge!]! }
        type SiteEdge { node: Site! }
        type PageInfo { hasNextPage: Boolean! endCursor: String }
        type Site { id: ID! name: String! children(first: Int, after: String): SiteConnection! }
        interface Node { id: ID! }
        type NodeConnection { pageInfo: PageInfo! edges: [NodeEdge!]! }
        type NodeEdge { node: Node! }
        type EntityConnection { id: ID! pageInfo: PageInfo! edges: [SiteEdge!]! }
        directive @locale(code: String) on QUERY
        "#,
    )
    .unwrap();
    let body = "{ pageInfo { hasNextPage endCursor } edges { node { id } } }";
    let rejected = |document: String, reason: &str| {
        let error = registry
            .register_operation(&document)
            .unwrap_err()
            .to_string();
        assert!(error.contains(reason), "{document}: {error}");
    };
    rejected(
        format!(
            "query Q($after: String) {{ site {{ id children(first: 2, after: $after) @connection {body} }} }}"
        ),
        "only supported on a root field of a query",
    );
    rejected(
        format!(
            "query Q($a: String, $b: String) {{ x: sites(first: 2, after: $a) @connection {body} y: sites(first: 3, after: $b) @connection {body} }}"
        ),
        "only one @connection field",
    );
    rejected(
        format!("query Q {{ sites(first: 2) @connection {body} }}"),
        "requires `after` to be bound to an operation variable",
    );
    rejected(
        format!(
            "mutation M($after: String) {{ sites(first: 2, after: $after) @connection {body} }}"
        ),
        "only supported on a root field of a query",
    );
    // Shalom sends the cursor itself, absent for the first page.
    rejected(
        format!("query Q($after: String!) {{ sites(first: 2, after: $after) @connection {body} }}"),
        "`$after` to be nullable and to have no default value",
    );
    rejected(
        format!(
            r#"query Q($after: String = "x") {{ sites(first: 2, after: $after) @connection {body} }}"#
        ),
        "`$after` to be nullable and to have no default value",
    );
    rejected(
        format!(
            "query Q($after: String) {{ sites(first: 2, after: $after) @connection {body} other: sites(first: 2, after: $after) {body} }}"
        ),
        "cannot be used anywhere else in the operation",
    );
    rejected(
        format!(
            "query Q($after: String) @locale(code: $after) {{ sites(first: 2, after: $after) @connection {body} }}"
        ),
        "cannot be used anywhere else in the operation",
    );
    for (spread, fragment) in [
        ("... on Query { insertEdgeInto: site { id } }", ""),
        (
            "...Root",
            "fragment Root on Query { removeNodeFrom: site { id } }",
        ),
    ] {
        rejected(
            format!(
                "query Q($after: String) {{ sites(first: 2, after: $after) @connection {body} {spread} }} {fragment}"
            ),
            "is a method of its generated data class",
        );
    }
    for helper in ["insertEdgeInto", "removeNodeFrom"] {
        rejected(
            format!(
                "query Q($after: String) {{ {helper}: sites(first: 2, after: $after) @connection {body} }}"
            ),
            "is a method of its generated data class",
        );
    }
    rejected(
        format!(
            "query Q($before: String, $after: String) {{ sites(last: 2, before: $before, after: $after) @connection {body} }}"
        ),
        "forward pagination only",
    );
    rejected(
        "query Q($after: String) { sites(first: 2, after: $after) @connection { edges { node { id } } } }".into(),
        "to select `pageInfo`",
    );
    rejected(
        "query Q($after: String) { sites(first: 2, after: $after) @connection { pageInfo { hasNextPage } edges { node { id } } } }".into(),
        "to select `endCursor`",
    );
    rejected(
        "query Q($after: String) { sites(first: 2, after: $after) @connection { pageInfo { hasNextPage endCursor } items: edges { node { id } } } }".into(),
        "alias or arguments on `edges`",
    );
    rejected(
        "query Q($after: String) { sites(first: 2, after: $after) @connection { pageInfo { hasNextPage endCursor } ... on SiteConnection { edges { node { id } } } } }".into(),
        "without fragments",
    );
    rejected(
        "query Q($after: String) { sites(first: 2, after: $after) @connection { pageInfo { hasNextPage endCursor } edges { node { id } other: node { id } } } }".into(),
        "alias or arguments on `node`",
    );
    rejected(
        "query Q($after: String) { nodes(first: 2, after: $after) @connection { pageInfo { hasNextPage endCursor } edges { node { id } } } }".into(),
        "`node` to be an object type with a non-null `id` field",
    );
    rejected(
        format!(
            "query Q($after: String) {{ entities(first: 2, after: $after) @connection {body} }}"
        ),
        "an object type without an `id` field",
    );
    assert!(
        registry
            .register_fragment(&format!(
                "fragment F on Query {{ sites(first: 2, after: null) @connection {body} }}"
            ))
            .unwrap_err()
            .to_string()
            .contains("not in fragment F")
    );
}

#[test]
fn pages_share_one_list_per_filter_and_first_is_not_part_of_the_identity() {
    let mut f = fixture();
    f.two_pages();
    f.write(&vars("b", None), &page(&["9"], false, 1));

    let root = f.cache.get("ROOT_QUERY").unwrap();
    let mut keys: Vec<_> = root.keys().cloned().collect();
    keys.sort();
    assert_eq!(
        keys,
        [
            r#"sites@connection({"filter":"a"})"#,
            r#"sites@connection({"filter":"b"})"#
        ]
    );
    assert_eq!(f.ids("b"), ["9"]);
    assert_eq!(
        f.page_info("a"),
        json!({"hasNextPage": true, "endCursor": "c4"})
    );

    let mut other_page_size = vars("a", None);
    other_page_size.insert("first".into(), json!(50));
    let read = f
        .registry
        .read_operation_from_cache(
            &f.cache,
            "Sites",
            None,
            Some(&other_page_size),
            SerdeOutput,
            &f.plans,
        )
        .unwrap();
    assert_eq!(read.data["sites"]["edges"].as_array().unwrap().len(), 4);
}

#[test]
fn the_same_field_without_the_directive_keeps_one_value_per_argument_set() {
    let mut f = fixture();
    f.registry
        .register_operation(
            r#"query Plain($filter: String, $first: Int!, $after: String) {
                sites(filter: $filter, first: $first, after: $after) {
                    totalCount pageInfo { hasNextPage endCursor } edges { cursor node { id name } }
                }
            }"#,
        )
        .unwrap();
    f.two_pages();
    for (after, ids) in [(None, ["1", "2"]), (Some("c2"), ["3", "4"])] {
        f.registry
            .write_operation_to_cache(
                &mut f.cache,
                "Plain",
                None,
                Some(&vars("a", after)),
                &page(&ids, true, 6),
                &f.plans,
            )
            .unwrap();
    }
    let mut keys: Vec<_> = f.cache.get("ROOT_QUERY").unwrap().keys().cloned().collect();
    keys.sort();
    assert_eq!(
        keys,
        [
            r#"sites({"after":"c2","filter":"a","first":2})"#,
            r#"sites({"after":null,"filter":"a","first":2})"#,
            r#"sites@connection({"filter":"a"})"#,
        ]
    );
    let plain = f
        .registry
        .read_operation_from_cache(
            &f.cache,
            "Plain",
            None,
            Some(&vars("a", Some("c2"))),
            SerdeOutput,
            &f.plans,
        )
        .unwrap();
    assert_eq!(plain.data, page(&["3", "4"], true, 6));
}

#[test]
fn a_next_page_is_appended_only_when_it_continues_the_stored_end() {
    let mut f = fixture();
    // A later page cannot start a list.
    assert!(
        f.write(&vars("a", Some("c2")), &page(&["3", "4"], true, 6))
            .iter()
            .all(|key| !key.starts_with("ROOT_QUERY"))
    );
    assert!(!f.read("a").missing_refs.is_empty());

    f.two_pages();
    let before = f.read("a");

    // A repeated response, or one requested before the list was replaced.
    let changed = f.write(&vars("a", Some("c2")), &page(&["3", "4"], true, 6));
    assert!(changed.is_disjoint(&before.used_refs), "{changed:?}");
    assert_eq!(f.ids("a"), ["1", "2", "3", "4"]);

    // An edge that is already listed keeps its place.
    let changed = f.write(&vars("a", Some("c4")), &page(&["2", "5"], false, 6));
    assert!(!changed.is_disjoint(&before.used_refs));
    assert_eq!(f.ids("a"), ["1", "2", "3", "4", "5"]);
    assert_eq!(
        f.page_info("a"),
        json!({"hasNextPage": false, "endCursor": "c5"})
    );
}

#[test]
fn refetching_the_first_page_replaces_the_top_and_keeps_later_pages() {
    let mut f = fixture();
    f.two_pages();
    let before = f.read("a");

    // Unchanged: no notification.
    let changed = f.write(&vars("a", None), &page(&["1", "2"], true, 6));
    assert!(changed.is_disjoint(&before.used_refs), "{changed:?}");

    // A new item at the top pushes "2" out of the first page.
    let changed = f.write(&vars("a", None), &page(&["0", "1"], true, 7));
    assert!(!changed.is_disjoint(&before.used_refs));
    assert_eq!(f.ids("a"), ["0", "1", "2", "3", "4"]);
    // The end of the loaded list did not move, the count is fresh.
    assert_eq!(
        f.page_info("a"),
        json!({"hasNextPage": true, "endCursor": "c4"})
    );
    assert_eq!(f.read("a").data["sites"]["totalCount"], 7);

    // "4" moved to the top: it is listed once, at its new place.
    f.write(&vars("a", None), &page(&["4", "0"], true, 7));
    assert_eq!(f.ids("a"), ["4", "0", "1", "2", "3"]);

    // A removal below the first page is not seen by this refetch.
    f.write(&vars("a", None), &page(&["4", "0"], true, 6));
    assert_eq!(f.ids("a"), ["4", "0", "1", "2", "3"]);
    assert_eq!(f.read("a").data["sites"]["totalCount"], 6);

    // The loaded end still accepts the next page.
    f.write(&vars("a", Some("c4")), &page(&["5", "6"], false, 6));
    assert_eq!(f.ids("a"), ["4", "0", "1", "2", "3", "5", "6"]);
    assert_eq!(
        f.page_info("a"),
        json!({"hasNextPage": false, "endCursor": "c6"})
    );
}

#[test]
fn a_first_page_that_does_not_account_for_the_loaded_top_becomes_the_whole_list() {
    // No edge in common: any number of rows may follow the page.
    let mut f = fixture();
    f.two_pages();
    f.write(&vars("a", None), &page(&["8", "9"], true, 8));
    assert_eq!(f.ids("a"), ["8", "9"]);
    assert_eq!(
        f.page_info("a"),
        json!({"hasNextPage": true, "endCursor": "c9"})
    );
    // The page requested for the replaced list is ignored.
    f.write(&vars("a", Some("c4")), &page(&["5", "6"], true, 8));
    assert_eq!(f.ids("a"), ["8", "9"]);

    // The page ends on a new row: more new rows may follow it.
    let mut f = fixture();
    f.two_pages();
    f.write(&vars("a", None), &page(&["1", "9"], true, 7));
    assert_eq!(f.ids("a"), ["1", "9"]);

    // The server reports that this page is everything.
    let mut f = fixture();
    f.two_pages();
    f.write(&vars("a", None), &page(&["1", "2"], false, 2));
    assert_eq!(f.ids("a"), ["1", "2"]);

    // "2" is above the end of the page and not in it. It was removed, or it
    // moved below "3": keeping "4" would then hide it.
    let mut f = fixture();
    f.two_pages();
    f.write(&vars("a", None), &page(&["1", "3"], true, 5));
    assert_eq!(f.ids("a"), ["1", "3"]);
    assert_eq!(
        f.page_info("a"),
        json!({"hasNextPage": true, "endCursor": "c3"})
    );

    // Removing the row from the cache first keeps the loaded pages.
    let mut f = fixture();
    f.two_pages();
    f.cache.delete("2").unwrap();
    f.write(&vars("a", None), &page(&["1", "3"], true, 5));
    assert_eq!(f.ids("a"), ["1", "3", "4"]);
    assert_eq!(
        f.page_info("a"),
        json!({"hasNextPage": true, "endCursor": "c4"})
    );
}

#[test]
fn an_edge_keeps_the_fields_another_operation_selected() {
    let mut f = fixture();
    f.registry
        .register_operation(
            r#"query Bare($filter: String, $first: Int!, $after: String) {
                sites(filter: $filter, first: $first, after: $after) @connection {
                    pageInfo { hasNextPage endCursor } edges { node { id } }
                }
            }"#,
        )
        .unwrap();
    f.two_pages();
    f.registry
        .write_operation_to_cache(
            &mut f.cache,
            "Bare",
            None,
            Some(&vars("a", None)),
            &json!({"sites": {"pageInfo": {"hasNextPage": true, "endCursor": "c2"}, "edges": [{"node": {"id": "1"}}, {"node": {"id": "2"}}]}}),
            &f.plans,
        )
        .unwrap();
    assert_eq!(f.read("a").data["sites"]["edges"][0], edge("1"));
    assert_eq!(f.read("a").data["sites"]["totalCount"], 6);
}

#[test]
fn a_node_can_be_selected_through_a_fragment() {
    let mut f = fixture();
    f.registry
        .register_fragment("fragment SiteFields on Site { id name }")
        .unwrap();
    f.registry
        .register_operation(
            r#"query Spread($filter: String, $first: Int!, $after: String) {
                sites(filter: $filter, first: $first, after: $after) @connection {
                    totalCount pageInfo { hasNextPage endCursor } edges { cursor node { ...SiteFields } }
                }
            }"#,
        )
        .unwrap();
    for (after, ids) in [(None, ["1", "2"]), (Some("c2"), ["3", "4"])] {
        f.registry
            .write_operation_to_cache(
                &mut f.cache,
                "Spread",
                None,
                Some(&vars("a", after)),
                &page(&ids, true, 6),
                &f.plans,
            )
            .unwrap();
    }
    let read = f
        .registry
        .read_operation_from_cache(
            &f.cache,
            "Spread",
            None,
            Some(&vars("a", None)),
            SerdeOutput,
            &f.plans,
        )
        .unwrap();
    assert!(read.missing_refs.is_empty());
    assert_eq!(read.data["sites"]["edges"].as_array().unwrap().len(), 4);
    assert_eq!(read.data["sites"]["edges"][3], edge("4"));
    // The same list as the query that selects the node fields directly.
    assert_eq!(f.ids("a"), ["1", "2", "3", "4"]);
}

#[test]
fn deleting_an_entity_removes_its_edge() {
    let mut f = fixture();
    f.two_pages();
    f.write(&vars("b", None), &page(&["2", "9"], false, 2));
    let before = f.read("a");

    let (changed, entity) = f.cache.delete("2").unwrap();
    assert_eq!(entity, "Site:2");
    assert!(!changed.is_disjoint(&before.used_refs));
    // The read stays complete: no edge is left with a null node.
    assert_eq!(f.ids("a"), ["1", "3", "4"]);
    assert_eq!(f.ids("b"), ["9"]);
}

#[test]
fn an_edge_can_be_inserted_and_removed_without_a_page() {
    let mut f = fixture();
    assert_eq!(f.insert(&edge("7"), false), None);
    assert!(f.cache.get("Site:7").is_none());

    f.two_pages();
    let before = f.read("a");
    let changed = f.insert(&edge("7"), false).unwrap();
    assert!(!changed.is_disjoint(&before.used_refs));
    assert!(changed.contains("Site:7"));
    assert_eq!(f.ids("a"), ["7", "1", "2", "3", "4"]);
    f.insert(&edge("8"), true).unwrap();
    assert_eq!(f.ids("a"), ["7", "1", "2", "3", "4", "8"]);

    // A listed node is updated where it is; an identical edge changes nothing.
    assert!(f.insert(&edge("3"), false).unwrap().is_empty());
    let renamed = json!({"cursor": "c3", "node": {"id": "3", "name": "renamed"}});
    let changed = f.insert(&renamed, false).unwrap();
    assert_eq!(changed, HashSet::from(["Site:3.name".to_owned()]));
    assert_eq!(f.ids("a"), ["7", "1", "2", "3", "4", "8"]);
    assert_eq!(f.read("a").data["sites"]["edges"][3], renamed);

    // An incomplete edge would make the whole list unreadable.
    let error = f
        .registry
        .insert_connection_edge(
            &mut f.cache,
            "Sites",
            Some(&vars("a", None)),
            &json!({"cursor": "c5", "node": {"id": "5"}}),
            false,
            &f.plans,
        )
        .unwrap_err();
    assert_eq!(error.to_string(), "edge.node.name is required");
    assert!(f.cache.get("Site:5").is_none());

    let remove = |f: &mut Fixture, filter: &str, id: &str| {
        f.registry
            .remove_connection_node(&mut f.cache, "Sites", Some(&vars(filter, None)), id)
            .unwrap()
    };
    assert!(remove(&mut f, "a", "404").is_empty());
    assert!(remove(&mut f, "b", "7").is_empty());
    assert!(!remove(&mut f, "a", "7").is_disjoint(&before.used_refs));
    assert_eq!(f.ids("a"), ["1", "2", "3", "4", "8"]);
    // Only the edge goes: the entity is still readable elsewhere.
    assert!(f.cache.get("Site:7").is_some());

    // The inserted tail does not move the end the next page continues from.
    f.write(&vars("a", Some("c4")), &page(&["8", "5"], false, 6));
    assert_eq!(f.ids("a"), ["1", "2", "3", "4", "8", "5"]);
}

#[test]
fn a_refetch_decides_the_place_of_an_inserted_row() {
    // The server lists the new row on top as well: the loaded pages stay.
    let mut f = fixture();
    f.two_pages();
    f.insert(&edge("0"), false).unwrap();
    f.write(&vars("a", None), &page(&["0", "1"], true, 7));
    assert_eq!(f.ids("a"), ["0", "1", "2", "3", "4"]);

    // The server lists it somewhere below the first page. The page does
    // not account for a loaded row above its end, so it is the whole list.
    let mut f = fixture();
    f.two_pages();
    f.insert(&edge("0"), false).unwrap();
    f.write(&vars("a", None), &page(&["1", "2"], true, 7));
    assert_eq!(f.ids("a"), ["1", "2"]);

    // A row inserted at the end is below every page and stays there.
    let mut f = fixture();
    f.two_pages();
    f.insert(&edge("9"), true).unwrap();
    f.write(&vars("a", None), &page(&["1", "2"], true, 7));
    assert_eq!(f.ids("a"), ["1", "2", "3", "4", "9"]);

    // A row removed from the list only comes back with the page that has it.
    let mut f = fixture();
    f.two_pages();
    f.registry
        .remove_connection_node(&mut f.cache, "Sites", Some(&vars("a", None)), "1")
        .unwrap();
    f.write(&vars("a", None), &page(&["1", "2"], true, 6));
    assert_eq!(f.ids("a"), ["1", "2", "3", "4"]);
}

/// A watch reads through the reader that reuses list entities (#197). For a
/// connection it must give what a full read gives, after every kind of change.
#[test]
fn a_reusing_read_of_a_connection_matches_a_full_read() {
    use shalom_runtime::read_memo::ReadMemo;

    let mut f = fixture();
    let mut memo = ReadMemo::default();
    let mut check = |f: &Fixture, step: &str| {
        let variables = vars("a", None);
        let reused = f
            .registry
            .read_operation_reusing(
                &f.cache,
                "Sites",
                None,
                Some(&variables),
                SerdeOutput,
                &f.plans,
                &mut memo,
            )
            .unwrap();
        let full = f.read("a");
        assert_eq!(reused.data, full.data, "data differs after {step}");
        assert_eq!(
            reused.used_refs, full.used_refs,
            "dependencies differ after {step}"
        );
        assert_eq!(
            reused.missing_refs, full.missing_refs,
            "missing keys differ after {step}"
        );
    };
    check(&f, "nothing is loaded");
    f.write(&vars("a", None), &page(&["1", "2"], true, 6));
    check(&f, "the first page");
    check(&f, "no change");
    f.write(&vars("a", Some("c2")), &page(&["3", "4"], true, 6));
    check(&f, "a next page");
    f.write(&vars("a", None), &page(&["0", "1"], true, 7));
    check(&f, "a refetch that keeps the later pages");
    f.insert(
        &json!({"cursor": "c3", "node": {"id": "3", "name": "renamed"}}),
        false,
    )
    .unwrap();
    check(&f, "an edge updated in place");
    f.insert(&edge("9"), true).unwrap();
    check(&f, "an inserted edge");
    f.registry
        .remove_connection_node(&mut f.cache, "Sites", Some(&vars("a", None)), "9")
        .unwrap();
    check(&f, "a removed edge");
    f.cache.delete("2").unwrap();
    check(&f, "a deleted entity");
    f.write(&vars("a", None), &page(&["7", "8"], true, 9));
    check(&f, "a refetch that resets the list");
    f.registry
        .evict_from_cache(&mut f.cache, "Sites", Some(&vars("a", None)))
        .unwrap();
    check(&f, "an eviction");
}

#[test]
fn evicting_drops_every_loaded_page_of_one_filter() {
    let mut f = fixture();
    f.two_pages();
    f.write(&vars("b", None), &page(&["9"], false, 1));
    let before = f.read("a");

    let changed = f
        .registry
        .evict_from_cache(&mut f.cache, "Sites", Some(&vars("a", None)))
        .unwrap();
    assert!(!changed.is_disjoint(&before.used_refs));
    assert!(!f.read("a").missing_refs.is_empty());
    assert_eq!(f.ids("b"), ["9"]);
}

#[test]
fn garbage_collection_keeps_a_watched_connection_and_its_nodes() {
    let mut f = fixture();
    f.two_pages();
    f.write(&vars("b", None), &page(&["9"], false, 1));
    let watched = f.read("a").used_refs;

    collect_garbage(&mut f.cache, &watched);
    assert_eq!(f.ids("a"), ["1", "2", "3", "4"]);
    assert!(f.cache.get("Site:9").is_none());
    assert!(!f.read("b").missing_refs.is_empty());

    collect_garbage(&mut f.cache, &HashSet::new());
    assert!(f.cache.get("Site:1").is_none());
}

#[test]
fn a_connection_directive_declared_over_two_lines_is_the_schemas_own() {
    for declaration in [
        "directive\n@connection(key: String!) on FIELD",
        "directive  @connection(key: String!) on FIELD",
    ] {
        let registry = CacheRegistry::from_schema(&format!("{SCHEMA}\n{declaration}")).unwrap();
        let op = registry
            .register_operation(r#"query Q { version @connection(key: "v") }"#)
            .unwrap();
        assert!(op.connection.is_none(), "{declaration}");
    }
    // A comment or a longer name is not a declaration of `@connection`.
    for other in [
        "# directive @connection on FIELD",
        "directive @connectionOther on FIELD",
    ] {
        let registry = CacheRegistry::from_schema(&format!("{SCHEMA}\n{other}")).unwrap();
        let op = registry.register_operation(SITES).unwrap();
        assert!(op.connection.is_some(), "{other}");
    }
}

#[test]
fn inserting_a_listed_node_keeps_the_edge_fields_it_does_not_select() {
    let mut f = fixture();
    f.registry
        .register_operation(
            r#"query Bare($filter: String, $first: Int!, $after: String) {
                sites(filter: $filter, first: $first, after: $after) @connection {
                    pageInfo { hasNextPage endCursor } edges { node { id } }
                }
            }"#,
        )
        .unwrap();
    f.two_pages();
    f.registry
        .insert_connection_edge(
            &mut f.cache,
            "Bare",
            Some(&vars("a", None)),
            &json!({"node": {"id": "3"}}),
            false,
            &f.plans,
        )
        .unwrap()
        .unwrap();
    assert_eq!(f.ids("a"), ["1", "2", "3", "4"]);
    assert_eq!(f.read("a").data["sites"]["edges"][2], edge("3"));
}

#[test]
fn a_next_page_updates_the_edge_fields_of_a_listed_node() {
    let mut f = fixture();
    f.two_pages();
    let before = f.read("a");
    let mut next = page(&["4", "5"], false, 6);
    next["sites"]["edges"][0]["cursor"] = json!("c4-moved");
    let changed = f.write(&vars("a", Some("c4")), &next);
    assert!(!changed.is_disjoint(&before.used_refs));
    // Updated where it is, and not listed twice.
    assert_eq!(f.ids("a"), ["1", "2", "3", "4", "5"]);
    assert_eq!(f.read("a").data["sites"]["edges"][3]["cursor"], "c4-moved");
}

#[test]
fn a_node_listed_twice_in_one_page_is_listed_once() {
    let mut f = fixture();
    f.write(&vars("a", None), &page(&["1", "2", "1"], true, 6));
    assert_eq!(f.ids("a"), ["1", "2"]);
    f.write(&vars("a", Some("c1")), &page(&["3", "3", "4"], true, 6));
    assert_eq!(f.ids("a"), ["1", "2", "3", "4"]);
    // A refetch of the top over a loaded list as well.
    f.write(&vars("a", None), &page(&["0", "0", "1"], true, 7));
    assert_eq!(f.ids("a"), ["0", "1", "2", "3", "4"]);
}

/// Fragments that the operation spreads count like its own selections.
#[test]
fn the_variables_of_a_connection_are_followed_into_fragments() {
    let schema = format!("{SCHEMA}\ndirective @tag(value: String, size: Int) on FIELD");
    let body = "{ pageInfo { hasNextPage endCursor } edges { node { id ...Tagged } } }";
    let register = |query: &str, fragments: &str| {
        CacheRegistry::from_schema(&schema)
            .unwrap()
            .register_operation(&format!("{query} {fragments}"))
    };
    let query = format!(
        "query Q($first: Int!, $after: String) {{ sites(first: $first, after: $after) @connection {body} }}"
    );
    for fragments in [
        "fragment Tagged on Site { name @tag(value: $after) }",
        "fragment Tagged on Site { ...Deeper } fragment Deeper on Site { name @tag(value: $after) }",
    ] {
        let error = register(&query, fragments).unwrap_err().to_string();
        assert!(error.contains("cannot be used anywhere else"), "{error}");
    }
    let op = register(
        &query,
        "fragment Tagged on Site { name @tag(size: $first) }",
    )
    .unwrap();
    assert_eq!(op.connection.as_ref().unwrap().first_variable, None);
    let op = register(&query, "fragment Tagged on Site { name }").unwrap();
    assert_eq!(
        op.connection.as_ref().unwrap().first_variable.as_deref(),
        Some("first")
    );
}

/// The page size is not part of a list's identity, so evicting with another
/// one must also request the list again.
#[tokio::test]
async fn evicting_with_another_page_size_requests_the_observed_list_again() {
    use shalom_runtime::sansio_protocols::GraphQLResponse;
    use shalom_runtime::sansio_protocols::host::HostLink;
    use std::sync::Arc;
    use std::time::Duration;
    use tokio_stream::StreamExt;

    let link = Arc::new(HostLink::new());
    let mut outgoing = link.take_request_stream().expect("request stream");
    let runtime = ShalomRuntime::init(SCHEMA, vec![], Default::default()).unwrap();
    let op = runtime.register_operation(SITES).unwrap();
    let id = runtime.execute_operation(
        op,
        Some(vars("a", None)),
        shalom_runtime::ExecutionPolicy::NetworkFirst,
        link.clone(),
        None,
        None,
    );
    let mut responses = runtime.subscription_stream(&id).unwrap();
    let first = outgoing.next().await.expect("first request");
    let Value::Object(data) = page(&["1", "2"], true, 4) else {
        unreachable!()
    };
    link.send_response(
        first.id,
        GraphQLResponse::Data {
            data,
            errors: None,
            extensions: None,
        },
    )
    .unwrap();
    link.complete(first.id);
    responses.next().await.unwrap().unwrap();

    let mut other_size = vars("a", None);
    other_size.insert("first".into(), json!(50));
    assert!(runtime.evict_operation("Sites", Some(&other_size)).unwrap());
    let again = tokio::time::timeout(Duration::from_secs(2), outgoing.next())
        .await
        .expect("the observed list was not requested again")
        .expect("request stream closed");
    // The observer's own request, with its own page size.
    assert_eq!(again.request.variables.get("first"), Some(&json!(2)));
}

#[tokio::test]
async fn the_serde_runtime_merges_pages_and_notifies_the_first_page_subscription() {
    use tokio_stream::StreamExt;

    let runtime = ShalomRuntime::init(SCHEMA, vec![], Default::default()).unwrap();
    let op = runtime.register_operation(SITES).unwrap();
    let ids = |data: &Value| -> Vec<String> {
        data["sites"]["edges"]
            .as_array()
            .unwrap()
            .iter()
            .map(|edge| edge["node"]["id"].as_str().unwrap().to_owned())
            .collect()
    };
    runtime
        .normalize(&op, page(&["1", "2"], true, 4), Some(&vars("a", None)))
        .unwrap();
    let id = runtime.create_operation_subscription(
        op.clone(),
        Some(vars("a", None)),
        shalom_runtime::ExecutionPolicy::CacheFirst,
    );
    let mut stream = runtime.subscription_stream(&id).unwrap();
    assert_eq!(ids(&stream.next().await.unwrap().unwrap().data), ["1", "2"]);

    runtime
        .normalize(
            &op,
            page(&["3", "4"], false, 4),
            Some(&vars("a", Some("c2"))),
        )
        .unwrap();
    assert_eq!(
        ids(&stream.next().await.unwrap().unwrap().data),
        ["1", "2", "3", "4"]
    );

    assert!(runtime.delete("3").unwrap());
    assert_eq!(
        ids(&stream.next().await.unwrap().unwrap().data),
        ["1", "2", "4"]
    );

    assert!(
        runtime
            .evict_operation("Sites", Some(&vars("a", None)))
            .unwrap()
    );
    assert!(
        runtime
            .try_read_operation("Sites", Some(&vars("a", None)))
            .unwrap()
            .is_none()
    );
}

mod reuse {
    //! A watched read reuses the nodes it built before, and its result must
    //! stay what a full read gives.
    use std::cell::Cell;
    use std::collections::HashSet;

    use serde_json::{Map, Value, json};
    use shalom_runtime::CacheRegistry;
    use shalom_runtime::cache::NormalizedCache;
    use shalom_runtime::gc::collect_garbage;
    use shalom_runtime::json_value::{JsonOutput, SerdeOutput};
    use shalom_runtime::read_memo::{KeepOutput, ReadMemo};
    use shalom_runtime::selection::SelectionPlans;

    const SCHEMA: &str = "
        type Query {
            sites(first: Int!, after: String): SiteConnection!
            site(id: ID!): Site
            owner(id: ID!): Owner
        }
        type SiteConnection { pageInfo: PageInfo! edges: [SiteEdge!]! }
        type SiteEdge { cursor: String! node: Site! }
        type PageInfo { hasNextPage: Boolean! endCursor: String }
        type Site { id: ID! name: String! owner: Owner tags: [Tag!]! }
        type Owner { id: ID! name: String! }
        type Tag { id: ID! label: String! }
    ";
    const NODE: &str = "id name owner { id name } tags { id label }";
    /// The two watched queries: plain, and with an observed fragment on the node.
    const WATCHED: [&str; 2] = ["Sites", "SiteCards"];

    /// Counts the reused nodes and list items.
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
        memos: [ReadMemo<Value>; 2],
        counting: Counting,
    }

    fn page_vars(after: Option<&str>) -> Map<String, Value> {
        let mut vars = Map::from_iter([("first".to_string(), json!(3))]);
        if let Some(after) = after {
            vars.insert("after".into(), json!(after));
        }
        vars
    }

    fn id_vars(id: &str) -> Map<String, Value> {
        Map::from_iter([("id".to_string(), json!(id))])
    }

    impl Harness {
        fn new() -> Self {
            let registry = CacheRegistry::from_schema(SCHEMA).unwrap();
            registry
                .register_fragment("fragment SiteCard on Site @observe { name owner { id name } }")
                .unwrap();
            let connection = |name: &str, node: &str| {
                format!(
                    "query {name}($first: Int!, $after: String) {{
                        sites(first: $first, after: $after) @connection {{
                            pageInfo {{ hasNextPage endCursor }} edges {{ cursor node {{ {node} }} }}
                        }}
                    }}"
                )
            };
            for document in [
                connection("Sites", NODE),
                connection("SiteCards", &format!("{NODE} ...SiteCard")),
                format!("query OneSite($id: ID!) {{ site(id: $id) {{ {NODE} }} }}"),
                "query OneOwner($id: ID!) { owner(id: $id) { id name } }".to_string(),
            ] {
                registry.register_operation(&document).unwrap();
            }
            Self {
                registry,
                cache: NormalizedCache::new(),
                plans: SelectionPlans::default(),
                memos: Default::default(),
                counting: Counting::default(),
            }
        }

        fn write(&mut self, name: &str, vars: &Map<String, Value>, data: &Value) {
            self.registry
                .write_operation_to_cache(
                    &mut self.cache,
                    name,
                    None,
                    Some(vars),
                    data,
                    &self.plans,
                )
                .unwrap();
        }

        fn page(&mut self, after: Option<&str>, nodes: &[Value], has_next: bool) {
            let data = json!({"sites": {
                "pageInfo": {
                    "hasNextPage": has_next,
                    "endCursor": nodes.last().map(|node| format!("c{}", node["id"].as_str().unwrap())),
                },
                "edges": nodes.iter().map(edge).collect::<Vec<_>>(),
            }});
            self.write("Sites", &page_vars(after), &data);
        }

        fn end_cursor(&self) -> Option<String> {
            let read = self
                .registry
                .read_operation_from_cache(
                    &self.cache,
                    "Sites",
                    None,
                    Some(&page_vars(None)),
                    SerdeOutput,
                    &self.plans,
                )
                .ok()?;
            read.data["sites"]["pageInfo"]["endCursor"]
                .as_str()
                .map(str::to_owned)
        }

        /// Reads both watched queries. Returns what the first one reused and
        /// the keys it depends on.
        fn check(&mut self, context: &str) -> (usize, HashSet<String>) {
            let mut first = None;
            for (name, memo) in WATCHED.iter().zip(&mut self.memos) {
                self.counting.restored.set(0);
                let vars = page_vars(None);
                let reused = self.registry.read_operation_reusing(
                    &self.cache,
                    name,
                    None,
                    Some(&vars),
                    &self.counting,
                    &self.plans,
                    memo,
                );
                let full = self.registry.read_operation_from_cache(
                    &self.cache,
                    name,
                    None,
                    Some(&vars),
                    SerdeOutput,
                    &self.plans,
                );
                match (reused, full) {
                    (Ok(reused), Ok(full)) => {
                        assert_eq!(
                            reused.data, full.data,
                            "{name}: data differs after {context}"
                        );
                        assert_eq!(
                            reused.used_refs, full.used_refs,
                            "{name}: dependencies differ after {context}"
                        );
                        assert_eq!(
                            reused.missing_refs, full.missing_refs,
                            "{name}: missing keys differ after {context}"
                        );
                        first.get_or_insert((self.counting.restored.get(), full.used_refs));
                    }
                    (Err(_), Err(_)) => {}
                    (reused, full) => {
                        panic!("{name}: only one read failed after {context}: {reused:?} {full:?}")
                    }
                }
            }
            first.unwrap_or_default()
        }
    }

    fn edge(node: &Value) -> Value {
        json!({"cursor": format!("c{}", node["id"].as_str().unwrap()), "node": node})
    }

    fn site(id: &str, name: &str) -> Value {
        json!({"id": id, "name": name, "owner": {"id": "o1", "name": "Ada"}, "tags": []})
    }

    #[test]
    fn an_unchanged_node_is_not_rebuilt() {
        let mut h = Harness::new();
        let first: Vec<Value> = ["1", "2", "3"].iter().map(|id| site(id, "n")).collect();
        h.page(None, &first, true);
        assert_eq!(h.check("the first page").0, 0);
        assert_eq!(h.check("no change").0, 3);

        h.page(Some("c3"), &[site("4", "n"), site("5", "n")], true);
        assert_eq!(h.check("a next page").0, 3);

        h.write(
            "OneSite",
            &id_vars("2"),
            &json!({"site": site("2", "renamed")}),
        );
        assert_eq!(h.check("one renamed node").0, 4);

        h.write(
            "OneOwner",
            &id_vars("o1"),
            &json!({"owner": {"id": "o1", "name": "Grace"}}),
        );
        // Every node shows the owner, so every node is rebuilt.
        assert_eq!(h.check("a renamed shared owner").0, 0);
        assert_eq!(h.check("no change").0, 5);

        // Moving nodes does not rebuild them.
        let moved: Vec<Value> = ["0", "1", "2"]
            .iter()
            .map(|id| json!({"id": id, "name": if *id == "2" { "renamed" } else { "n" }, "owner": {"id": "o1", "name": "Grace"}, "tags": []}))
            .collect();
        h.page(None, &moved, true);
        // "1" and "2" from the page, "3", "4" and "5" kept below it.
        assert_eq!(h.check("a refetch with a new row on top").0, 5);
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

        fn site(&mut self) -> Value {
            let owner = match self.below(4) {
                0 => Value::Null,
                id => self.owner(id),
            };
            let tags: Vec<Value> = (0..self.below(3))
                .map(|_| {
                    let id = self.below(3);
                    json!({"id": format!("t{id}"), "label": format!("label {}", self.below(2))})
                })
                .collect();
            json!({
                "id": format!("{}", self.below(9)),
                "name": format!("name {}", self.below(3)),
                "owner": owner,
                "tags": tags,
            })
        }

        fn owner(&mut self, id: usize) -> Value {
            json!({"id": format!("o{id}"), "name": format!("owner {}", self.below(2))})
        }

        /// Sites with distinct ids, as one response would hold.
        fn sites(&mut self, count: usize) -> Vec<Value> {
            let mut sites: Vec<Value> = Vec::new();
            while sites.len() < count {
                let site = self.site();
                if sites.iter().all(|other| other["id"] != site["id"]) {
                    sites.push(site);
                }
            }
            sites
        }
    }

    #[test]
    fn reusing_reads_match_full_reads_across_random_changes() {
        for seed in [1, 7, 42] {
            let mut r = Random(seed);
            let mut h = Harness::new();
            let mut watched = HashSet::new();
            let mut reused = 0;
            for step in 0..400 {
                let change = match r.below(10) {
                    0 | 1 => {
                        let nodes = r.sites(3);
                        let has_next = r.below(4) != 0;
                        h.page(None, &nodes, has_next);
                        "a first page"
                    }
                    2 | 3 => {
                        if let Some(after) = h.end_cursor() {
                            let nodes = r.sites(2);
                            let has_next = r.below(2) == 0;
                            h.page(Some(&after), &nodes, has_next);
                        }
                        "a next page"
                    }
                    4 => {
                        let node = r.site();
                        let at_end = r.below(2) == 0;
                        h.registry
                            .insert_connection_edge(
                                &mut h.cache,
                                "Sites",
                                Some(&page_vars(None)),
                                &edge(&node),
                                at_end,
                                &h.plans,
                            )
                            .unwrap();
                        "an inserted edge"
                    }
                    5 => {
                        let id = format!("{}", r.below(9));
                        h.registry
                            .remove_connection_node(
                                &mut h.cache,
                                "Sites",
                                Some(&page_vars(None)),
                                &id,
                            )
                            .unwrap();
                        "a removed edge"
                    }
                    6 => {
                        let id = match r.below(3) {
                            0 => format!("o{}", r.below(4)),
                            1 => format!("t{}", r.below(3)),
                            _ => format!("{}", r.below(9)),
                        };
                        h.cache.delete(&id);
                        "a deleted entity"
                    }
                    7 => {
                        let node = r.site();
                        let id = node["id"].as_str().unwrap().to_owned();
                        h.write("OneSite", &id_vars(&id), &json!({"site": node}));
                        "a node written by another query"
                    }
                    8 => {
                        let id = r.below(4);
                        let owner = r.owner(id);
                        h.write(
                            "OneOwner",
                            &id_vars(&format!("o{id}")),
                            &json!({"owner": owner}),
                        );
                        "an owner written by another query"
                    }
                    _ => {
                        if r.below(3) == 0 {
                            h.registry
                                .evict_from_cache(&mut h.cache, "Sites", Some(&page_vars(None)))
                                .unwrap();
                            "an eviction"
                        } else {
                            collect_garbage(&mut h.cache, &watched);
                            "a garbage collection"
                        }
                    }
                };
                let (restored, used) = h.check(&format!("{change} (seed {seed}, step {step})"));
                reused += restored;
                watched = used;
            }
            assert!(reused > 0, "seed {seed} never reused a node");
        }
    }
}
