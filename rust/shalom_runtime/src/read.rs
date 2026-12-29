use std::cell::{Cell, RefCell};
use std::collections::HashSet;
use std::rc::Rc;

use serde_json::{Map, Value, json};

use shalom_core::context::SharedShalomGlobalContext;
use shalom_core::operation::context::{ExecutableContext, SharedOpCtx};
use shalom_core::operation::fragments::SharedFragmentContext;
use shalom_core::operation::types::{FieldSelection, SelectionKind};
use shalom_core::schema::types::GraphQLAny;

use crate::CacheRegistry;
use crate::cache::{CacheRecord, CacheValue, NormalizedCache};
use crate::json_value::{JsonOutput, SerdeOutput, ShalomCacheValue};
use crate::read_memo::ListIndex;
use crate::read_memo::{ItemKey, ItemSources, Items, KeepOutput, Memoized, ReadMemo};
use crate::ref_tracking::RefTracker;
use crate::selection::{
    SelectionPlans, resolve_multitype_selections, resolve_object_selections, selection_cache_key,
};

#[derive(Debug, Clone)]
pub struct ReadResult<V = Value> {
    pub data: V,
    pub used_refs: HashSet<String>,
    pub missing_refs: HashSet<String>,
}

pub struct CacheReader<'a, S: ShalomCacheValue = Value, O: JsonOutput<S> = SerdeOutput> {
    global_ctx: SharedShalomGlobalContext,
    cache: &'a NormalizedCache<S>,
    variables: Option<&'a Map<String, Value>>,
    output: O,
}

/// State of a read that reuses unchanged list entities.
struct Reuse<'m, V> {
    items: RefCell<&'m mut dyn Items<V>>,
    /// Sources of the items being built, innermost last.
    building: RefCell<Vec<ItemSources>>,
    /// Set while reading a `@connection` field. Its list holds embedded
    /// edges, so what can be reused is the node inside each of them.
    in_connection: Cell<bool>,
}

impl<'a> CacheReader<'a> {
    pub fn new(
        global_ctx: SharedShalomGlobalContext,
        cache: &'a NormalizedCache,
        variables: Option<&'a Map<String, Value>>,
    ) -> Self {
        Self::with_output(global_ctx, cache, variables, SerdeOutput)
    }
}

impl<'a, S: ShalomCacheValue, O: JsonOutput<S>> CacheReader<'a, S, O> {
    pub fn with_output(
        global_ctx: SharedShalomGlobalContext,
        cache: &'a NormalizedCache<S>,
        variables: Option<&'a Map<String, Value>>,
        output: O,
    ) -> Self {
        Self {
            global_ctx,
            cache,
            variables,
            output,
        }
    }

    pub fn read_operation(&self, op_ctx: &SharedOpCtx) -> anyhow::Result<ReadResult<O::Value>> {
        self.read_operation_with_plans(op_ctx, &SelectionPlans::default())
    }
    pub(crate) fn read_operation_with_plans(
        &self,
        op_ctx: &SharedOpCtx,
        plans: &SelectionPlans,
    ) -> anyhow::Result<ReadResult<O::Value>> {
        self.read_operation_reusing(op_ctx, plans, None)
    }
    fn read_operation_reusing(
        &self,
        op_ctx: &SharedOpCtx,
        plans: &SelectionPlans,
        reuse: Option<&Reuse<'_, O::Value>>,
    ) -> anyhow::Result<ReadResult<O::Value>> {
        let mut refs = RefTracker::default();
        let mut missing_refs = HashSet::new();
        let data = self.read_operation_value(plans, op_ctx, &mut refs, &mut missing_refs, reuse)?;
        Ok(ReadResult {
            data,
            used_refs: refs.into_unclaimed(),
            missing_refs,
        })
    }

