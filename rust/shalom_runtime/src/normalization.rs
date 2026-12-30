use std::collections::{HashMap, HashSet};

use serde_json::{Map, Value, json};

use shalom_core::{
    context::SharedShalomGlobalContext,
    operation::{
        context::{ExecutableContext, SharedOpCtx},
        fragments::SharedFragmentContext,
        types::{FieldSelection, SelectionKind},
    },
};

use crate::cache::{CacheKey, CacheLocator, CacheRecord, CacheValue, NormalizedCache};
use crate::json_value::{JsonInput, ShalomCacheValue};
use crate::selection::{
    SelectionPlans, argument_json, resolve_multitype_selections, resolve_object_selections,
    selection_cache_key,
};

#[derive(Debug, Default)]
pub struct NormalizationResult {
    pub data: Value,
    pub changed: HashSet<CacheKey>,
    pub used_refs: HashSet<CacheKey>,
    /// Populated only when the normalizer was created with `new_with_snapshot`.
    /// Maps each top-level cache key written during this normalization to its
    /// value *before* the write (None = key was absent).
    pub snapshot: HashMap<CacheKey, Option<CacheRecord>>,
}

pub struct Normalizer<'a, S: ShalomCacheValue = Value> {
    global_ctx: SharedShalomGlobalContext,
    cache: &'a mut NormalizedCache<S>,
    variables: Option<&'a Map<String, Value>>,
    changed: HashSet<CacheKey>,
    used_refs: HashSet<CacheKey>,
    capture_snapshot: bool,
    snapshot: HashMap<CacheKey, Option<CacheRecord<S>>>,
    /// Stamps of the snapshotted records, to restore on the unchanged ones.
    stamps: HashMap<CacheKey, u64>,
    pending_refs: Vec<(CacheKey, CacheLocator)>,
    output_scalar: Option<fn(&S) -> Value>,
    root_window: Option<std::ops::Range<usize>>,
}

impl<'a> Normalizer<'a, Value> {
    pub fn new(
        global_ctx: SharedShalomGlobalContext,
        cache: &'a mut NormalizedCache,
        variables: Option<&'a Map<String, Value>>,
    ) -> Self {
        Self::with_input(global_ctx, cache, variables, false, Some(Value::clone))
    }

    /// Same as `new` but snapshots the previous value of every top-level cache
    /// key before overwriting it. The snapshot is returned in `NormalizationResult`.
    pub fn new_with_snapshot(
        global_ctx: SharedShalomGlobalContext,
        cache: &'a mut NormalizedCache,
        variables: Option<&'a Map<String, Value>>,
    ) -> Self {
        Self {
            capture_snapshot: true,
            snapshot: HashMap::new(),
            stamps: HashMap::new(),
            ..Self::new(global_ctx, cache, variables)
        }
    }
}

impl<'a, S: ShalomCacheValue> Normalizer<'a, S> {
    fn with_input(
        global_ctx: SharedShalomGlobalContext,
        cache: &'a mut NormalizedCache<S>,
        variables: Option<&'a Map<String, Value>>,
        capture_snapshot: bool,
        output_scalar: Option<fn(&S) -> Value>,
    ) -> Self {
        Self {
            global_ctx,
            cache,
            variables,
            changed: HashSet::new(),
            used_refs: HashSet::new(),
            capture_snapshot,
            snapshot: HashMap::new(),
            stamps: HashMap::new(),
            pending_refs: Vec::new(),
            output_scalar,
            root_window: None,
        }
    }

    /// Normalize an external response without constructing a response tree.
    /// External access can fail at any depth, so restore touched records and
    /// publish new reference locators only after the entire write succeeds.
    pub fn write_input<I: JsonInput<Scalar = S>>(
        global_ctx: SharedShalomGlobalContext,
        cache: &mut NormalizedCache<S>,
        variables: Option<&Map<String, Value>>,
        root: &str,
        selections: Vec<FieldSelection>,
        input: I,
        plans: &SelectionPlans,
    ) -> anyhow::Result<HashSet<CacheKey>> {
        // Only selected fields participate in a root write. Keep the others
        // out of its rollback snapshot (they can contain large, unrelated lists).
        let untouched = if matches!(root, "ROOT_QUERY" | "ROOT_MUTATION" | "ROOT_SUBSCRIPTION") {
            cache.remove(root).map(|mut record| {
                let mut selected = CacheRecord::new();
                for selection in &selections {
                    let key = selection_cache_key(selection, variables);
                    if let Some(value) = record.remove(&key) {
                        selected.insert(key, value);
                    }
                }
                cache.insert(root.to_owned(), selected);
                record
            })
        } else {
            None
        };
        let mut normalizer = Normalizer::with_input(global_ctx, cache, variables, true, None);
        let result = match normalizer.normalize_root(plans, root, selections, input) {
            Ok(_) => {
                normalizer.commit_refs();
                Ok(normalizer.changed)
            }
            Err(error) => {
                normalizer.restore_snapshot();
                Err(error)
            }
        };
        if let Some(mut untouched) = untouched {
            untouched.extend(cache.remove(root).unwrap_or_default());
            cache.insert(root.to_owned(), untouched);
        }
        result
    }

