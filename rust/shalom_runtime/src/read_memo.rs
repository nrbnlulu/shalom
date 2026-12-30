//! Reuse of unchanged list entities between successive reads of one watcher.

use std::collections::{HashMap, HashSet};
use std::marker::PhantomData;
use std::rc::Rc;

use serde_json::{Map, Value};

use crate::json_value::{JsonOutput, SerdeOutput, ShalomCacheValue};
use crate::selection::SelectionPlan;

/// A host representation that can hand out a projected value again.
pub trait KeepOutput<S: ShalomCacheValue>: JsonOutput<S> {
    type Kept;

    /// Returns the value to use now and, if the host can reuse it, what to
    /// hold on to until a later read. The value must not be mutated afterwards.
    fn keep(&self, value: Self::Value) -> anyhow::Result<(Self::Value, Option<Self::Kept>)>;
    fn restore(&self, kept: &Self::Kept) -> anyhow::Result<Self::Value>;
}

impl KeepOutput<serde_json::Value> for SerdeOutput {
    type Kept = serde_json::Value;

    fn keep(
        &self,
        value: serde_json::Value,
    ) -> anyhow::Result<(serde_json::Value, Option<serde_json::Value>)> {
        Ok((value.clone(), Some(value)))
    }

    fn restore(&self, kept: &serde_json::Value) -> anyhow::Result<serde_json::Value> {
        Ok(kept.clone())
    }
}

/// A concrete entity read through one selection. Its output and dependencies
/// do not depend on where in the result it appears.
pub(crate) type ItemKey = (usize, String);

/// What one item's output was built from.
#[derive(Default)]
pub(crate) struct ItemSources {
    /// Every record consulted, with its stamp at the time.
    pub records: Vec<(String, u64)>,
    pub refs: HashSet<String>,
    /// List items read while building this one.
    pub children: Vec<ItemKey>,
}

struct Entry<K> {
    // Keeps the address in the entry's key unique.
    _plan: Rc<SelectionPlan>,
    value: K,
    sources: Rc<ItemSources>,
}

/// The list items of one watcher's previous result, meant to be kept for as
/// long as the watcher. Items are forgotten when the variables change.
pub struct ReadMemo<K> {
    /// What the items were read with; field arguments can depend on it.
    variables: Option<Map<String, Value>>,
    previous: HashMap<ItemKey, Entry<K>>,
    current: HashMap<ItemKey, Entry<K>>,
}

/// Reverse dependencies for a complete watched root list. A structural
/// change or a new set of row dependencies requires a fresh full read.
pub struct ListIndex {
    pub(crate) field: String,
    pub(crate) cache_key: String,
    pub(crate) selection: shalom_core::operation::types::FieldSelection,
    pub(crate) generation: u64,
    pub(crate) variables: Option<Map<String, Value>>,
    /// `variables` with the operation's defaults, as its rows are read with.
    pub(crate) resolved_variables: Option<Map<String, Value>>,
    pub(crate) rows: HashMap<String, Vec<usize>>,
    pub(crate) sources: Vec<Rc<ItemSources>>,
}

impl<K> Default for ReadMemo<K> {
    fn default() -> Self {
        Self {
            variables: None,
            previous: HashMap::new(),
            current: HashMap::new(),
        }
    }
}

impl<K> ReadMemo<K> {
    pub(crate) fn sources(&self, key: &ItemKey) -> Option<Rc<ItemSources>> {
        self.current.get(key).map(|entry| Rc::clone(&entry.sources))
    }
    pub(crate) fn bind_variables(&mut self, variables: Option<&Map<String, Value>>) {
        if self.variables.as_ref() != variables {
            self.current.clear();
            self.variables = variables.cloned();
        }
    }

    fn retain_item(&mut self, key: &ItemKey) {
        if let Some(entry) = self.previous.remove(key) {
            let sources = Rc::clone(&entry.sources);
            self.current.insert(key.clone(), entry);
            for child in &sources.children {
                self.retain_item(child);
            }
        }
    }
}

/// Object-safe view of a memo and its host, so the reader stays independent
/// of how values are kept.
pub(crate) trait Items<V> {
    fn reuse(
        &mut self,
        key: &ItemKey,
        stamp: &dyn Fn(&str) -> Option<u64>,
    ) -> anyhow::Result<Option<(V, Rc<ItemSources>)>>;

    fn store(
        &mut self,
        key: ItemKey,
        plan: Rc<SelectionPlan>,
        value: V,
        sources: Rc<ItemSources>,
    ) -> anyhow::Result<V>;
}

pub(crate) struct Memoized<'m, 'o, S, K, O> {
    memo: &'m mut ReadMemo<K>,
    output: &'o O,
    scalar: PhantomData<S>,
}

impl<'m, 'o, S, K, O> Memoized<'m, 'o, S, K, O> {
    /// Starts a read. Items it does not visit are forgotten by the next one.
    pub(crate) fn new(memo: &'m mut ReadMemo<K>, output: &'o O) -> Self {
        memo.previous = std::mem::take(&mut memo.current);
        Self {
            memo,
            output,
            scalar: PhantomData,
        }
    }
}

impl<S, K, O> Drop for Memoized<'_, '_, S, K, O> {
    fn drop(&mut self) {
        self.memo.previous.clear();
    }
}

impl<S, O> Items<O::Value> for Memoized<'_, '_, S, O::Kept, O>
where
    S: ShalomCacheValue,
    O: KeepOutput<S>,
{
    fn reuse(
        &mut self,
        key: &ItemKey,
        stamp: &dyn Fn(&str) -> Option<u64>,
    ) -> anyhow::Result<Option<(O::Value, Rc<ItemSources>)>> {
        let Some(entry) = self
            .memo
            .current
            .get(key)
            .or_else(|| self.memo.previous.get(key))
        else {
            return Ok(None);
        };
        if entry
            .sources
            .records
            .iter()
            .any(|(record, then)| stamp(record) != Some(*then))
        {
            return Ok(None);
        }
        let value = self.output.restore(&entry.value)?;
        let sources = Rc::clone(&entry.sources);
        self.memo.retain_item(key);
        Ok(Some((value, sources)))
    }

    fn store(
        &mut self,
        key: ItemKey,
        plan: Rc<SelectionPlan>,
        value: O::Value,
        sources: Rc<ItemSources>,
    ) -> anyhow::Result<O::Value> {
        let (value, kept) = self.output.keep(value)?;
        if let Some(kept) = kept {
            self.memo.current.insert(
                key,
                Entry {
                    _plan: plan,
                    value: kept,
                    sources,
                },
            );
        }
        Ok(value)
    }
}
