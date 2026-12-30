use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::rc::Rc;
use std::sync::{
    Arc, Weak,
    atomic::{AtomicU64, Ordering},
};

use serde_json::{Map, Value};

use shalom_core::{
    context::SharedShalomGlobalContext,
    operation::types::{
        ArgumentValue, FieldArgument, FieldSelection, InlineValueArg, SelectionKind,
    },
};

/// Isolate-local field lookup recipes. Never store payloads, argument values
/// or handles here. Caller-owned cache operations bind this table to their registry.
#[derive(Default)]
pub struct SelectionPlans {
    registry: RefCell<Option<(Weak<AtomicU64>, u64)>>,
    objects: RefCell<HashMap<usize, ObjectPlans>>,
}

struct ObjectPlans {
    // Keep the address unique for the entire table lifetime.
    _kind: SelectionKind,
    shapes: HashMap<String, Rc<SelectionPlan>>,
}

pub struct SelectionPlan {
    pub fields: Vec<FieldSelection>,
    pub observed: Vec<String>,
}

impl SelectionPlans {
    pub(crate) fn bind_registry(&self, registry: &Arc<AtomicU64>) {
        let generation = registry.load(Ordering::Relaxed);
        let identity = Arc::downgrade(registry);
        let mut previous = self.registry.borrow_mut();
        if previous
            .as_ref()
            .is_none_or(|(old, version)| !old.ptr_eq(&identity) || *version != generation)
        {
            self.objects.borrow_mut().clear();
            *previous = Some((identity, generation));
        }
    }

    pub fn object(
        &self,
        selection: &FieldSelection,
        typename: &str,
        ctx: &SharedShalomGlobalContext,
    ) -> Rc<SelectionPlan> {
        let (common, multi) = match &selection.kind {
            SelectionKind::Object(obj) => (&obj.common, false),
            SelectionKind::Union(obj) => (&obj.common.common, true),
            SelectionKind::Interface(obj) => (&obj.common.common, true),
            _ => unreachable!("expected object-like selection"),
        };
        let mut objects = self.objects.borrow_mut();
        let plans = objects
            .entry(std::ptr::from_ref(common).addr())
            .or_insert_with(|| ObjectPlans {
                _kind: selection.kind.clone(),
                shapes: HashMap::new(),
            });
        if let Some(plan) = plans.shapes.get(typename) {
            return Rc::clone(plan);
        }
        let plan = Rc::new(SelectionPlan {
            fields: if multi {
                resolve_multitype_selections(common, typename, ctx)
            } else {
                resolve_object_selections(common, ctx)
            },
            observed: selection_get_observed_fragments(selection, ctx),
        });
        // Untrusted responses may supply arbitrary __typenames. Only intern
        // schema-declared types.
        if !multi || ctx.schema_ctx.schema.types.contains_key(typename) {
            plans.shapes.insert(typename.to_owned(), Rc::clone(&plan));
        }
        plan
    }
}

pub fn resolve_object_selections(
    object: &shalom_core::operation::types::ObjectLikeCommon,
    ctx: &SharedShalomGlobalContext,
) -> Vec<FieldSelection> {
    object
        .get_all_selections_that_apply_on_this_type_only(ctx)
        .into_iter()
        .collect()
}

pub fn resolve_multitype_selections(
    object: &shalom_core::operation::types::ObjectLikeCommon,
    typename: &str,
    ctx: &SharedShalomGlobalContext,
) -> Vec<FieldSelection> {
    let mut selections = HashSet::new();

    /// Whether `root_type` satisfies a type condition named `cond_typename` -
    /// either directly, via interface implementation, or by being a member of
    /// a union named `cond_typename`.
    fn type_condition_covers_root(
        root_type: &str,
        cond_typename: &str,
        ctx: &SharedShalomGlobalContext,
    ) -> bool {
        if ctx
            .schema_ctx
            .is_type_same_or_implementing_interface(root_type, cond_typename)
        {
            return true;
        }
        matches!(
            ctx.schema_ctx.get_type_strict(&cond_typename.to_string()),
            shalom_core::schema::types::GraphQLAny::Union(union_type)
                if union_type.members.contains(root_type)
        )
    }

    fn collect(
        root_type: &str,
        current_obj: &shalom_core::operation::types::ObjectLikeCommon,
        ctx: &SharedShalomGlobalContext,
        selections: &mut HashSet<FieldSelection>,
    ) {
        let include_shared =
            type_condition_covers_root(root_type, &current_obj.schema_typename, ctx);
        if include_shared {
            selections.extend(current_obj.selections.iter().cloned());
        }

        for frag_name in current_obj.used_fragments.iter() {
            let fragment = ctx.get_fragment_strict(frag_name);
            collect(root_type, fragment.get_on_type(), ctx, selections);
        }

        for inline_frag in current_obj.used_inline_frags.values() {
            collect(root_type, &inline_frag.common, ctx, selections);
        }

        for (cond_typename, type_cond) in current_obj.type_cond_selections.iter() {
            if type_condition_covers_root(root_type, cond_typename, ctx) {
                collect(root_type, type_cond, ctx, selections);
            }
        }
    }

    collect(typename, object, ctx, &mut selections);
    selections.into_iter().collect()
}

