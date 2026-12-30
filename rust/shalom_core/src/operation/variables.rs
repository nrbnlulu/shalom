//! Where a document uses operation variables.
//!
//! A fragment has no variables of its own. It uses those of the operation
//! that spreads it, so the same fragment can see different declarations.

use std::collections::{BTreeMap, HashSet};

use apollo_compiler::ExecutableDocument;
use apollo_compiler::executable::{
    DirectiveList, Field, Fragment, Operation, Selection, SelectionSet, Value,
};

use crate::context::ShalomGlobalContext;

fn value_variables<'a>(value: &'a Value, found: &mut Vec<&'a str>) {
    match value {
        Value::Variable(name) => found.push(name.as_str()),
        Value::List(items) => items.iter().for_each(|item| value_variables(item, found)),
        Value::Object(fields) => fields
            .iter()
            .for_each(|(_, value)| value_variables(value, found)),
        _ => {}
    }
}

fn directive_variables<'a>(directives: &'a DirectiveList, found: &mut Vec<&'a str>) {
    for argument in directives.iter().flat_map(|d| &d.arguments) {
        value_variables(&argument.value, found);
    }
}

fn field_argument_variables<'a>(field: &'a Field, found: &mut Vec<&'a str>) {
    for argument in &field.arguments {
        value_variables(&argument.value, found);
    }
}

/// The variables a selection set uses itself and the fragments it spreads.
fn selection_variables<'a>(
    selection_set: &'a SelectionSet,
    arguments_only: bool,
    variables: &mut Vec<&'a str>,
    spreads: &mut Vec<&'a str>,
) {
    for selection in &selection_set.selections {
        let (directives, nested) = match selection {
            Selection::Field(field) => {
                field_argument_variables(field, variables);
                (&field.directives, Some(&field.selection_set))
            }
            Selection::InlineFragment(inline) => (&inline.directives, Some(&inline.selection_set)),
            Selection::FragmentSpread(spread) => {
                spreads.push(spread.fragment_name.as_str());
                (&spread.directives, None)
            }
        };
        if !arguments_only {
            directive_variables(directives, variables);
        }
        if let Some(nested) = nested {
            selection_variables(nested, arguments_only, variables, spreads);
        }
    }
}

/// Every variable an operation uses must be declared by it, also when the use
/// is in a fragment that the operation spreads.
pub(crate) fn ensure_declared(doc: &ExecutableDocument) -> anyhow::Result<()> {
    for operation in doc.operations.iter() {
        ensure_operation_declares(doc, operation)?;
    }
    Ok(())
}

fn ensure_operation_declares(
    doc: &ExecutableDocument,
    operation: &Operation,
) -> anyhow::Result<()> {
    let name = match &operation.name {
        Some(name) => format!("operation `{name}`"),
        None => "the anonymous operation".to_string(),
    };
    let declared = |variable: &str| operation.variables.iter().any(|v| v.name == variable);

    let (mut variables, mut spreads) = (Vec::new(), Vec::new());
    directive_variables(&operation.directives, &mut variables);
    selection_variables(
        &operation.selection_set,
        false,
        &mut variables,
        &mut spreads,
    );
    if let Some(variable) = variables.into_iter().find(|v| !declared(v)) {
        anyhow::bail!("{name} uses the variable `${variable}` without declaring it");
    }

    let mut visited = HashSet::new();
    while let Some(spread) = spreads.pop() {
        let Some(fragment): Option<&Fragment> = doc.fragments.get(spread).map(|f| &**f) else {
            // Validation reports an unknown fragment.
            continue;
        };
        if !visited.insert(spread) {
            continue;
        }
        let mut variables = Vec::new();
        directive_variables(&fragment.directives, &mut variables);
        selection_variables(&fragment.selection_set, false, &mut variables, &mut spreads);
        if let Some(variable) = variables.into_iter().find(|v| !declared(v)) {
            anyhow::bail!(
                "{name} spreads fragment `{spread}`, which uses the variable `${variable}`, \
                 but does not declare it"
            );
        }
    }
    Ok(())
}

/// The variables that a fragment's selections pass to field arguments, each
/// with the spread fragment that uses it when the fragment does not itself.
/// Fragments are parsed after the ones they spread.
pub(crate) fn argument_variables(
    global_ctx: &ShalomGlobalContext,
    selection_set: &SelectionSet,
) -> BTreeMap<String, Option<String>> {
    let (mut own, mut spreads) = (Vec::new(), Vec::new());
    selection_variables(selection_set, true, &mut own, &mut spreads);
    let mut found: BTreeMap<String, Option<String>> = own
        .into_iter()
        .map(|variable| (variable.to_string(), None))
        .collect();
    for spread in spreads {
        let Some(fragment) = global_ctx.get_fragment(spread) else {
            continue;
        };
        for variable in &fragment.argument_variables {
            found
                .entry(variable.clone())
                .or_insert_with(|| Some(spread.to_string()));
        }
    }
    found
}
