//! Relay connections marked `@connection`. The cache keeps one merged edge
//! list per field and non-pagination arguments instead of one value per page.
use std::collections::{HashMap, HashSet};

use serde_json::Value;

use crate::cache::{CacheRecord, CacheValue};
use crate::json_value::ShalomCacheValue;

pub(crate) const EDGES: &str = "edges";
pub(crate) const NODE: &str = "node";
const PAGE_INFO: &str = "pageInfo";
const HAS_NEXT_PAGE: &str = "hasNextPage";
const END_CURSOR: &str = "endCursor";

/// The entity an edge points to. Edges are compared by this identity only.
pub(crate) fn edge_node<S>(edge: &CacheValue<S>) -> Option<&str> {
    match edge {
        CacheValue::Object(edge) => edge.get(NODE)?.as_ref_key(),
        _ => None,
    }
}

pub(crate) fn edges_mut<S>(connection: &mut CacheValue<S>) -> Option<&mut Vec<CacheValue<S>>> {
    match connection {
        CacheValue::Object(connection) => match connection.get_mut(EDGES)? {
            CacheValue::List(edges) => Some(edges),
            _ => None,
        },
        _ => None,
    }
}

pub(crate) fn page_info<S>(connection: &CacheValue<S>) -> Option<&CacheValue<S>> {
    match connection {
        CacheValue::Object(connection) => connection
            .get(PAGE_INFO)
            .filter(|info| matches!(info, CacheValue::Object(_))),
        _ => None,
    }
}

/// Where each listed node is.
fn positions<S>(edges: &[CacheValue<S>]) -> HashMap<&str, usize> {
    edges
        .iter()
        .enumerate()
        .filter_map(|(index, edge)| Some((edge_node(edge)?, index)))
        .collect()
}

fn take_edges<S>(connection: &mut CacheRecord<S>) -> Option<Vec<CacheValue<S>>> {
    match connection.remove(EDGES)? {
        CacheValue::List(edges) => Some(edges),
        other => {
            connection.insert(EDGES.to_owned(), other);
            None
        }
    }
}

fn page_info_is<S: ShalomCacheValue>(
    connection: &CacheRecord<S>,
    field: &str,
    expected: &Value,
) -> bool {
    let Some(CacheValue::Object(info)) = connection.get(PAGE_INFO) else {
        return false;
    };
    matches!(info.get(field), Some(CacheValue::Scalar(value)) if value.equals_json(expected))
}

/// Write the fields of `page` over `stored`, like any embedded object. The
/// stored `keep` fields of `pageInfo` describe an end of the list that
/// `page` does not cover, and stay.
fn overlay<S>(stored: &mut CacheRecord<S>, page: CacheRecord<S>, keep: &[&str]) {
    for (field, value) in page {
        match (stored.get_mut(&field), value) {
            (Some(CacheValue::Object(stored)), CacheValue::Object(page)) if field == PAGE_INFO => {
                for (field, value) in page {
                    if !(keep.contains(&field.as_str()) && stored.contains_key(&field)) {
                        stored.insert(field, value);
                    }
                }
            }
            (_, value) => {
                stored.insert(field, value);
            }
        }
    }
}

/// A page that lists a node twice lists it once, where it is first.
pub(crate) fn dedup_edges<S>(page: &mut CacheRecord<S>) {
    if let Some(CacheValue::List(edges)) = page.get_mut(EDGES) {
        let mut seen = std::collections::HashSet::new();
        edges.retain(|edge| edge_node(edge).is_none_or(|node| seen.insert(node.to_owned())));
    }
}

/// Like any embedded object, an edge written over a stored one keeps the
/// fields that the writing operation does not select.
pub(crate) fn keep_unselected<S: Clone>(edge: &mut CacheValue<S>, stored: &CacheValue<S>) {
    if let (CacheValue::Object(edge), CacheValue::Object(stored)) = (edge, stored) {
        for (field, value) in stored {
            if !edge.contains_key(field) {
                edge.insert(field.clone(), value.clone());
            }
        }
    }
}

pub(crate) struct Merged<S> {
    pub connection: CacheRecord<S>,
    pub changed: bool,
}