    fn restore_snapshot(self) {
        for (key, previous) in self.snapshot {
            if let Some(record) = previous {
                let stamp = self.stamps.get(&key).copied();
                self.cache.restore(key, record, stamp);
            } else {
                self.cache.remove(&key);
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) fn upsert_list_item<I: JsonInput<Scalar = S>>(
        ctx: SharedShalomGlobalContext,
        cache: &mut NormalizedCache<S>,
        variables: Option<&Map<String, Value>>,
        parent: &str,
        key: String,
        kind: &SelectionKind,
        input: I,
        plans: &SelectionPlans,
    ) -> anyhow::Result<Option<HashSet<CacheKey>>> {
        let SelectionKind::Object(object) = kind else {
            anyhow::bail!("expected a list of concrete objects");
        };
        let list = match cache.get(parent).and_then(|r| r.get(&key)) {
            Some(CacheValue::List(list)) => list,
            None => return Ok(None),
            Some(CacheValue::Scalar(s)) if s.is_null() => return Ok(None),
            _ => anyhow::bail!("expected a cached list at {parent}.{key}"),
        };
        anyhow::ensure!(input.is_object(), "expected an object for list upsert");
        let typename = &object.common.schema_typename;
        if let Some(value) = input.field("__typename")? {
            anyhow::ensure!(
                value.string()?.as_ref() == Some(typename),
                "expected {typename}"
            );
        }
        let id = input
            .field("id")?
            .map(I::id)
            .transpose()?
            .flatten()
            .ok_or_else(|| anyhow::anyhow!("list upsert requires an id"))?;
        let entity = format!("{typename}:{id}");
        let new_entity = cache.get(&entity).is_none();
        let position = list.iter().position(|v| v.as_ref_key() == Some(&entity));
        let index = position.unwrap_or(list.len());
        let locator = CacheLocator::root(parent.to_owned()).child_field(key.clone());
        let dependency = locator.to_path_key();
        let mut normalizer = Normalizer::with_input(ctx, cache, variables, true, None);
        let result = normalizer.normalize_object_field(
            plans,
            &FieldSelection::new(selection_common_for_list_item(), kind.clone(), Vec::new()),
            input,
            None,
            parent,
            &format!("{key}[{index}]"),
            locator.child_index(index),
        );
        if let Err(error) = result {
            normalizer.restore_snapshot();
            return Err(error);
        }
        // A nested selection can point back to the target. It must not
        // replace the very list whose ordering this delta promises to keep.
        if let Some(Some(before)) = normalizer.snapshot.get(parent)
            && before.get(&key) != normalizer.cache.get(parent).and_then(|r| r.get(&key))
        {
            normalizer.restore_snapshot();
            anyhow::bail!("item also changes the target list {dependency}");
        }
        if position.is_none() {
            let Some(CacheValue::List(list)) = normalizer
                .cache
                .get_mut(parent)
                .and_then(|r| r.get_mut(&key))
            else {
                normalizer.restore_snapshot();
                anyhow::bail!("item replaced the target list {dependency}");
            };
            list.push(CacheValue::Ref(entity.clone()));
            normalizer.changed.insert(dependency);
        }
        if new_entity {
            normalizer.changed.insert(entity);
        }
        normalizer.commit_refs();
        normalizer
            .cache
            .include_entity_dependencies(&mut normalizer.changed);
        Ok(Some(normalizer.changed))
    }

    /// Normalize one edge of a `@connection` field and place it in the stored
    /// list. An edge whose node is already listed is updated where it is.
    /// `None` means the connection is not loaded.
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn insert_connection_edge<I: JsonInput<Scalar = S>>(
        ctx: SharedShalomGlobalContext,
        cache: &mut NormalizedCache<S>,
        variables: Option<&Map<String, Value>>,
        root: &str,
        key: String,
        edge_kind: &SelectionKind,
        input: I,
        at_end: bool,
        plans: &SelectionPlans,
    ) -> anyhow::Result<Option<HashSet<CacheKey>>> {
        use crate::connection::{EDGES, edge_node, edges_mut, is_inside, keep_unselected};

        let loaded = |cache: &mut NormalizedCache<S>| {
            cache
                .get_mut(root)
                .and_then(|record| record.get_mut(&key))
                .is_some_and(|connection| edges_mut(connection).is_some())
        };
        if !loaded(cache) {
            return Ok(None);
        }
        anyhow::ensure!(
            input.is_object(),
            "expected an object for a connection edge"
        );
        // A missing required field would make the whole list unreadable.
        ensure_complete(&ctx, edge_kind, input, "edge")?;
        let locator = CacheLocator::root(root.to_owned()).child_field(key.clone());
        let dependency = locator.to_path_key();
        let mut normalizer = Normalizer::with_input(ctx, cache, variables, true, None);
        // Only entity records are written here. The position is a placeholder.
        let edge = normalizer.normalize_object_field(
            plans,
            &FieldSelection::new(
                selection_common_for_list_item(),
                edge_kind.clone(),
                Vec::new(),
            ),
            input,
            None,
            root,
            &format!("{key}.{EDGES}[0]"),
            locator.child_field(EDGES.to_owned()).child_index(0),
        );
        let edge = match edge {
            Ok(edge) if edge_node(&edge.cache_value).is_some() => edge.cache_value,
            Ok(_) => {
                normalizer.restore_snapshot();
                anyhow::bail!("a connection edge requires a node with an id");
            }
            Err(error) => {
                normalizer.restore_snapshot();
                return Err(error);
            }
        };
        normalizer
            .changed
            .retain(|changed| !is_inside(changed, &dependency));
        normalizer
            .pending_refs
            .retain(|(pending, _)| !is_inside(pending, &dependency));
        let node = edge_node(&edge).expect("checked above").to_owned();
        if matches!(normalizer.snapshot.get(&node), Some(None)) {
            normalizer.changed.insert(node.clone());
        }
        let edges = normalizer
            .cache
            .get_mut(root)
            .and_then(|record| record.get_mut(&key))
            .and_then(edges_mut)
            .expect("the connection was checked above");
        let position = edges
            .iter()
            .position(|stored| edge_node(stored) == Some(&node));
        let moved = match position {
            Some(position) => {
                let mut edge = edge;
                keep_unselected(&mut edge, &edges[position]);
                let differs = edges[position] != edge;
                edges[position] = edge;
                differs
            }
            None if at_end => {
                edges.push(edge);
                true
            }
            None => {
                edges.insert(0, edge);
                true
            }
        };
        if moved {
            normalizer.changed.insert(dependency);
        }
        normalizer.commit_refs();
        normalizer
            .cache
            .include_entity_dependencies(&mut normalizer.changed);
        Ok(Some(normalizer.changed))
    }

    /// Only for an unpublished staging cache: the caller discards the whole
    /// stage on error. Keep absolute list indices for locators across slices.
    pub fn write_window<I: JsonInput<Scalar = S>>(
        global_ctx: SharedShalomGlobalContext,
        cache: &mut NormalizedCache<S>,
        variables: Option<&Map<String, Value>>,
        op: &SharedOpCtx,
        input: I,
        range: std::ops::Range<usize>,
        plans: &SelectionPlans,
    ) -> anyhow::Result<HashSet<String>> {
        let selections = resolve_object_selections(op.get_root(), &global_ctx);
        anyhow::ensure!(
            selections.len() == 1
                && matches!(&selections[0].kind, SelectionKind::List(list)
            if matches!(list.of_kind, SelectionKind::Object(_) | SelectionKind::Interface(_) | SelectionKind::Union(_))),
            "Operation is not eligible for sliced normalization"
        );
        let selection = &selections[0];
        let field = selection.self_selection_name();
        let length = match input.field(field)? {
            Some(list) if !list.is_null() => list
                .list_len()?
                .ok_or_else(|| anyhow::anyhow!("expected list for field {field}"))?,
            _ => 0,
        };
        anyhow::ensure!(
            range.start <= range.end && range.end <= length,
            "Invalid list window"
        );
        if range.start != 0 {
            let key = selection_cache_key(selection, variables);
            let existing = cache
                .get(operation_root(op))
                .and_then(|record| record.get(&key));
            anyhow::ensure!(
                matches!(existing, Some(CacheValue::List(items)) if range.start <= items.len()),
                "List windows must be contiguous"
            );
        }
        let mut normalizer = Normalizer::with_input(global_ctx, cache, variables, false, None);
        normalizer.root_window = Some(range);
        normalizer.normalize_root(plans, operation_root(op), selections, input)?;
        normalizer.commit_refs();
        Ok(normalizer.changed)
    }

    fn commit_refs(&mut self) {
        for (key, locator) in self.pending_refs.drain(..) {
            self.cache.record_ref(key, locator);
        }
        // Readers reuse what they built from records that did not change.
        for (key, stamp) in &self.stamps {
            if let Some(Some(previous)) = self.snapshot.get(key) {
                self.cache.keep_stamp(key, previous, *stamp);
            }
        }
    }

    fn scalar_output(&self, scalar: &S) -> Value {
        self.output_scalar
            .map_or(Value::Null, |output| output(scalar))
    }

    /// Snapshot a top-level cache key the first time it is about to be written.
    fn snapshot_key(&mut self, key: &str) {
        if self.capture_snapshot && !self.snapshot.contains_key(key) {
            if let Some(stamp) = self.cache.stamp(key) {
                self.stamps.insert(key.to_string(), stamp);
            }
            self.snapshot
                .insert(key.to_string(), self.cache.get(key).cloned());
        }
    }

    fn validate_selections(
        &self,
        selections: &[FieldSelection],
        raw_obj: &Map<String, Value>,
    ) -> anyhow::Result<()> {
        for selection in selections {
            let field_name = selection.self_selection_name();
            let raw_value = raw_obj.get(field_name).unwrap_or(&Value::Null);
            self.validate_field(selection, raw_value)?;
        }
        Ok(())
    }

    fn validate_field(&self, selection: &FieldSelection, raw_value: &Value) -> anyhow::Result<()> {
        match &selection.kind {
            SelectionKind::Scalar(_) | SelectionKind::Enum(_) => Ok(()),
            SelectionKind::List(list_sel) => {
                if raw_value.is_null() {
                    return Ok(());
                }
                let raw_list = raw_value.as_array().ok_or_else(|| {
                    anyhow::anyhow!(
                        "expected list for field {}",
                        selection.self_selection_name()
                    )
                })?;
                self.validate_list(list_sel, raw_list)
            }
            SelectionKind::Object(_) | SelectionKind::Union(_) | SelectionKind::Interface(_) => {
                if raw_value.is_null() {
                    return Ok(());
                }
                let raw_obj = raw_value.as_object().ok_or_else(|| {
                    anyhow::anyhow!(
                        "expected object for field {}",
                        selection.self_selection_name()
                    )
                })?;
                let selections = self.object_selections(&selection.kind, raw_obj)?;
                self.validate_selections(&selections, raw_obj)
            }
        }
    }

    fn validate_list(
        &self,
        list_sel: &shalom_core::operation::types::ListSelection,
        raw_list: &[Value],
    ) -> anyhow::Result<()> {
        for (idx, raw_item) in raw_list.iter().enumerate() {
            match &list_sel.of_kind {
                SelectionKind::Scalar(_) | SelectionKind::Enum(_) => {}
                SelectionKind::Object(_)
                | SelectionKind::Union(_)
                | SelectionKind::Interface(_) => {
                    if raw_item.is_null() {
                        continue;
                    }
                    let raw_obj = raw_item
                        .as_object()
                        .ok_or_else(|| anyhow::anyhow!("expected object for list item at {idx}"))?;
                    let selections = self.object_selections(&list_sel.of_kind, raw_obj)?;
                    self.validate_selections(&selections, raw_obj)?;
                }
                SelectionKind::List(inner_list) => {
                    if raw_item.is_null() {
                        continue;
                    }
                    let inner_raw = raw_item
                        .as_array()
                        .ok_or_else(|| anyhow::anyhow!("expected nested list for item at {idx}"))?;
                    self.validate_list(inner_list, inner_raw)?;
                }
            }
        }
        Ok(())
    }

    fn object_selections(
        &self,
        kind: &SelectionKind,
        raw_obj: &Map<String, Value>,
    ) -> anyhow::Result<Vec<FieldSelection>> {
        match kind {
            SelectionKind::Object(obj) => {
                Ok(resolve_object_selections(&obj.common, &self.global_ctx))
            }
            SelectionKind::Union(union) => {
                let typename = raw_obj
                    .get("__typename")
                    .and_then(Value::as_str)
                    .ok_or_else(|| anyhow::anyhow!("union selection missing __typename"))?;
                Ok(resolve_multitype_selections(
                    &union.common.common,
                    typename,
                    &self.global_ctx,
                ))
            }
            SelectionKind::Interface(interface) => {
                let typename = raw_obj
                    .get("__typename")
                    .and_then(Value::as_str)
                    .ok_or_else(|| anyhow::anyhow!("interface selection missing __typename"))?;
                Ok(resolve_multitype_selections(
                    &interface.common.common,
                    typename,
                    &self.global_ctx,
                ))
            }
            SelectionKind::Scalar(_) | SelectionKind::Enum(_) | SelectionKind::List(_) => {
                unreachable!("object_selections requires an object-like selection")
            }
        }
    }
}

impl Normalizer<'_, Value> {
    pub fn normalize_operation(
        mut self,
        op_ctx: &SharedOpCtx,
        data: Value,
    ) -> anyhow::Result<NormalizationResult> {
        let raw_obj = data
            .as_object()
            .ok_or_else(|| anyhow::anyhow!("operation data is not an object"))?;

        let selections = resolve_object_selections(op_ctx.get_root(), &self.global_ctx);
        self.validate_selections(&selections, raw_obj)?;

        let output = self.normalize_root(
            &SelectionPlans::default(),
            operation_root(op_ctx),
            selections,
            &data,
        )?;
        Ok(self.finish(output))
    }

    /// Normalize [data] into the cache at [entity_key] using [fragment]'s
    /// selection set. Equivalent to `normalize_operation` but rooted at a
    /// specific entity instead of ROOT_QUERY / ROOT_MUTATION.
    pub fn normalize_fragment(
        mut self,
        fragment: &SharedFragmentContext,
        entity_key: &str,
        data: Value,
    ) -> anyhow::Result<NormalizationResult> {
        let raw_obj = data
            .as_object()
            .ok_or_else(|| anyhow::anyhow!("fragment data is not an object"))?;

        let selections = resolve_object_selections(fragment.get_root(), &self.global_ctx);
        self.validate_selections(&selections, raw_obj)?;

        let output =
            self.normalize_root(&SelectionPlans::default(), entity_key, selections, &data)?;
        Ok(self.finish(output))
    }

    fn finish(mut self, data: Value) -> NormalizationResult {
        self.commit_refs();
        NormalizationResult {
            data,
            changed: self.changed,
            used_refs: self.used_refs,
            snapshot: self.snapshot,
        }
    }
}

impl<S: ShalomCacheValue> Normalizer<'_, S> {
    fn normalize_root<I: JsonInput<Scalar = S>>(
        &mut self,
        plans: &SelectionPlans,
        entity_key: &str,
        selections: Vec<FieldSelection>,
        data: I,
    ) -> anyhow::Result<Value> {
        anyhow::ensure!(data.is_object(), "response data is not an object");
        self.snapshot_key(entity_key);
        let mut next_root = self.cache.remove(entity_key).unwrap_or_default();
        let mut output = Map::new();
        let root_locator = CacheLocator::root(entity_key.to_string());

        for selection in selections {
            let response_name = selection.self_selection_name().clone();
            let field_name = selection.schema_field_name();
            let raw_value = data.field(&response_name)?;
            let field_cache_key = selection_cache_key(&selection, self.variables);
            let field_segment = field_cache_key.clone();
            let field_ref_key = format!("{entity_key}.{field_segment}");
            let cached_value = next_root.remove(&field_cache_key);
            let field_locator = root_locator.child_field(field_cache_key.clone());
            if self.output_scalar.is_some() && field_name != "__typename" {
                self.used_refs.insert(field_ref_key.clone());
            }

            let normalized = if selection.connection {
                self.normalize_connection(
                    plans,
                    &selection,
                    raw_value,
                    cached_value,
                    &mut next_root,
                    entity_key,
                    &field_ref_key,
                    &field_cache_key,
                    &field_locator,
                )?
            } else {
                self.normalize_field(
                    plans,
                    &selection,
                    raw_value,
                    cached_value,
                    &mut next_root,
                    entity_key,
                    &field_segment,
                    &field_ref_key,
                    &field_cache_key,
                    &field_locator,
                )?
            };

            if self.output_scalar.is_some() {
                output.insert(response_name, normalized);
            }
        }

        self.cache.insert(entity_key.to_string(), next_root);

        Ok(Value::Object(output))
    }