/// Returns the names of all directly-used @observe fragments in this selection.
pub fn selection_get_observed_fragments(
    selection: &FieldSelection,
    ctx: &SharedShalomGlobalContext,
) -> Vec<String> {
    fn collect_observed(
        common: &shalom_core::operation::types::ObjectLikeCommon,
        ctx: &SharedShalomGlobalContext,
        observed: &mut Vec<String>,
    ) {
        for frag_name in &common.used_fragments {
            if let Some(fragment) = ctx.get_fragment(frag_name)
                && fragment.is_observe()
                && !common.unwrapped_fragments.contains(frag_name)
            {
                observed.push(frag_name.clone());
            }
        }
    }

    let mut observed = Vec::new();
    match &selection.kind {
        shalom_core::operation::types::SelectionKind::Object(obj) => {
            collect_observed(&obj.common, ctx, &mut observed)
        }
        shalom_core::operation::types::SelectionKind::Union(union) => {
            collect_observed(&union.common.common, ctx, &mut observed)
        }
        shalom_core::operation::types::SelectionKind::Interface(interface) => {
            collect_observed(&interface.common.common, ctx, &mut observed)
        }
        _ => {}
    }
    observed
}

pub fn selection_has_observed_fragment(
    selection: &FieldSelection,
    ctx: &SharedShalomGlobalContext,
) -> bool {
    !selection_get_observed_fragments(selection, ctx).is_empty()
}

/// Cache key for a field: `fieldName` or `fieldName({"arg":"val",...})` (JSON, sorted keys).
pub fn field_cache_key(
    field_name: &str,
    args: &[FieldArgument],
    vars: Option<&Map<String, Value>>,
) -> String {
    cache_key(field_name, "", args.iter(), vars)
}

fn cache_key<'a>(
    field_name: &str,
    marker: &str,
    args: impl Iterator<Item = &'a FieldArgument>,
    vars: Option<&Map<String, Value>>,
) -> String {
    let mut sorted_args: Vec<(String, Value)> = args
        .map(|arg| (arg.name.clone(), arg_value_to_json(&arg.value, vars)))
        .collect();
    if sorted_args.is_empty() {
        return format!("{field_name}{marker}");
    }
    sorted_args.sort_by(|a, b| a.0.cmp(&b.0));
    let obj: serde_json::Map<String, Value> = sorted_args
        .into_iter()
        .map(|(k, v)| (k, sort_json_value(v)))
        .collect();
    format!(
        "{}{}({})",
        field_name,
        marker,
        serde_json::to_string(&obj).expect("args to json")
    )
}

/// Path segment for a field — same format as `field_cache_key`.
pub fn field_path_segment(
    field_name: &str,
    args: &[FieldArgument],
    vars: Option<&Map<String, Value>>,
) -> String {
    field_cache_key(field_name, args, vars)
}

/// `@` cannot appear in a GraphQL name, so a connection never shares a key
/// with the same field selected without `@connection`.
const CONNECTION_MARKER: &str = "@connection";
const PAGINATION_ARGUMENTS: [&str; 4] = ["first", "after", "last", "before"];

/// Cache key and path segment of a selected field. A `@connection` field is
/// identified by its non-pagination arguments, so all its pages share one
/// entry: `fieldName@connection({"filter":...})`.
pub fn selection_cache_key(
    selection: &FieldSelection,
    vars: Option<&Map<String, Value>>,
) -> String {
    let name = selection.schema_field_name();
    if selection.connection {
        cache_key(
            name,
            CONNECTION_MARKER,
            selection
                .arguments
                .iter()
                .filter(|arg| !PAGINATION_ARGUMENTS.contains(&arg.name.as_str())),
            vars,
        )
    } else {
        field_cache_key(name, &selection.arguments, vars)
    }
}

pub fn is_connection_key(key: &str) -> bool {
    key.split('(')
        .next()
        .is_some_and(|name| name.ends_with(CONNECTION_MARKER))
}

/// The resolved value of one argument, `Null` when it is not passed.
pub(crate) fn argument_json(
    selection: &FieldSelection,
    name: &str,
    vars: Option<&Map<String, Value>>,
) -> Value {
    selection
        .arguments
        .iter()
        .find(|arg| arg.name == name)
        .map_or(Value::Null, |arg| arg_value_to_json(&arg.value, vars))
}

fn arg_value_to_json(arg_value: &ArgumentValue, vars: Option<&Map<String, Value>>) -> Value {
    match arg_value {
        ArgumentValue::VariableUse(var) => {
            let name = var.common.name.as_str();
            if let Some(vars) = vars
                && let Some(val) = vars.get(name)
            {
                return val.clone();
            }
            if let Some(default) = &var.default_value {
                return serde_json::from_str::<Value>(&default.to_string()).unwrap_or(Value::Null);
            }
            Value::Null
        }
        ArgumentValue::InlineValue { value } => match value {
            InlineValueArg::Scalar { value } => {
                serde_json::from_str::<Value>(value).unwrap_or(Value::String(value.clone()))
            }
            InlineValueArg::Enum { value } => Value::String(value.clone()),
            InlineValueArg::List { items, .. } => Value::Array(
                items
                    .iter()
                    .map(|item| arg_value_to_json(item, vars))
                    .collect(),
            ),
            InlineValueArg::Object { fields, .. } => {
                let map: serde_json::Map<String, Value> = fields
                    .iter()
                    .map(|(k, v)| (k.clone(), arg_value_to_json(v, vars)))
                    .collect();
                Value::Object(map)
            }
        },
    }
}

fn sort_json_value(value: Value) -> Value {
    match value {
        Value::Object(map) => {
            let mut sorted: Vec<(String, Value)> = map.into_iter().collect();
            sorted.sort_by(|a, b| a.0.cmp(&b.0));
            Value::Object(
                sorted
                    .into_iter()
                    .map(|(k, v)| (k, sort_json_value(v)))
                    .collect(),
            )
        }
        Value::Array(items) => Value::Array(items.into_iter().map(sort_json_value).collect()),
        other => other,
    }
}

pub fn serialize_json_value(value: &Value) -> String {
    serde_json::to_string(&sort_json_value(value.clone())).unwrap_or_default()
}