    fn read_operation_value(
        &self,
        plans: &SelectionPlans,
        op_ctx: &SharedOpCtx,
        refs: &mut RefTracker,
        missing_refs: &mut HashSet<String>,
        reuse: Option<&Reuse<'_, O::Value>>,
    ) -> anyhow::Result<O::Value> {
        let root_key = match op_ctx.op_type() {
            shalom_core::operation::types::OperationType::Query => "ROOT_QUERY",
            shalom_core::operation::types::OperationType::Mutation => "ROOT_MUTATION",
            shalom_core::operation::types::OperationType::Subscription => "ROOT_SUBSCRIPTION",
        }
        .to_string();

        let root_record = self.cache.get(&root_key);
        let selections = resolve_object_selections(op_ctx.get_root(), &self.global_ctx);
        let mut output = Vec::with_capacity(selections.len());

        for selection in selections {
            let response_name = selection.self_selection_name().clone();
            let field_name = selection.schema_field_name();
            let cache_key = selection_cache_key(&selection, self.variables);
            let field_segment = cache_key.clone();
            let field_ref_key = format!("{}.{}", root_key, field_segment);
            let cached_value = root_record.and_then(|record| record.get(&cache_key));

            if field_name != "__typename" {
                refs.insert(field_ref_key);
            }

            if let Some(reuse) = reuse {
                reuse.in_connection.set(selection.connection);
            }
            let value = self.read_field(
                plans,
                &selection,
                cached_value,
                &root_key,
                &field_segment,
                refs,
                missing_refs,
                reuse,
            );
            if let Some(reuse) = reuse {
                reuse.in_connection.set(false);
            }

            output.push((response_name, value?));
        }

        self.output.object(output)
    }

    pub fn read_fragment(
        &self,
        fragment: &SharedFragmentContext,
        root_ref: &str,
    ) -> anyhow::Result<ReadResult<O::Value>> {
        self.read_fragment_with_plans(fragment, root_ref, &SelectionPlans::default())
    }
    pub(crate) fn read_fragment_with_plans(
        &self,
        fragment: &SharedFragmentContext,
        root_ref: &str,
        plans: &SelectionPlans,
    ) -> anyhow::Result<ReadResult<O::Value>> {
        self.read_fragment_reusing(fragment, root_ref, plans, None)
    }
    fn read_fragment_reusing(
        &self,
        fragment: &SharedFragmentContext,
        root_ref: &str,
        plans: &SelectionPlans,
        reuse: Option<&Reuse<'_, O::Value>>,
    ) -> anyhow::Result<ReadResult<O::Value>> {
        let mut refs = RefTracker::default();
        let mut missing_refs = HashSet::new();
        let data = self.read_fragment_value(
            plans,
            fragment,
            root_ref,
            &mut refs,
            &mut missing_refs,
            reuse,
        )?;
        Ok(ReadResult {
            data,
            used_refs: refs.into_unclaimed(),
            missing_refs,
        })
    }

