//! A fragment can use the variables of the operation that spreads it.

use std::collections::HashMap;
use std::path::PathBuf;

use serde_json::{Value, json};
use shalom_core::context::{ShalomGlobalContext, SharedShalomGlobalContext};
use shalom_core::entrypoint::{parse_document, parse_schema, register_fragments_from_document};
use shalom_core::operation::context::SharedOpCtx;
use shalom_core::operation::types::ObjectLikeCommon;
use shalom_core::shalom_config::ShalomConfig;

const SCHEMA: &str = "
type Query {
  sites: [Site!]!
  label(lang: String): String
}
type Site {
  id: ID!
  name: String!
  label(lang: String): String
  labels(langs: [String]): [String!]
  search(filter: LabelFilter): String
}
input LabelFilter { lang: String }
";

fn context() -> SharedShalomGlobalContext {
    ShalomGlobalContext::new(
        parse_schema(SCHEMA).unwrap(),
        ShalomConfig::default(),
        PathBuf::from("schema.graphql"),
    )
}

/// Registers a document the way the code generator and `register_operation` do:
/// its fragments first, then its operations.
fn parse(
    ctx: &SharedShalomGlobalContext,
    document: &str,
) -> anyhow::Result<HashMap<String, SharedOpCtx>> {
    let path = PathBuf::from("operations.graphql");
    register_fragments_from_document(ctx, document, &path, true)?;
    parse_document(ctx, document, &path)
}

/// The value passed to the only argument of `field`.
fn argument(selections: &ObjectLikeCommon, field: &str) -> Value {
    let field = selections.get_selection(field).expect("field is selected");
    assert_eq!(field.arguments.len(), 1);
    serde_json::to_value(&field.arguments[0].value).unwrap()
}

fn fragment_argument(ctx: &SharedShalomGlobalContext, fragment: &str, field: &str) -> Value {
    argument(ctx.get_fragment_strict(fragment).get_on_type(), field)
}

fn variable(name: &str) -> Value {
    json!({ "kind": "VariableUse", "name": name })
}

#[test]
fn variable_used_only_in_a_fragment() {
    let ctx = context();
    let operations = parse(
        &ctx,
        "query Q($lang: String) { sites { id ...L } }
         fragment L on Site { label(lang: $lang) }",
    )
    .unwrap();

    assert!(operations["Q"].get_variable("lang").is_some());
    assert_eq!(fragment_argument(&ctx, "L", "label"), variable("lang"));
    assert!(operations["Q"].query.contains("label(lang: $lang)"));
}

#[test]
fn variable_used_in_the_operation_and_in_a_fragment() {
    let ctx = context();
    let operations = parse(
        &ctx,
        "query Q($lang: String) { label(lang: $lang) sites { id ...L } }
         fragment L on Site { label(lang: $lang) }",
    )
    .unwrap();

    use shalom_core::operation::context::ExecutableContext;
    assert_eq!(
        argument(operations["Q"].get_root(), "label"),
        variable("lang")
    );
    assert_eq!(fragment_argument(&ctx, "L", "label"), variable("lang"));
}

#[test]
fn variable_used_in_a_fragment_spread_by_another_fragment() {
    let ctx = context();
    parse(
        &ctx,
        "query Q($lang: String) { sites { id ...Outer } }
         fragment Outer on Site { name ...L }
         fragment L on Site { label(lang: $lang) }",
    )
    .unwrap();

    assert_eq!(fragment_argument(&ctx, "L", "label"), variable("lang"));
}

#[test]
fn one_fragment_is_used_by_operations_that_declare_the_variable_differently() {
    let ctx = context();
    let operations = parse(
        &ctx,
        r#"query A($lang: String = "en") { sites { id ...L } }
           query B($lang: String!) { sites { id ...L } }
           fragment L on Site { label(lang: $lang) }"#,
    )
    .unwrap();

    let a = operations["A"].get_variable("lang").unwrap();
    let b = operations["B"].get_variable("lang").unwrap();
    assert!(a.is_optional && a.default_value.is_some());
    assert!(!b.is_optional && b.default_value.is_none());
    // The fragment is parsed once and holds neither declaration.
    assert_eq!(fragment_argument(&ctx, "L", "label"), variable("lang"));
}

#[test]
fn variable_used_in_an_inline_fragment() {
    let ctx = context();
    parse(
        &ctx,
        "query InOperation($lang: String) { sites { id ... on Site { label(lang: $lang) } } }
         query InFragment($lang: String) { sites { id ...L } }
         fragment L on Site { ... on Site { label(lang: $lang) } }",
    )
    .unwrap();

    assert_eq!(fragment_argument(&ctx, "L", "label"), variable("lang"));
}

