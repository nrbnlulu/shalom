use std::collections::{HashMap, HashSet};
use std::fmt::Write;
use std::sync::atomic::{AtomicU64, Ordering};

use serde_json::Value;

use crate::json_value::ShalomCacheValue;

pub type CacheKey = String;
pub type CacheRecord<S = Value> = HashMap<String, CacheValue<S>>;

#[derive(Debug, Clone, PartialEq)]
pub enum CacheValue<S = Value> {
    Scalar(S),
    List(Vec<CacheValue<S>>),
    Object(CacheRecord<S>),
    Ref(CacheKey),
}

impl<S> CacheValue<S> {
    pub fn as_ref_key(&self) -> Option<&str> {
        match self {
            CacheValue::Ref(key) => Some(key.as_str()),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RefKind {
    Id,
    Path,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LocatorSegment {
    Field(CacheKey),
    Index(usize),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CacheLocator {
    pub base: CacheKey,
    pub path: Vec<LocatorSegment>,
}

impl CacheLocator {
    pub fn root(base: CacheKey) -> Self {
        Self {
            base,
            path: Vec::new(),
        }
    }

    pub fn child_field(&self, key: CacheKey) -> Self {
        let mut path = self.path.clone();
        path.push(LocatorSegment::Field(key));
        Self {
            base: self.base.clone(),
            path,
        }
    }

    pub fn child_index(&self, index: usize) -> Self {
        let mut path = self.path.clone();
        path.push(LocatorSegment::Index(index));
        Self {
            base: self.base.clone(),
            path,
        }
    }

    pub fn to_path_key(&self) -> String {
        format_path(&self.base, &self.path)
    }
}

fn format_path(base: &str, path: &[LocatorSegment]) -> String {
    let mut key = base.to_string();
    for segment in path {
        match segment {
            LocatorSegment::Field(f) => {
                key.push('.');
                key.push_str(f);
            }
            LocatorSegment::Index(i) => {
                let _ = write!(key, "[{i}]");
            }
        }
    }
    key
}

/// A record and the stamp of the last write that could have changed it.
#[derive(Debug, Clone)]
struct Entry<S> {
    record: CacheRecord<S>,
    stamp: u64,
}

/// Stricter than `==`, which calls `-0.0` and `0.0` equal.
fn same_record<S: ShalomCacheValue>(left: &CacheRecord<S>, right: &CacheRecord<S>) -> bool {
    left.len() == right.len()
        && left
            .iter()
            .all(|(key, value)| right.get(key).is_some_and(|other| same_value(value, other)))
}

fn same_value<S: ShalomCacheValue>(left: &CacheValue<S>, right: &CacheValue<S>) -> bool {
    match (left, right) {
        (CacheValue::Scalar(left), CacheValue::Scalar(right)) => left.same_list_item(right),
        (CacheValue::List(left), CacheValue::List(right)) => {
            left.len() == right.len() && left.iter().zip(right).all(|(l, r)| same_value(l, r))
        }
        (CacheValue::Object(left), CacheValue::Object(right)) => same_record(left, right),
        (CacheValue::Ref(left), CacheValue::Ref(right)) => left == right,
        _ => false,
    }
}

/// Stamps are unique across caches, so equal stamps mean the same contents
/// even after a cache is replaced by an earlier clone of itself.
fn next_stamp() -> u64 {
    static STAMP: AtomicU64 = AtomicU64::new(1);
    STAMP.fetch_add(1, Ordering::Relaxed)
}

impl<S> Entry<S> {
    fn new(record: CacheRecord<S>) -> Self {
        Self {
            record,
            stamp: next_stamp(),
        }
    }
}

/// The serde-backed cache is the default (`NormalizedCache::new()`). When
/// constructing an empty cache with `Default::default()` and no typed values
/// to infer from, annotate the binding as `NormalizedCache`. The same applies
/// to `CacheValue` and `CacheRecord` literals containing only references.
#[derive(Debug, Clone)]
pub struct NormalizedCache<S = Value> {
    entries: HashMap<CacheKey, Entry<S>>,
    ref_index: HashMap<CacheKey, CacheLocator>,
}

impl<S> Default for NormalizedCache<S> {
    fn default() -> Self {
        Self {
            entries: HashMap::new(),
            ref_index: HashMap::new(),
        }
    }
}

impl NormalizedCache {
    pub fn new() -> Self {
        Self::default()
    }
}

impl<S: ShalomCacheValue> NormalizedCache<S> {
    /// A locator may survive replacement of a nullable field with null.
    /// Only a live value can serve as the root of a fragment read/watch.
    pub fn fragment_anchor(&self, key: &str) -> Option<std::borrow::Cow<'_, CacheValue<S>>> {
        use std::borrow::Cow;
        if let Some(locator) = self.ref_locator(key) {
            match self.resolve_locator_ref(locator)? {
                CacheValue::Scalar(value) if value.is_null() => None,
                CacheValue::Ref(entity) if self.get(entity).is_none() => None,
                value => Some(Cow::Borrowed(value)),
            }
        } else {
            self.get(key)
                .map(|_| Cow::Owned(CacheValue::Ref(key.to_owned())))
        }
    }

    pub fn clear(&mut self) {
        self.entries.clear();
        self.ref_index.clear();
    }

    pub fn get(&self, key: &str) -> Option<&CacheRecord<S>> {
        self.entries.get(key).map(|entry| &entry.record)
    }

    pub fn get_mut(&mut self, key: &str) -> Option<&mut CacheRecord<S>> {
        self.entries.get_mut(key).map(|entry| {
            entry.stamp = next_stamp();
            &mut entry.record
        })
    }

    pub fn get_or_insert(&mut self, key: CacheKey) -> &mut CacheRecord<S> {
        let entry = self
            .entries
            .entry(key)
            .or_insert_with(|| Entry::new(CacheRecord::new()));
        entry.stamp = next_stamp();
        &mut entry.record
    }

    pub fn insert(&mut self, key: CacheKey, record: CacheRecord<S>) {
        self.entries.insert(key, Entry::new(record));
    }

    /// Put back a record as it was, stamp included.
    pub(crate) fn restore(&mut self, key: CacheKey, record: CacheRecord<S>, stamp: Option<u64>) {
        let mut entry = Entry::new(record);
        if let Some(stamp) = stamp {
            entry.stamp = stamp;
        }
        self.entries.insert(key, entry);
    }

    pub fn remove(&mut self, key: &str) -> Option<CacheRecord<S>> {
        self.entries.remove(key).map(|entry| entry.record)
    }

    /// Changes whenever the record at [key] may have changed.
    pub(crate) fn stamp(&self, key: &str) -> Option<u64> {
        self.entries.get(key).map(|entry| entry.stamp)
    }

    /// Mark the records that are as they were in [previous] as unchanged, for
    /// a cache that was rebuilt from a clone of it.
    pub fn keep_unchanged_stamps(&mut self, previous: &Self) {
        for (key, entry) in &mut self.entries {
            if let Some(old) = previous.entries.get(key)
                && entry.stamp != old.stamp
                && same_record(&entry.record, &old.record)
            {
                entry.stamp = old.stamp;
            }
        }
    }

    /// Give [key] back the stamp it had when its record was [previous], if a
    /// write left the record that way.
    pub(crate) fn keep_stamp(&mut self, key: &str, previous: &CacheRecord<S>, stamp: u64) {
        if let Some(entry) = self.entries.get_mut(key)
            && same_record(&entry.record, previous)
        {
            entry.stamp = stamp;
        }
    }

    pub fn keys(&self) -> impl Iterator<Item = &CacheKey> {
        self.entries.keys()
    }

    pub fn record_ref(&mut self, key: CacheKey, locator: CacheLocator) {
        self.ref_index.insert(key, locator);
    }

    pub fn ref_locator(&self, key: &str) -> Option<&CacheLocator> {
        self.ref_index.get(key)
    }

    /// Path-anchored selections (e.g. an interface) can read fields of the
    /// same normalized entity as a concrete selection elsewhere.
    pub(crate) fn include_entity_dependencies(&self, keys: &mut HashSet<CacheKey>) {
        if self.ref_index.is_empty() {
            return;
        }
        let mut aliases = HashSet::new();
        for key in keys.iter() {
            let mut next = self.dependency_alias(key, 0);
            while let Some((alias, base_len)) = next {
                // Only search the remaining field/index suffix. Each step
                // consumes a segment, even when a reference points to itself.
                next = self.dependency_alias(&alias, base_len);
                aliases.insert(alias);
            }
        }
        keys.extend(aliases);
    }

    fn dependency_alias(&self, key: &str, base_len: usize) -> Option<(String, usize)> {
        let ends = std::iter::once(key.len()).chain(key.rmatch_indices(['.', '[']).map(|(i, _)| i));
        for end in ends.take_while(|end| *end > base_len) {
            let Some(locator) = self.ref_locator(&key[..end]) else {
                continue;
            };
            let base = match self.resolve_locator_ref(locator) {
                Some(CacheValue::Ref(entity)) => entity.clone(),
                Some(CacheValue::Object(_)) => locator.to_path_key(),
                _ => continue,
            };
            if base != key[..end] {
                return Some((format!("{base}{}", &key[end..]), base.len()));
            }
        }
        None
    }

    pub fn resolve_locator(&self, locator: &CacheLocator) -> Option<CacheValue<S>> {
        self.resolve_locator_ref(locator).cloned()
    }

    pub fn resolve_locator_ref(&self, locator: &CacheLocator) -> Option<&CacheValue<S>> {
        resolve_locator(&self.entries, locator)
    }

    pub(crate) fn prune_ref_index(&mut self) {
        let entries = &self.entries;
        self.ref_index
            .retain(|_, locator| resolve_locator(entries, locator).is_some());
    }
}

impl<S: ShalomCacheValue> NormalizedCache<S> {
    /// Deletes an entity record by its [id],
    /// unlinking all references to it across other records in the cache (removing it from lists,
    /// setting single references to null) and returns the set of changed cache ref paths along
    /// with the concrete entity key that was deleted.
    pub fn delete(&mut self, id: &str) -> Option<(HashSet<String>, CacheKey)> {
        let entity_key = self
            .entries
            .keys()
            .find(|k| k.split_once(':').map(|(_, item_id)| item_id) == Some(id))?
            .clone();

        let removed_record = self.entries.remove(&entity_key)?;

        let mut changed = HashSet::new();
        changed.insert(entity_key.clone());
        for field_key in removed_record.record.keys() {
            changed.insert(format!("{entity_key}.{field_key}"));
        }

        let mut ref_index = std::mem::take(&mut self.ref_index);

        for (record_key, entry) in self.entries.iter_mut() {
            let mut modified = false;
            for (field_key, value) in entry.record.iter_mut() {
                if matches!(value, CacheValue::Scalar(_)) {
                    continue;
                }
                let mut locator_path = vec![LocatorSegment::Field(field_key.clone())];
                if crate::selection::is_connection_key(field_key) {
                    modified |= remove_connection_edges(
                        value,
                        |node| node == entity_key,
                        record_key,
                        field_key,
                        &mut changed,
                    );
                }
                modified |= prune_cache_value(
                    value,
                    &entity_key,
                    record_key,
                    &mut locator_path,
                    &mut ref_index,
                    &mut changed,
                );
            }
            if modified {
                entry.stamp = next_stamp();
            }
        }

        self.ref_index = ref_index;
        self.prune_ref_index();

        Some((changed, entity_key))
    }
}

impl<S> NormalizedCache<S> {
    /// Remove the edges of a `@connection` field whose node matches. Returns
    /// the changed cache paths, empty when no edge matched.
    pub(crate) fn remove_connection_edges(
        &mut self,
        record_key: &str,
        field_key: &str,
        matches: impl Fn(&str) -> bool,
    ) -> HashSet<String> {
        let mut changed = HashSet::new();
        // Not `get_mut`: the record keeps its stamp when no edge matched.
        if let Some(entry) = self.entries.get_mut(record_key)
            && let Some(value) = entry.record.get_mut(field_key)
            && remove_connection_edges(value, matches, record_key, field_key, &mut changed)
        {
            entry.stamp = next_stamp();
        }
        changed
    }
}

/// An edge without its node has no place in the list: drop the edge itself
/// instead of leaving a null `node` behind. Edges hold no locators.
/// Returns whether an edge was removed.
fn remove_connection_edges<S>(
    connection: &mut CacheValue<S>,
    matches: impl Fn(&str) -> bool,
    record_key: &str,
    field_key: &str,
    changed: &mut HashSet<String>,
) -> bool {
    let Some(edges) = crate::connection::edges_mut(connection) else {
        return false;
    };
    let loaded = edges.len();
    edges.retain(|edge| !crate::connection::edge_node(edge).is_some_and(&matches));
    let removed = edges.len() != loaded;
    if removed {
        changed.insert(format!("{record_key}.{field_key}"));
    }
    removed
}

pub fn unlink_record_target<S: ShalomCacheValue>(record: &mut CacheRecord<S>, target: &str) {
    for value in record.values_mut() {
        unlink_cache_value_target(value, target);
    }
}

pub fn unlink_cache_value_target<S: ShalomCacheValue>(value: &mut CacheValue<S>, target: &str) {
    match value {
        CacheValue::Ref(k) if k == target => {
            *value = CacheValue::Scalar(S::from_json(Value::Null));
        }
        CacheValue::List(items) => {
            items.retain(|item| !matches!(item, CacheValue::Ref(k) if k == target));
            for item in items.iter_mut() {
                unlink_cache_value_target(item, target);
            }
        }
        CacheValue::Object(record) => {
            unlink_record_target(record, target);
        }
        _ => {}
    }
}

fn prune_cache_value<S: ShalomCacheValue>(
    value: &mut CacheValue<S>,
    target: &str,
    base_key: &str,
    locator_path: &mut Vec<LocatorSegment>,
    ref_index: &mut HashMap<CacheKey, CacheLocator>,
    changed: &mut HashSet<String>,
) -> bool {
    match value {
        CacheValue::Ref(k) if k == target => {
            *value = CacheValue::Scalar(S::from_json(Value::Null));
            changed.insert(format_path(base_key, locator_path));
            true
        }
        CacheValue::List(items) => {
            let mut modified = false;
            let mut removed_indices = Vec::new();

            for (orig_idx, item) in items.iter_mut().enumerate() {
                if matches!(item, CacheValue::Ref(k) if k == target) {
                    removed_indices.push(orig_idx);
                }
            }

            if !removed_indices.is_empty() {
                modified = true;
                items.retain(|item| !matches!(item, CacheValue::Ref(k) if k == target));
                for &idx in removed_indices.iter().rev() {
                    shift_list_locators(ref_index, base_key, locator_path, idx, changed);
                }
            }

            for (new_idx, item) in items.iter_mut().enumerate() {
                locator_path.push(LocatorSegment::Index(new_idx));
                if prune_cache_value(item, target, base_key, locator_path, ref_index, changed) {
                    modified = true;
                }
                locator_path.pop();
            }

            if modified {
                changed.insert(format_path(base_key, locator_path));
            }
            modified
        }
        CacheValue::Object(record) => {
            let mut modified = false;
            for (field_key, val) in record.iter_mut() {
                locator_path.push(LocatorSegment::Field(field_key.clone()));
                if prune_cache_value(val, target, base_key, locator_path, ref_index, changed) {
                    modified = true;
                }
                locator_path.pop();
            }
            if modified {
                changed.insert(format_path(base_key, locator_path));
            }
            modified
        }
        _ => false,
    }
}

fn shift_list_locators(
    ref_index: &mut HashMap<CacheKey, CacheLocator>,
    base_key: &str,
    list_path: &[LocatorSegment],
    removed_idx: usize,
    changed: &mut HashSet<String>,
) {
    if ref_index.is_empty() {
        return;
    }

    let prefix_len = list_path.len();
    let mut to_remove = Vec::new();
    let mut to_insert = Vec::new();

    for (key, locator) in ref_index.iter() {
        if locator.base == base_key
            && locator.path.len() > prefix_len
            && locator.path[..prefix_len] == *list_path
            && let LocatorSegment::Index(idx) = locator.path[prefix_len]
        {
            if idx == removed_idx {
                to_remove.push(key.clone());
            } else if idx > removed_idx {
                let mut new_locator = locator.clone();
                new_locator.path[prefix_len] = LocatorSegment::Index(idx - 1);
                let new_key = new_locator.to_path_key();
                to_remove.push(key.clone());
                to_insert.push((new_key, new_locator));
            }
        }
    }

    for k in to_remove {
        ref_index.remove(&k);
        changed.insert(k);
    }
    for (k, loc) in to_insert {
        changed.insert(k.clone());
        ref_index.insert(k, loc);
    }
}

fn resolve_locator<'a, S>(
    entries: &'a HashMap<CacheKey, Entry<S>>,
    locator: &CacheLocator,
) -> Option<&'a CacheValue<S>> {
    let base = &entries.get(&locator.base)?.record;
    let (first, rest) = locator.path.split_first()?;
    let mut current = match first {
        LocatorSegment::Field(key) => base.get(key)?,
        LocatorSegment::Index(_) => return None,
    };
    for segment in rest {
        current = match (segment, current) {
            (LocatorSegment::Field(key), CacheValue::Object(record)) => record.get(key)?,
            (LocatorSegment::Index(idx), CacheValue::List(items)) => items.get(*idx)?,
            _ => return None,
        };
    }
    Some(current)
}