    fn read_fragment_value(
        &self,
        plans: &SelectionPlans,
        fragment: &SharedFragmentContext,
        root_ref: &str,
        refs: &mut RefTracker,
        missing_refs: &mut HashSet<String>,
        reuse: Option<&Reuse<'_, O::Value>>,
    ) -> anyhow::Result<O::Value> {
        let Some(cached_value) = self.cache.fragment_anchor(root_ref) else {
            missing_refs.insert(root_ref.to_string());
            return self.output.json(Value::Null);
        };

        self.read_root_object(
            plans,
            fragment,
            cached_value.as_ref(),
            root_ref,
            refs,
            missing_refs,
            reuse,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn read_field(
        &self,
        plans: &SelectionPlans,
        selection: &FieldSelection,
        cached_value: Option<&CacheValue<S>>,
        parent_ref_key: &str,
        field_segment: &str,
        refs: &mut RefTracker,
        missing_refs: &mut HashSet<String>,
        reuse: Option<&Reuse<'_, O::Value>>,
    ) -> anyhow::Result<O::Value> {
        let field_ref_key = format!("{}.{}", parent_ref_key, field_segment);

        let Some(cached_value) = cached_value else {
            missing_refs.insert(field_ref_key);
            return self.output.json(Value::Null);
        };

        if let CacheValue::Scalar(v) = cached_value
            && v.is_null()
        {
            if !selection.kind.is_optional() {
                missing_refs.insert(field_ref_key);
            }
            return self.output.json(Value::Null);
        }

        match &selection.kind {
            SelectionKind::Scalar(_) | SelectionKind::Enum(_) => match cached_value {
                CacheValue::Scalar(value) => self.output.scalar(value),
                _ => Err(anyhow::anyhow!(
                    "expected scalar for field {}",
                    selection.self_selection_name()
                )),
            },
            SelectionKind::List(list_sel) => match cached_value {
                CacheValue::List(items) => {
                    let list_ref_key = format!("{}.{}", parent_ref_key, field_segment);
                    self.read_list(
                        plans,
                        list_sel,
                        items,
                        parent_ref_key,
                        field_segment,
                        &list_ref_key,
                        refs,
                        missing_refs,
                        reuse,
                    )
                }
                _ => Err(anyhow::anyhow!(
                    "expected list for field {}",
                    selection.self_selection_name()
                )),
            },
            SelectionKind::Object(_) | SelectionKind::Union(_) | SelectionKind::Interface(_) => {
                match (cached_value, reuse, &selection.kind) {
                    // The connection, its edges and its page info are embedded,
                    // so the first entity below a connection is an edge's node.
                    (CacheValue::Ref(entity), Some(reuse), SelectionKind::Object(obj))
                        if reuse.in_connection.get() && reuse.building.borrow().is_empty() =>
                    {
                        let plan =
                            plans.object(selection, &obj.common.schema_typename, &self.global_ctx);
                        self.read_reusable_item(
                            plans,
                            selection,
                            plan,
                            cached_value,
                            entity,
                            parent_ref_key,
                            field_segment,
                            refs,
                            missing_refs,
                            reuse,
                        )
                    }
                    (CacheValue::Ref(_) | CacheValue::Object(_), ..) => self.read_object(
                        plans,
                        selection,
                        cached_value,
                        parent_ref_key,
                        field_segment,
                        refs,
                        missing_refs,
                        reuse,
                    ),
                    _ => Err(anyhow::anyhow!(
                        "expected object for field {}",
                        selection.self_selection_name()
                    )),
                }
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn read_object(
        &self,
        plans: &SelectionPlans,
        selection: &FieldSelection,
        cached_value: &CacheValue<S>,
        parent_ref_key: &str,
        field_segment: &str,
        refs: &mut RefTracker,
        missing_refs: &mut HashSet<String>,
        reuse: Option<&Reuse<'_, O::Value>>,
    ) -> anyhow::Result<O::Value> {
        let (record, entity_key) = match cached_value {
            CacheValue::Ref(key) => match self.cache.get(key) {
                Some(record) => {
                    if let Some(reuse) = reuse
                        && let Some(item) = reuse.building.borrow_mut().last_mut()
                        && let Some(stamp) = self.cache.stamp(key)
                    {
                        item.records.push((key.clone(), stamp));
                    }
                    (record, Some(key.as_str()))
                }
                None => {
                    missing_refs.insert(key.clone());
                    return self.output.json(Value::Null);
                }
            },
            CacheValue::Object(record) => (record, None),
            _ => {
                return Err(anyhow::anyhow!(
                    "unexpected cache value for {}",
                    selection.self_selection_name()
                ));
            }
        };

        let (typename, is_union_interface) = match &selection.kind {
            SelectionKind::Object(obj) => (obj.common.schema_typename.clone(), false),
            SelectionKind::Union(_) | SelectionKind::Interface(_) => (
                cached_typename_from_record(record)
                    .ok_or_else(|| anyhow::anyhow!("polymorphic selection missing __typename"))?,
                true,
            ),
            _ => return Err(anyhow::anyhow!("expected object-like selection")),
        };

        let path_key = format!("{}.{}", parent_ref_key, field_segment);
        let object_ref_key = if is_union_interface || entity_key.is_none() {
            path_key.clone()
        } else {
            entity_key.unwrap_or(&path_key).to_string()
        };
        let plan = plans.object(selection, &typename, &self.global_ctx);
        let observed_frags = &plan.observed;
        let scope_start = (!observed_frags.is_empty()).then(|| refs.begin_scope());
        refs.insert(object_ref_key.clone());

        let mut output = Vec::with_capacity(plan.fields.len() + observed_frags.len());

        for selection in &plan.fields {
            let response_name = selection.self_selection_name().clone();
            let field_name = selection.schema_field_name();
            let cache_key = selection_cache_key(selection, self.variables);
            let field_segment = cache_key.clone();
            let field_ref_key = format!("{}.{}", object_ref_key, field_segment);
            let cached_value = record.get(&cache_key);

            if field_name != "__typename" {
                refs.insert(field_ref_key);
            }
            let value = self.read_field(
                plans,
                selection,
                cached_value,
                &object_ref_key,
                &field_segment,
                refs,
                missing_refs,
                reuse,
            )?;

            output.push((response_name, value));
        }

        if let Some(scope_start) = scope_start {
            refs.claim_since(scope_start);
            for frag_name in observed_frags {
                output.push((
                    format!("${frag_name}"),
                    self.output.json(json!({
                        "__shalom_observed_ref": {
                            "observable_id": frag_name,
                            "anchor": object_ref_key,
                        }
                    }))?,
                ));
            }
        }

        self.output.object(output)
    }

    #[allow(clippy::too_many_arguments)]
    fn read_list(
        &self,
        plans: &SelectionPlans,
        list_sel: &shalom_core::operation::types::ListSelection,
        cached_items: &[CacheValue<S>],
        parent_ref_key: &str,
        field_segment: &str,
        list_ref_key: &str,
        refs: &mut RefTracker,
        missing_refs: &mut HashSet<String>,
        reuse: Option<&Reuse<'_, O::Value>>,
    ) -> anyhow::Result<O::Value> {
        let mut output = Vec::with_capacity(cached_items.len());
        for (idx, cached_item) in cached_items.iter().enumerate() {
            let item_segment = format!("{}[{}]", field_segment, idx);
            let item_ref_key = format!("{}[{}]", list_ref_key, idx);

            if let CacheValue::Scalar(v) = cached_item
                && v.is_null()
            {
                if !list_sel.of_kind.is_optional() {
                    missing_refs.insert(item_ref_key);
                }
                output.push(self.output.json(Value::Null)?);
                continue;
            }

            let value = match &list_sel.of_kind {
                SelectionKind::Scalar(_) | SelectionKind::Enum(_) => match cached_item {
                    CacheValue::Scalar(value) => self.output.scalar(value)?,
                    _ => return Err(anyhow::anyhow!("expected scalar list item at {idx}")),
                },
                SelectionKind::Object(_)
                | SelectionKind::Union(_)
                | SelectionKind::Interface(_) => match cached_item {
                    CacheValue::Ref(_) | CacheValue::Object(_) => {
                        let selection = FieldSelection::new(
                            selection_common_for_list_item(),
                            list_sel.of_kind.clone(),
                            Vec::new(),
                        );
                        match (reuse, cached_item, &list_sel.of_kind) {
                            (Some(reuse), CacheValue::Ref(entity), SelectionKind::Object(obj)) => {
                                let plan = plans.object(
                                    &selection,
                                    &obj.common.schema_typename,
                                    &self.global_ctx,
                                );
                                self.read_reusable_item(
                                    plans,
                                    &selection,
                                    plan,
                                    cached_item,
                                    entity,
                                    parent_ref_key,
                                    &item_segment,
                                    refs,
                                    missing_refs,
                                    reuse,
                                )?
                            }
                            _ => self.read_object(
                                plans,
                                &selection,
                                cached_item,
                                parent_ref_key,
                                &item_segment,
                                refs,
                                missing_refs,
                                reuse,
                            )?,
                        }
                    }
                    _ => return Err(anyhow::anyhow!("expected object list item at {idx}")),
                },
                SelectionKind::List(inner_list) => match cached_item {
                    CacheValue::List(inner_items) => {
                        refs.insert(item_ref_key.clone());
                        self.read_list(
                            plans,
                            inner_list,
                            inner_items,
                            parent_ref_key,
                            &item_segment,
                            &item_ref_key,
                            refs,
                            missing_refs,
                            reuse,
                        )?
                    }
                    _ => return Err(anyhow::anyhow!("expected nested list item at {idx}")),
                },
            };
            output.push(value);
        }
        self.output.list(output)
    }

    /// A concrete entity's output and dependencies are the same wherever it
    /// appears, so they hold until one of the records behind them changes.
    #[allow(clippy::too_many_arguments)]
    fn read_reusable_item(
        &self,
        plans: &SelectionPlans,
        selection: &FieldSelection,
        plan: Rc<crate::selection::SelectionPlan>,
        cached_item: &CacheValue<S>,
        entity: &str,
        parent_ref_key: &str,
        item_segment: &str,
        refs: &mut RefTracker,
        missing_refs: &mut HashSet<String>,
        reuse: &Reuse<'_, O::Value>,
    ) -> anyhow::Result<O::Value> {
        let key: ItemKey = (Rc::as_ptr(&plan).addr(), entity.to_owned());
        let previous = reuse
            .items
            .borrow_mut()
            .reuse(&key, &|record| self.cache.stamp(record))?;
        let (value, sources) = match previous {
            Some((value, sources)) => {
                for dependency in &sources.refs {
                    refs.insert(dependency.clone());
                }
                (value, sources)
            }
            None => {
                reuse.building.borrow_mut().push(ItemSources::default());
                let mut item_refs = RefTracker::default();
                let mut item_missing = HashSet::new();
                let value = self.read_object(
                    plans,
                    selection,
                    cached_item,
                    parent_ref_key,
                    item_segment,
                    &mut item_refs,
                    &mut item_missing,
                    Some(reuse),
                );
                let mut sources = reuse
                    .building
                    .borrow_mut()
                    .pop()
                    .expect("pushed before reading the item");
                let value = value?;
                sources.refs = item_refs.into_unclaimed();
                for dependency in &sources.refs {
                    refs.insert(dependency.clone());
                }
                let sources = Rc::new(sources);
                // An incomplete item has to be read again once data arrives.
                let value = if item_missing.is_empty() {
                    reuse
                        .items
                        .borrow_mut()
                        .store(key.clone(), plan, value, Rc::clone(&sources))?
                } else {
                    missing_refs.extend(item_missing);
                    value
                };
                (value, sources)
            }
        };
        // An enclosing item depends on everything this one does.
        if let Some(parent) = reuse.building.borrow_mut().last_mut() {
            parent.records.extend(sources.records.iter().cloned());
            parent.children.push(key);
        }
        Ok(value)
    }

    #[allow(clippy::too_many_arguments)]
    fn read_root_object(
        &self,
        plans: &SelectionPlans,
        fragment: &SharedFragmentContext,
        cached_value: &CacheValue<S>,
        object_ref_key: &str,
        refs: &mut RefTracker,
        missing_refs: &mut HashSet<String>,
        reuse: Option<&Reuse<'_, O::Value>>,
    ) -> anyhow::Result<O::Value> {
        let (record, _entity_key) = match cached_value {
            CacheValue::Ref(key) => match self.cache.get(key) {
                Some(record) => (record, Some(key.as_str())),
                None => {
                    missing_refs.insert(key.clone());
                    return self.output.json(Value::Null);
                }
            },
            CacheValue::Object(record) => (record, None),
            _ => {
                return Err(anyhow::anyhow!(
                    "unexpected cache value for fragment {}",
                    fragment.get_fragment_name()
                ));
            }
        };

        let root_common = fragment.get_on_type();
        let (selections, is_union_interface) = match self
            .global_ctx
            .schema_ctx
            .get_type_strict(&root_common.schema_typename)
        {
            GraphQLAny::Union(_) => {
                let typename = cached_typename_from_record(record)
                    .ok_or_else(|| anyhow::anyhow!("union selection missing __typename"))?;
                (
                    resolve_multitype_selections(root_common, &typename, &self.global_ctx),
                    true,
                )
            }
            GraphQLAny::Interface(_) => {
                let typename = cached_typename_from_record(record)
                    .ok_or_else(|| anyhow::anyhow!("interface selection missing __typename"))?;
                (
                    resolve_multitype_selections(root_common, &typename, &self.global_ctx),
                    true,
                )
            }
            _ => (
                resolve_object_selections(root_common, &self.global_ctx),
                false,
            ),
        };

        let mut output = Vec::with_capacity(selections.len());
        refs.insert(object_ref_key.to_string());

        for selection in selections {
            let response_name = selection.self_selection_name().clone();
            let field_name = selection.schema_field_name();
            let cache_key = selection_cache_key(&selection, self.variables);
            let field_segment = cache_key.clone();
            let field_ref_key = format!("{}.{}", object_ref_key, field_segment);
            let cached_value = record.get(&cache_key);

            if field_name != "__typename" {
                refs.insert(field_ref_key);
            }
            let value = self.read_field(
                plans,
                &selection,
                cached_value,
                object_ref_key,
                &field_segment,
                refs,
                missing_refs,
                reuse,
            )?;

            output.push((response_name, value));
        }

        if is_union_interface && cached_typename_from_record(record).is_none() {
            return Err(anyhow::anyhow!(
                "missing __typename for fragment {}",
                fragment.get_fragment_name()
            ));
        }

        self.output.object(output)
    }
}

impl CacheRegistry {
    /// Index only complete, identified concrete rows. Other shapes continue
    /// through the general reader, including path-anchored list elements.
    pub fn index_list<S: ShalomCacheValue, K>(
        &self,
        cache: &NormalizedCache<S>,
        name: &str,
        variables: Option<&Map<String, Value>>,
        plans: &SelectionPlans,
        memo: &ReadMemo<K>,
        previous: Option<ListIndex>,
    ) -> Option<ListIndex> {
        let op = self.operation_by_name(name).ok()?;
        if crate::normalization::operation_root(&op) != "ROOT_QUERY" {
            return None;
        }
        let ctx = self.global_ctx();
        let fields = resolve_object_selections(op.get_root(), &ctx);
        let [field] = fields.as_slice() else {
            return None;
        };
        let SelectionKind::List(list) = &field.kind else {
            return None;
        };
        let SelectionKind::Object(obj) = &list.of_kind else {
            return None;
        };
        let key = selection_cache_key(field, variables);
        let CacheValue::List(items) = cache.get("ROOT_QUERY")?.get(&key)? else {
            return None;
        };
        let selection = FieldSelection::new(
            selection_common_for_list_item(),
            list.of_kind.clone(),
            vec![],
        );
        let plan = plans.object(&selection, &obj.common.schema_typename, &ctx);
        // Full responses often change only a scalar. Reuse the reverse map
        // if each position still reads the same fields and normalized records.
        // Record keys matter for unions whose field paths stay unchanged.
        let sources_at = |item: &CacheValue<S>| {
            memo.sources(&(Rc::as_ptr(&plan).addr(), item.as_ref_key()?.to_owned()))
        };
        if let Some(mut old) = previous
            && old.generation == self.cache_generation()
            && old.variables.as_ref() == variables
            && old.cache_key == key
            && old.field == *field.self_selection_name()
            && old.sources.len() == items.len()
            && old.sources.iter_mut().zip(items).all(|(prior, item)| {
                let Some(next) = sources_at(item) else {
                    return false;
                };
                if Rc::ptr_eq(prior, &next) {
                    return true;
                }
                if prior.refs != next.refs
                    || prior
                        .records
                        .iter()
                        .map(|r| &r.0)
                        .ne(next.records.iter().map(|r| &r.0))
                {
                    return false;
                }
                *prior = next;
                true
            })
        {
            return Some(old);
        }
        let mut index = ListIndex {
            field: field.self_selection_name().clone(),
            cache_key: key,
            selection,
            generation: self.cache_generation(),
            variables: variables.cloned(),
            rows: Default::default(),
            sources: Vec::with_capacity(items.len()),
        };
        for (i, item) in items.iter().enumerate() {
            let sources = sources_at(item)?;
            let mut deps = sources.refs.clone();
            cache.include_entity_dependencies(&mut deps);
            for dep in deps {
                index.rows.entry(dep).or_default().push(i);
            }
            index.sources.push(sources);
        }
        Some(index)
    }

    /// Return a sparse set of replacements only when every invalidated
    /// dependency belongs to indexed rows and the watch set stays valid.
    #[allow(clippy::too_many_arguments)]
    pub fn list_patch<S: ShalomCacheValue, O: JsonOutput<S>>(
        &self,
        cache: &NormalizedCache<S>,
        variables: Option<&Map<String, Value>>,
        output: O,
        plans: &SelectionPlans,
        index: &ListIndex,
        changed: &HashSet<String>,
        deps: &HashSet<String>,
    ) -> anyhow::Result<Option<O::Value>> {
        if index.generation != self.cache_generation() || index.variables.as_ref() != variables {
            return Ok(None);
        }
        let mut positions = HashSet::new();
        for dep in changed.intersection(deps) {
            let Some(rows) = index.rows.get(dep) else {
                return Ok(None);
            };
            positions.extend(rows.iter().copied());
        }
        let Some(CacheValue::List(items)) = cache
            .get("ROOT_QUERY")
            .and_then(|r| r.get(&index.cache_key))
        else {
            return Ok(None);
        };
        if positions.is_empty() || items.len() != index.sources.len() {
            return Ok(None);
        }
        plans.bind_registry(&self.cache_generation);
        let reader = CacheReader::with_output(self.global_ctx(), cache, variables, output);
        let mut replacements = Vec::with_capacity(positions.len());
        for i in positions {
            let mut refs = RefTracker::default();
            let mut missing = HashSet::new();
            let row = reader.read_object(
                plans,
                &index.selection,
                &items[i],
                "ROOT_QUERY",
                &format!("{}[{i}]", index.cache_key),
                &mut refs,
                &mut missing,
                None,
            )?;
            let sources = &index.sources[i];
            if !missing.is_empty() || refs.into_unclaimed() != sources.refs {
                return Ok(None);
            }
            // Polymorphic fields can keep the same path while changing the
            // normalized record it points at. Rebuild the index in that case.
            let mut expanded = sources.refs.clone();
            cache.include_entity_dependencies(&mut expanded);
            if expanded.iter().any(|key| {
                !index
                    .rows
                    .get(key)
                    .is_some_and(|rows| rows.binary_search(&i).is_ok())
            }) {
                return Ok(None);
            }
            replacements.push((i.to_string(), row));
        }
        let rows = reader.output.object(replacements)?;
        Ok(Some(
            reader.output.object(vec![(index.field.clone(), rows)])?,
        ))
    }
}

impl<'a, S: ShalomCacheValue, O: KeepOutput<S>> CacheReader<'a, S, O> {
    pub(crate) fn read_operation_with_memo(
        &self,
        op_ctx: &SharedOpCtx,
        plans: &SelectionPlans,
        memo: &mut ReadMemo<O::Kept>,
    ) -> anyhow::Result<ReadResult<O::Value>> {
        memo.bind_variables(self.variables);
        let mut items = Memoized::new(memo, &self.output);
        let reuse = Reuse {
            items: RefCell::new(&mut items),
            building: RefCell::default(),
            in_connection: Cell::new(false),
        };
        self.read_operation_reusing(op_ctx, plans, Some(&reuse))
    }

    pub(crate) fn read_fragment_with_memo(
        &self,
        fragment: &SharedFragmentContext,
        root_ref: &str,
        plans: &SelectionPlans,
        memo: &mut ReadMemo<O::Kept>,
    ) -> anyhow::Result<ReadResult<O::Value>> {
        memo.bind_variables(self.variables);
        let mut items = Memoized::new(memo, &self.output);
        let reuse = Reuse {
            items: RefCell::new(&mut items),
            building: RefCell::default(),
            in_connection: Cell::new(false),
        };
        self.read_fragment_reusing(fragment, root_ref, plans, Some(&reuse))
    }
}

fn cached_typename_from_record<S: ShalomCacheValue>(record: &CacheRecord<S>) -> Option<String> {
    record.get("__typename").and_then(|value| match value {
        CacheValue::Scalar(scalar) => scalar.string(),
        _ => None,
    })
}

fn selection_common_for_list_item() -> shalom_core::operation::types::FieldSelectionCommon {
    shalom_core::operation::types::FieldSelectionCommon {
        name: "__item".to_string(),
        schema_name: None,
        description: None,
    }
}