#[test]
fn variable_used_in_a_directive() {
    let ctx = context();
    let operations = parse(
        &ctx,
        "query OnField($show: Boolean!) { sites { id ...OnFieldFrag } }
         fragment OnFieldFrag on Site { name @include(if: $show) }
         query OnInlineFragment($show: Boolean!) { sites { id ... @include(if: $show) { name } } }
         query OnInlineFragmentInFragment($show: Boolean!) { sites { id ...OnInlineFrag } }
         fragment OnInlineFrag on Site { ... @include(if: $show) { name } }",
    )
    .unwrap();

    for (operation, directive) in [
        ("OnField", "name @include(if: $show)"),
        ("OnInlineFragment", "... @include(if: $show)"),
        ("OnInlineFragmentInFragment", "... @include(if: $show)"),
    ] {
        assert!(
            operations[operation].query.contains(directive),
            "{operation} is sent as {}",
            operations[operation].query
        );
    }
    for fragment in ["OnFieldFrag", "OnInlineFrag"] {
        let fragment = ctx.get_fragment_strict(fragment);
        assert!(fragment.get_on_type().get_selection("name").is_some());
    }
}

#[test]
fn inline_fragment_without_a_type_condition() {
    let ctx = context();
    let operations = parse(&ctx, "query Q { sites { id ... { name } } }").unwrap();
    assert!(operations["Q"].query.contains("... {"));
}

#[test]
fn variable_nested_in_a_list_or_an_input_object() {
    let ctx = context();
    parse(
        &ctx,
        "query Q($lang: String) { sites { id ...L } }
         fragment L on Site { labels(langs: [$lang]) search(filter: {lang: $lang}) }",
    )
    .unwrap();

    let labels = fragment_argument(&ctx, "L", "labels");
    assert_eq!(labels["items"], json!([variable("lang")]));
    let search = fragment_argument(&ctx, "L", "search");
    assert_eq!(search["fields"]["lang"], variable("lang"));
}

#[test]
fn fragment_that_no_operation_spreads_can_use_a_variable() {
    let ctx = context();
    let operations = parse(
        &ctx,
        "query Q { sites { id } }
         fragment L on Site { label(lang: $lang) }",
    )
    .unwrap();

    assert!(operations.contains_key("Q"));
    assert_eq!(fragment_argument(&ctx, "L", "label"), variable("lang"));
}

fn error(document: &str) -> String {
    format!("{:#}", parse(&context(), document).unwrap_err())
}

#[test]
fn undeclared_variable_in_a_fragment_names_the_operation_the_fragment_and_the_variable() {
    let message = error(
        "query Q { sites { id ...Outer } }
         fragment Outer on Site { name ...L }
         fragment L on Site { label(lang: $lang) }",
    );
    for part in ["operation `Q`", "fragment `L`", "`$lang`"] {
        assert!(message.contains(part), "{part} is missing from: {message}");
    }
}

#[test]
fn undeclared_variable_in_a_directive_of_a_fragment_is_an_error() {
    let message = error(
        "query Q { sites { id ...L } }
         fragment L on Site { name @include(if: $show) }",
    );
    for part in ["operation `Q`", "fragment `L`", "`$show`"] {
        assert!(message.contains(part), "{part} is missing from: {message}");
    }
}

#[test]
fn undeclared_variable_in_the_operation_is_an_error() {
    let message = error("query Q { sites { id label(lang: $lang) } }");
    for part in ["operation `Q`", "`$lang`"] {
        assert!(message.contains(part), "{part} is missing from: {message}");
    }
}

#[test]
fn only_the_operation_that_omits_the_declaration_is_rejected() {
    let ctx = context();
    parse(
        &ctx,
        "query Declares($lang: String) { sites { id ...L } }
         fragment L on Site { label(lang: $lang) }",
    )
    .unwrap();

    let message = format!(
        "{:#}",
        parse(&ctx, "query Omits { sites { id ...L } }").unwrap_err()
    );
    assert!(message.contains("operation `Omits`"), "{message}");
    assert!(ctx.get_operation("Omits").is_none());
}

#[test]
fn variable_of_the_wrong_type_for_a_fragment_argument_is_an_error() {
    let message = error(
        "query Q($lang: Int) { sites { id ...L } }
         fragment L on Site { label(lang: $lang) }",
    );
    assert!(message.contains("`$lang`"), "{message}");
    assert!(
        message.contains("Int") && message.contains("String"),
        "{message}"
    );
}
