use std::borrow::Cow;
use std::collections::HashSet;

use serde_json::{Map, Value, json};

use shalom_core::context::SharedShalomGlobalContext;
use shalom_core::operation::context::{ExecutableContext, SharedOpCtx};
use shalom_core::operation::fragments::SharedFragmentContext;
use shalom_core::operation::types::{FieldSelection, SelectionKind};
use shalom_core::schema::types::GraphQLAny;

use crate::cache::{CacheRecord, CacheValue, NormalizedCache};
use crate::json_value::{CacheScalar, JsonOutput, SerdeOutput};
use crate::ref_tracking::RefTracker;
use crate::selection::{
    SelectionPlans, field_cache_key, field_path_segment, resolve_multitype_selections,
    resolve_object_selections,
};

#[derive(Debug, Clone)]
pub struct ReadResult<V = Value> {
    pub data: V,
    pub used_refs: HashSet<String>,
    pub missing_refs: HashSet<String>,
}

pub struct CacheReader<'a, S: CacheScalar = Value, O: JsonOutput<S> = SerdeOutput> {
    global_ctx: SharedShalomGlobalContext,
    cache: &'a NormalizedCache<S>,
    variables: Option<&'a Map<String, Value>>,
    output: O,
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

impl<'a, S: CacheScalar, O: JsonOutput<S>> CacheReader<'a, S, O> {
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
        let mut refs = RefTracker::default();
        let mut missing_refs = HashSet::new();
        let data = self.read_operation_value(plans, op_ctx, &mut refs, &mut missing_refs)?;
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
            let field_name = selection.self_selection_name().clone();
            let cache_key = field_cache_key(&field_name, &selection.arguments, self.variables);
            let field_segment =
                field_path_segment(&field_name, &selection.arguments, self.variables);
            let field_ref_key = format!("{}.{}", root_key, field_segment);
            let cached_value = root_record.and_then(|record| record.get(&cache_key));

            if field_name != "__typename" {
                refs.insert(field_ref_key);
            }

            let value = self.read_field(
                plans,
                &selection,
                cached_value,
                &root_key,
                &field_segment,
                refs,
                missing_refs,
            )?;

            output.push((field_name, value));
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
        let mut refs = RefTracker::default();
        let mut missing_refs = HashSet::new();
        let data =
            self.read_fragment_value(plans, fragment, root_ref, &mut refs, &mut missing_refs)?;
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
    ) -> anyhow::Result<O::Value> {
        let cached_value: Cow<'_, CacheValue<S>> =
            if let Some(locator) = self.cache.ref_locator(root_ref) {
                match self.cache.resolve_locator_ref(locator) {
                    Some(value) => Cow::Borrowed(value),
                    None => {
                        missing_refs.insert(root_ref.to_string());
                        return self.output.json(Value::Null);
                    }
                }
            } else if self.cache.get(root_ref).is_some() {
                Cow::Owned(CacheValue::Ref(root_ref.to_string()))
            } else {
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
                    )
                }
                _ => Err(anyhow::anyhow!(
                    "expected list for field {}",
                    selection.self_selection_name()
                )),
            },
            SelectionKind::Object(_) | SelectionKind::Union(_) | SelectionKind::Interface(_) => {
                match cached_value {
                    CacheValue::Ref(_) | CacheValue::Object(_) => self.read_object(
                        plans,
                        selection,
                        cached_value,
                        parent_ref_key,
                        field_segment,
                        refs,
                        missing_refs,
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
    ) -> anyhow::Result<O::Value> {
        let (record, entity_key) = match cached_value {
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
            let field_name = selection.self_selection_name().clone();
            let cache_key = field_cache_key(&field_name, &selection.arguments, self.variables);
            let field_segment =
                field_path_segment(&field_name, &selection.arguments, self.variables);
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
            )?;

            output.push((field_name, value));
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
                    CacheValue::Ref(_) | CacheValue::Object(_) => self.read_object(
                        plans,
                        &FieldSelection::new(
                            selection_common_for_list_item(),
                            list_sel.of_kind.clone(),
                            Vec::new(),
                        ),
                        cached_item,
                        parent_ref_key,
                        &item_segment,
                        refs,
                        missing_refs,
                    )?,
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
                        )?
                    }
                    _ => return Err(anyhow::anyhow!("expected nested list item at {idx}")),
                },
            };
            output.push(value);
        }
        self.output.list(output)
    }

    fn read_root_object(
        &self,
        plans: &SelectionPlans,
        fragment: &SharedFragmentContext,
        cached_value: &CacheValue<S>,
        object_ref_key: &str,
        refs: &mut RefTracker,
        missing_refs: &mut HashSet<String>,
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
            let field_name = selection.self_selection_name().clone();
            let cache_key = field_cache_key(&field_name, &selection.arguments, self.variables);
            let field_segment =
                field_path_segment(&field_name, &selection.arguments, self.variables);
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
            )?;

            output.push((field_name, value));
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

fn cached_typename_from_record<S: CacheScalar>(record: &CacheRecord<S>) -> Option<String> {
    record.get("__typename").and_then(|value| match value {
        CacheValue::Scalar(scalar) => scalar.string(),
        _ => None,
    })
}

fn selection_common_for_list_item() -> shalom_core::operation::types::FieldSelectionCommon {
    shalom_core::operation::types::FieldSelectionCommon {
        name: "__item".to_string(),
        description: None,
    }
}