    /// Normalize one page of a `@connection` field and merge it into the
    /// stored list (see [`crate::connection::merge_page`]).
    #[allow(clippy::too_many_arguments)]
    fn normalize_connection<I: JsonInput<Scalar = S>>(
        &mut self,
        plans: &SelectionPlans,
        selection: &FieldSelection,
        raw_value: Option<I>,
        cached_value: Option<CacheValue<S>>,
        parent_record: &mut CacheRecord<S>,
        parent_ref_key: &str,
        field_ref_key: &str,
        field_cache_key: &str,
        field_locator: &CacheLocator,
    ) -> anyhow::Result<Value> {
        let pending = self.pending_refs.len();
        let mut page = CacheRecord::new();
        let output = self.normalize_field(
            plans,
            selection,
            raw_value,
            None,
            &mut page,
            parent_ref_key,
            field_cache_key,
            field_ref_key,
            field_cache_key,
            field_locator,
        )?;
        // A position in the page is not a position in the merged list, so
        // the connection is compared as a whole. Nothing inside it can be a
        // fragment anchor: its nodes are entities, located by their own key.
        let inside = |key: &str| crate::connection::is_inside(key, field_ref_key);
        self.changed.retain(|key| !inside(key));
        let page_refs = self.pending_refs.split_off(pending);
        self.pending_refs
            .extend(page_refs.into_iter().filter(|(key, _)| !inside(key)));
        let after = argument_json(selection, "after", self.variables);
        let mut page = page
            .remove(field_cache_key)
            .expect("the normalized field was written");
        if let CacheValue::Object(page) = &mut page {
            crate::connection::dedup_edges(page);
        }
        let (merged, changed) = match (cached_value, page) {
            (Some(CacheValue::Object(stored)), CacheValue::Object(page)) => {
                let merged = crate::connection::merge_page(stored, page, &after);
                (CacheValue::Object(merged.connection), merged.changed)
            }
            // A later page can neither start a list nor replace a loaded one.
            (stored, _) if !after.is_null() => {
                if let Some(stored) = stored {
                    parent_record.insert(field_cache_key.to_string(), stored);
                }
                return Ok(output);
            }
            (stored, page) => {
                let changed = stored.as_ref() != Some(&page);
                (page, changed)
            }
        };
        if changed {
            self.changed.insert(field_ref_key.to_string());
        }
        parent_record.insert(field_cache_key.to_string(), merged);
        Ok(output)
    }