/// Merge a fetched page into the stored connection. Edges are identified by
/// the entity their `node` refers to.
///
/// A page fetched with `after` continues the list. It is appended when
/// `after` is the stored `endCursor`. Otherwise it answers a request made for
/// a list that has since been replaced, and is ignored.
///
/// A page fetched without `after` is the current top of the list. It is
/// placed on top of the stored list when it ends on a stored edge and holds
/// every stored edge above that one: the page then accounts for all of them,
/// so it replaces them, and the stored edges below stay, with the `endCursor`
/// and `hasNextPage` that describe their end.
///
/// In every other case the page becomes the whole list. A page that ends on
/// a new edge may be followed by more new ones, and a stored edge missing
/// from the page was either removed or moved below it. Keeping the stored
/// edges below would then hide rows that the server still lists.
pub(crate) fn merge_page<S: ShalomCacheValue>(
    mut stored: CacheRecord<S>,
    mut page: CacheRecord<S>,
    after: &Value,
) -> Merged<S> {
    let appending = !after.is_null();
    if appending && !page_info_is(&stored, END_CURSOR, after) {
        return Merged {
            connection: stored,
            changed: false,
        };
    }
    let page_edges = take_edges(&mut page);
    if appending && page_edges.is_none() {
        return Merged {
            connection: stored,
            changed: false,
        };
    }
    let stored_edges = take_edges(&mut stored);
    let before = stored.clone();
    let mut changed = stored_edges.is_none();
    let mut stored_edges = stored_edges.unwrap_or_default();

    if appending {
        let loaded = stored_edges.len();
        let positions = positions(&stored_edges);
        let mut fresh = Vec::new();
        let mut listed = Vec::new();
        for edge in page_edges.unwrap_or_default() {
            match edge_node(&edge).and_then(|node| positions.get(node)) {
                Some(&position) => listed.push((position, edge)),
                None => fresh.push(edge),
            }
        }
        drop(positions);
        // A listed row is updated where it is.
        for (position, mut edge) in listed {
            keep_unselected(&mut edge, &stored_edges[position]);
            changed |= stored_edges[position] != edge;
            stored_edges[position] = edge;
        }
        stored_edges.extend(fresh);
        overlay(&mut stored, page, &["startCursor", "hasPreviousPage"]);
        changed |= stored_edges.len() != loaded || stored != before;
        stored.insert(EDGES.to_owned(), CacheValue::List(stored_edges));
        return Merged {
            connection: stored,
            changed,
        };
    }

    let Some(mut edges) = page_edges else {
        overlay(&mut stored, page, &[]);
        return Merged {
            connection: stored,
            changed: true,
        };
    };
    let anchor = {
        let positions = positions(&stored_edges);
        for edge in edges.iter_mut() {
            let Some(position) = edge_node(edge).and_then(|node| positions.get(node)) else {
                continue;
            };
            keep_unselected(edge, &stored_edges[*position]);
        }
        edges
            .last()
            .and_then(edge_node)
            .and_then(|node| positions.get(node).copied())
    };
    let fetched: HashSet<&str> = edges.iter().filter_map(edge_node).collect();
    let missing = |edge: &CacheValue<S>| edge_node(edge).is_none_or(|node| !fetched.contains(node));
    let anchor = anchor.filter(|anchor| {
        !page_info_is(&page, HAS_NEXT_PAGE, &Value::Bool(false))
            && !stored_edges[..=*anchor].iter().any(&missing)
    });
    let mut below = anchor.map_or_else(Vec::new, |anchor| stored_edges.split_off(anchor + 1));
    let loaded_below = below.len();
    below.retain(missing);
    drop(fetched);
    changed |= below.len() != loaded_below || edges != stored_edges;
    let keep: &[&str] = if below.is_empty() {
        &[]
    } else {
        &[END_CURSOR, HAS_NEXT_PAGE]
    };
    edges.extend(below);
    overlay(&mut stored, page, keep);
    changed |= stored != before;
    stored.insert(EDGES.to_owned(), CacheValue::List(edges));
    Merged {
        connection: stored,
        changed,
    }
}

/// Whether `key` is `prefix` or a path below it.
pub(crate) fn is_inside(key: &str, prefix: &str) -> bool {
    key.strip_prefix(prefix)
        .is_some_and(|rest| rest.is_empty() || rest.starts_with(['.', '[']))
}
