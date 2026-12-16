use std::collections::{HashMap, HashSet, VecDeque};
use std::time::Duration;
#[cfg(not(target_arch = "wasm32"))]
use std::time::Instant;
#[cfg(target_arch = "wasm32")]
use web_time::Instant;

use crate::cache::{CacheRecord, CacheValue, NormalizedCache};
use crate::json_value::ShalomCacheValue;

#[derive(Debug)]
pub struct SubscriptionTracker {
    counts: HashMap<String, usize>,
    /// Keys whose last subscriber just dropped off, kept "fake"-subscribed
    /// until the recorded instant so GC doesn't evict them immediately.
    grace: HashMap<String, Instant>,
    retention_grace: Duration,
}

impl SubscriptionTracker {
    pub fn new(retention_grace: Duration) -> Self {
        Self {
            counts: HashMap::new(),
            grace: HashMap::new(),
            retention_grace,
        }
    }

    pub fn subscribe<I: IntoIterator<Item = String>>(&mut self, keys: I) {
        for key in keys {
            // A real subscriber showed up again — cancel any pending grace eviction.
            self.grace.remove(&key);
            *self.counts.entry(key).or_insert(0) += 1;
        }
    }

    pub fn unsubscribe<I: IntoIterator<Item = String>>(&mut self, keys: I) {
        for key in keys {
            if let Some(count) = self.counts.get_mut(&key) {
                if *count > 1 {
                    *count -= 1;
                } else {
                    self.counts.remove(&key);
                    if !self.retention_grace.is_zero() {
                        self.grace
                            .insert(key, Instant::now() + self.retention_grace);
                    }
                }
            }
        }
    }

    pub fn active_keys(&mut self) -> HashSet<String> {
        let now = Instant::now();
        self.grace.retain(|_, expiry| *expiry > now);
        self.counts
            .keys()
            .cloned()
            .chain(self.grace.keys().cloned())
            .collect()
    }

    pub fn counts(&self) -> &HashMap<String, usize> {
        &self.counts
    }

    pub fn clear(&mut self) {
        self.counts.clear();
        self.grace.clear();
    }
}

pub fn collect_garbage<S: ShalomCacheValue>(
    cache: &mut NormalizedCache<S>,
    active_keys: &HashSet<String>,
) -> Vec<String> {
    let mut keep = HashSet::new();
    for root in ["ROOT_QUERY", "ROOT_MUTATION", "ROOT_SUBSCRIPTION"] {
        prune_stale_root_fields(cache, root, active_keys);
        if cache.get(root).is_some() {
            keep.insert(root.to_string());
        }
    }

    // Retain directly watched records and the legacy `record_field` form.
    // Deriving candidate record keys from each watched key avoids comparing
    // every cache entry with every active key (O(cache * active)).
    for active_key in active_keys {
        if cache.get(active_key).is_some() {
            keep.insert(active_key.clone());
        }
        for (separator, _) in active_key.match_indices('_') {
            let candidate = &active_key[..separator];
            if cache.get(candidate).is_some() {
                keep.insert(candidate.to_string());
            }
        }
    }

    let mut queue = VecDeque::from_iter(keep.iter().cloned());
    while let Some(key) = queue.pop_front() {
        let record = match cache.get(&key) {
            Some(record) => record,
            None => continue,
        };
        let refs = collect_record_refs(record);
        for reference in refs {
            if keep.insert(reference.clone()) {
                queue.push_back(reference);
            }
        }
    }

    let mut evicted = Vec::new();
    let keys: Vec<String> = cache.keys().cloned().collect();
    for key in keys {
        if keep.contains(&key) {
            continue;
        }
        if cache.remove(&key).is_some() {
            evicted.push(key);
        }
    }
    cache.prune_ref_index();

    evicted
}

/// Root records (`ROOT_QUERY`/`ROOT_MUTATION`/`ROOT_SUBSCRIPTION`) are always
/// kept as containers, so without this, every field ever written under them
/// (and anything reachable from those fields) would survive GC forever, even
/// after the operation that wrote it is no longer subscribed to. Drop fields
/// that no active subscription still references before computing
/// reachability, so unsubscribed root fields (and entities only reachable
/// through them) become eligible for eviction.
fn prune_stale_root_fields<S: ShalomCacheValue>(
    cache: &mut NormalizedCache<S>,
    root: &str,
    active_keys: &HashSet<String>,
) {
    if let Some(record) = cache.get_mut(root) {
        record.retain(|field_key, _| {
            field_key == "__typename" || active_keys.contains(&format!("{root}.{field_key}"))
        });
    }
}

fn collect_record_refs<S>(record: &CacheRecord<S>) -> HashSet<String> {
    let mut refs = HashSet::new();
    for value in record.values() {
        collect_value_refs(value, &mut refs);
    }
    refs
}

fn collect_value_refs<S>(value: &CacheValue<S>, refs: &mut HashSet<String>) {
    match value {
        CacheValue::Ref(key) => {
            refs.insert(key.clone());
        }
        CacheValue::List(items) => {
            for item in items {
                collect_value_refs(item, refs);
            }
        }
        CacheValue::Object(obj) => {
            for value in obj.values() {
                collect_value_refs(value, refs);
            }
        }
        CacheValue::Scalar(_) => {}
    }
}