    #[allow(clippy::too_many_arguments)]
    fn normalize_field<I: JsonInput<Scalar = S>>(
        &mut self,
        plans: &SelectionPlans,
        selection: &FieldSelection,
        raw_value: Option<I>,
        cached_value: Option<CacheValue<S>>,
        parent_record: &mut CacheRecord<S>,
        parent_ref_key: &str,
        field_segment: &str,
        field_ref_key: &str,
        field_cache_key: &str,
        field_locator: &CacheLocator,
    ) -> anyhow::Result<Value> {
        let has_field = raw_value.is_some();
        let raw_value = raw_value.filter(|value| !value.is_null());
        match &selection.kind {
            SelectionKind::Scalar(_) | SelectionKind::Enum(_) => {
                let scalar = match raw_value {
                    Some(value) => value.scalar()?,
                    None => S::from_json(Value::Null),
                };
                let changed = match cached_value {
                    Some(CacheValue::Scalar(prev)) => prev != scalar,
                    Some(_) => true,
                    None => has_field,
                };
                if changed && selection.schema_field_name() != "__typename" {
                    self.changed.insert(field_ref_key.to_string());
                }
                let output = self.scalar_output(&scalar);
                parent_record.insert(field_cache_key.to_string(), CacheValue::Scalar(scalar));
                Ok(output)
            }
            SelectionKind::List(list_sel) => {
                let Some(raw_value) = raw_value else {
                    let changed = match cached_value {
                        Some(CacheValue::Scalar(v)) => !v.is_null(),
                        Some(_) => true,
                        None => has_field,
                    };
                    if changed {
                        self.changed.insert(field_ref_key.to_string());
                    }
                    parent_record.insert(
                        field_cache_key.to_string(),
                        CacheValue::Scalar(S::from_json(Value::Null)),
                    );
                    return Ok(Value::Null);
                };

                {
                    let length = raw_value.list_len()?.ok_or_else(|| {
                        anyhow::anyhow!(
                            "expected list for field {}",
                            selection.self_selection_name()
                        )
                    })?;
                    let cached_list = match cached_value {
                        Some(CacheValue::List(items)) => Some(items),
                        _ => None,
                    };
                    let normalized = self.normalize_list(
                        plans,
                        list_sel,
                        raw_value,
                        length,
                        cached_list,
                        parent_ref_key,
                        field_segment,
                        field_ref_key,
                        field_locator,
                    )?;
                    parent_record.insert(
                        field_cache_key.to_string(),
                        CacheValue::List(normalized.cache),
                    );
                    Ok(Value::Array(normalized.output))
                }
            }
            SelectionKind::Object(_) | SelectionKind::Union(_) | SelectionKind::Interface(_) => {
                let Some(raw_obj) = raw_value else {
                    let changed = match cached_value {
                        Some(CacheValue::Scalar(v)) => !v.is_null(),
                        Some(_) => true,
                        None => has_field,
                    };
                    if changed {
                        self.changed.insert(field_ref_key.to_string());
                    }
                    parent_record.insert(
                        field_cache_key.to_string(),
                        CacheValue::Scalar(S::from_json(Value::Null)),
                    );
                    return Ok(Value::Null);
                };
                anyhow::ensure!(
                    raw_obj.is_object(),
                    "expected object for field {}",
                    selection.self_selection_name()
                );

                let had_value = matches!(
                    &cached_value,
                    Some(CacheValue::Ref(_) | CacheValue::Object(_))
                );
                let previous_ref = match &cached_value {
                    Some(CacheValue::Ref(key)) => Some(key.clone()),
                    _ => None,
                };
                let previous_was_object = matches!(&cached_value, Some(CacheValue::Object(_)));
                let prev_typename = cached_value.as_ref().and_then(cached_typename_from_value);

                let ObjectNormalization {
                    output,
                    cache_value,
                    object_ref_key,
                    entity_key,
                    is_union_interface,
                } = self.normalize_object_field(
                    plans,
                    selection,
                    raw_obj,
                    cached_value,
                    parent_ref_key,
                    field_segment,
                    field_locator.clone(),
                )?;

                let ref_changed = match previous_ref {
                    Some(prev) => match &cache_value {
                        CacheValue::Ref(next) => &prev != next,
                        _ => true,
                    },
                    None if previous_was_object => matches!(cache_value, CacheValue::Ref(_)),
                    None => !had_value,
                };

                if has_field && (ref_changed || !had_value) {
                    self.changed.insert(field_ref_key.to_string());
                }

                if is_union_interface {
                    let new_typename = input_string(raw_obj.field("__typename")?)?;
                    if prev_typename != new_typename {
                        self.changed.insert(object_ref_key.clone());
                        if let Some(entity_key) = entity_key.clone() {
                            self.changed.insert(entity_key);
                        }
                    }
                }

                parent_record.insert(field_cache_key.to_string(), cache_value);
                Ok(output)
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn normalize_list<I: JsonInput<Scalar = S>>(
        &mut self,
        plans: &SelectionPlans,
        list_sel: &shalom_core::operation::types::ListSelection,
        raw_list: I,
        length: usize,
        cached_list: Option<Vec<CacheValue<S>>>,
        parent_ref_key: &str,
        field_segment: &str,
        field_ref_key: &str,
        list_locator: &CacheLocator,
    ) -> anyhow::Result<ListNormalization<S>> {
        let mut out = Vec::new();
        let window = self.root_window.take();
        let sliced = window.is_some();
        let range = window.unwrap_or(0..length);
        let mut new_cache_list = Vec::with_capacity(if sliced { range.len() } else { length });
        let mut structural_changed = cached_list.as_ref().map(Vec::len) != Some(length);
        let mut existing = cached_list.unwrap_or_default();
        let mut cached_items = if sliced {
            None
        } else {
            Some(std::mem::take(&mut existing).into_iter())
        };

        for idx in range.clone() {
            let raw_item = raw_list.item(idx)?;
            let item_segment = format!("{}[{}]", field_segment, idx);
            let item_cached = if sliced {
                existing.get(idx).cloned()
            } else {
                cached_items.as_mut().and_then(Iterator::next)
            };
            let previous = if structural_changed {
                None
            } else {
                item_cached.as_ref().map(list_item_identity)
            };
            let item_locator = list_locator.child_index(idx);
            let item_value = match &list_sel.of_kind {
                SelectionKind::Scalar(_) | SelectionKind::Enum(_) => {
                    let scalar = raw_item.scalar()?;
                    let output = self.scalar_output(&scalar);
                    new_cache_list.push(CacheValue::Scalar(scalar));
                    output
                }
                SelectionKind::Object(_)
                | SelectionKind::Union(_)
                | SelectionKind::Interface(_) => {
                    if raw_item.is_null() {
                        new_cache_list.push(CacheValue::Scalar(S::from_json(Value::Null)));
                        Value::Null
                    } else {
                        anyhow::ensure!(
                            raw_item.is_object(),
                            "expected object for list item at {idx}"
                        );
                        let ObjectNormalization {
                            output,
                            cache_value,
                            ..
                        } = self.normalize_object_field(
                            plans,
                            &FieldSelection::new(
                                selection_common_for_list_item(),
                                list_sel.of_kind.clone(),
                                Vec::new(),
                            ),
                            raw_item,
                            item_cached,
                            parent_ref_key,
                            &item_segment,
                            item_locator.clone(),
                        )?;
                        new_cache_list.push(cache_value);
                        output
                    }
                }
                SelectionKind::List(inner_list) => {
                    if raw_item.is_null() {
                        new_cache_list.push(CacheValue::Scalar(S::from_json(Value::Null)));
                        Value::Null
                    } else {
                        let inner_length = raw_item.list_len()?.ok_or_else(|| {
                            anyhow::anyhow!("expected nested list for item at {idx}")
                        })?;
                        let inner_cached = match item_cached {
                            Some(CacheValue::List(items)) => Some(items),
                            _ => None,
                        };
                        let item_ref_key = format!("{}.{}", parent_ref_key, item_segment);
                        if self.output_scalar.is_some() {
                            self.used_refs.insert(item_ref_key.clone());
                        }
                        let normalized = self.normalize_list(
                            plans,
                            inner_list,
                            raw_item,
                            inner_length,
                            inner_cached,
                            parent_ref_key,
                            &item_segment,
                            &item_ref_key,
                            &item_locator,
                        )?;
                        new_cache_list.push(CacheValue::List(normalized.cache));
                        Value::Array(normalized.output)
                    }
                }
            };
            if self.output_scalar.is_some() {
                out.push(item_value);
            }
            if let Some(previous) = previous
                && previous
                    != list_item_identity(new_cache_list.last().expect("list item was inserted"))
            {
                structural_changed = true;
            }
        }

        if sliced {
            let end = range.end.min(existing.len());
            existing.splice(range.start..end, new_cache_list);
            existing.truncate(length);
            new_cache_list = existing;
        }
        if structural_changed {
            self.changed.insert(field_ref_key.to_string());
        }

        Ok(ListNormalization {
            output: out,
            cache: new_cache_list,
        })
    }

    #[allow(clippy::too_many_arguments)]
    fn normalize_object_field<I: JsonInput<Scalar = S>>(
        &mut self,
        plans: &SelectionPlans,
        selection: &FieldSelection,
        raw_obj: I,
        cached_value: Option<CacheValue<S>>,
        parent_ref_key: &str,
        field_segment: &str,
        object_locator: CacheLocator,
    ) -> anyhow::Result<ObjectNormalization<S>> {
        let (typename, is_union_interface) = match &selection.kind {
            SelectionKind::Object(obj) => (obj.common.schema_typename.clone(), false),
            SelectionKind::Union(_) | SelectionKind::Interface(_) => (
                input_string(raw_obj.field("__typename")?)?
                    .ok_or_else(|| anyhow::anyhow!("polymorphic selection missing __typename"))?,
                true,
            ),
            _ => unreachable!("normalize_object_field requires an object-like selection"),
        };
        let plan = plans.object(selection, &typename, &self.global_ctx);

        let id_value = raw_obj.field("id")?.map(I::id).transpose()?.flatten();
        let entity_key = id_value.map(|id| format!("{typename}:{id}"));
        let path_key = format!("{}.{}", parent_ref_key, field_segment);
        let object_ref_key = if is_union_interface || entity_key.is_none() {
            path_key.clone()
        } else {
            entity_key.clone().unwrap_or(path_key.clone())
        };
        if self.output_scalar.is_some() {
            self.used_refs.insert(object_ref_key.clone());
        }

        if is_union_interface || entity_key.is_none() {
            self.pending_refs
                .push((object_ref_key.clone(), object_locator.clone()));
        }

        let cached_record = if let Some(key) = &entity_key {
            self.snapshot_key(key);
            self.cache.remove(key)
        } else {
            match cached_value {
                Some(CacheValue::Object(record)) => Some(record),
                _ => None,
            }
        };

        let mut next_record = cached_record.unwrap_or_default();

        // Entities are shared across independent selections that may reach them through
        // different type contexts (e.g. a plain object field here, a union/interface member
        // elsewhere). Persist __typename unconditionally so a later union/interface read of
        // this same entity can resolve its concrete type from the cache alone, even if this
        // particular selection never asked for __typename itself.
        if entity_key.is_some() {
            next_record.insert(
                "__typename".to_string(),
                CacheValue::Scalar(S::from_json(Value::String(typename))),
            );
        }

        let mut output = Map::new();

        let record_locator = if let Some(entity_key) = &entity_key {
            CacheLocator::root(entity_key.clone())
        } else {
            object_locator.clone()
        };

        for selection in &plan.fields {
            let response_name = selection.self_selection_name().clone();
            let field_name = selection.schema_field_name();
            let raw_value = raw_obj.field(&response_name)?;
            let field_cache_key = selection_cache_key(selection, self.variables);
            let field_segment = field_cache_key.clone();
            let field_ref_key = format!("{}.{}", object_ref_key, field_segment);
            let cached_value = next_record.remove(&field_cache_key);
            let field_locator = record_locator.child_field(field_cache_key.clone());
            if self.output_scalar.is_some() && field_name != "__typename" {
                self.used_refs.insert(field_ref_key.clone());
            }

            let normalized = self.normalize_field(
                plans,
                selection,
                raw_value,
                cached_value,
                &mut next_record,
                &object_ref_key,
                &field_segment,
                &field_ref_key,
                &field_cache_key,
                &field_locator,
            )?;

            if self.output_scalar.is_some() {
                output.insert(response_name, normalized);
            }
        }

        // Inject $FragmentName refs for each directly-used @observe fragment.
        if self.output_scalar.is_some() {
            for frag_name in &plan.observed {
                output.insert(
                    format!("${frag_name}"),
                    json!({
                        "__shalom_observed_ref": {
                            "observable_id": frag_name,
                            "anchor": object_ref_key,
                        }
                    }),
                );
            }
        }

        let cache_value = if let Some(entity_key) = entity_key.clone() {
            // A newly referenced entity was not removed above, so capture its
            // previous value before overwriting it for optimistic rollback.
            self.snapshot_key(&entity_key);
            self.cache.insert(entity_key.clone(), next_record);
            CacheValue::Ref(entity_key)
        } else {
            CacheValue::Object(next_record)
        };

        Ok(ObjectNormalization {
            output: Value::Object(output),
            cache_value,
            object_ref_key,
            entity_key,
            is_union_interface,
        })
    }
}

pub(crate) fn operation_root(op_ctx: &SharedOpCtx) -> &'static str {
    match op_ctx.op_type() {
        shalom_core::operation::types::OperationType::Query => "ROOT_QUERY",
        shalom_core::operation::types::OperationType::Mutation => "ROOT_MUTATION",
        shalom_core::operation::types::OperationType::Subscription => "ROOT_SUBSCRIPTION",
    }
}

/// Whether `input` has a value for every non-null field of the selection.
fn ensure_complete<I: JsonInput>(
    ctx: &SharedShalomGlobalContext,
    kind: &SelectionKind,
    input: I,
    path: &str,
) -> anyhow::Result<()> {
    let fields = match kind {
        SelectionKind::Scalar(_) | SelectionKind::Enum(_) => return Ok(()),
        SelectionKind::List(list) => {
            let length = input
                .list_len()?
                .ok_or_else(|| anyhow::anyhow!("expected a list at {path}"))?;
            for index in 0..length {
                let item = input.item(index)?;
                if !item.is_null() {
                    ensure_complete(ctx, &list.of_kind, item, &format!("{path}[{index}]"))?;
                } else if !list.of_kind.is_optional() {
                    anyhow::bail!("{path}[{index}] is required");
                }
            }
            return Ok(());
        }
        SelectionKind::Object(object) => resolve_object_selections(&object.common, ctx),
        SelectionKind::Union(_) | SelectionKind::Interface(_) => {
            let typename = input_string(input.field("__typename")?)?
                .ok_or_else(|| anyhow::anyhow!("{path}.__typename is required"))?;
            let common = match kind {
                SelectionKind::Union(union) => &union.common.common,
                SelectionKind::Interface(interface) => &interface.common.common,
                _ => unreachable!(),
            };
            resolve_multitype_selections(common, &typename, ctx)
        }
    };
    for field in fields {
        let name = field.self_selection_name();
        match input.field(name)?.filter(|value| !value.is_null()) {
            Some(value) => ensure_complete(ctx, &field.kind, value, &format!("{path}.{name}"))?,
            None if field.kind.is_optional() || field.schema_field_name() == "__typename" => {}
            None => anyhow::bail!("{path}.{name} is required"),
        }
    }
    Ok(())
}

fn input_string<I: JsonInput>(value: Option<I>) -> anyhow::Result<Option<String>> {
    Ok(value.map(I::string).transpose()?.flatten())
}

fn cached_typename_from_value<S: ShalomCacheValue>(value: &CacheValue<S>) -> Option<String> {
    match value {
        CacheValue::Ref(key) => key.split(':').next().map(|s| s.to_string()),
        CacheValue::Object(record) => record.get("__typename").and_then(|value| match value {
            CacheValue::Scalar(scalar) => scalar.string(),
            _ => None,
        }),
        CacheValue::Scalar(_) | CacheValue::List(_) => None,
    }
}

enum ListItemIdentity<S> {
    Ref(CacheKey),
    Scalar(S),
    Object,
    List,
}

impl<S: ShalomCacheValue> PartialEq for ListItemIdentity<S> {
    fn eq(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Ref(left), Self::Ref(right)) => left == right,
            (Self::Scalar(left), Self::Scalar(right)) => left.same_list_item(right),
            (Self::Object, Self::Object) | (Self::List, Self::List) => true,
            _ => false,
        }
    }
}

fn list_item_identity<S: Clone>(value: &CacheValue<S>) -> ListItemIdentity<S> {
    match value {
        CacheValue::Ref(key) => ListItemIdentity::Ref(key.clone()),
        CacheValue::Scalar(value) => ListItemIdentity::Scalar(value.clone()),
        CacheValue::Object(_) => ListItemIdentity::Object,
        CacheValue::List(_) => ListItemIdentity::List,
    }
}

fn selection_common_for_list_item() -> shalom_core::operation::types::FieldSelectionCommon {
    shalom_core::operation::types::FieldSelectionCommon {
        name: "__item".to_string(),
        schema_name: None,
        description: None,
    }
}

struct ListNormalization<S> {
    output: Vec<Value>,
    cache: Vec<CacheValue<S>>,
}

struct ObjectNormalization<S> {
    output: Value,
    cache_value: CacheValue<S>,
    object_ref_key: CacheKey,
    entity_key: Option<CacheKey>,
    is_union_interface: bool,
}
