use std::collections::BTreeSet;
use std::path::PathBuf;
use std::rc::Rc;
use std::sync::Arc;

use apollo_compiler::Node;
use serde::{Deserialize, Serialize};

use crate::context::SharedShalomGlobalContext;
use crate::operation::context::{ExecutableContext, TypeDefs};
use crate::operation::parse::{
    inject_id_in_selection_set, inject_typename_in_selection_set, parse_obj_like_from_selection_set,
};
use crate::operation::types::{InterfaceSelection, ObjectLikeCommon};

/// inline fragments should generally be generated in the same file
/// that they are declared and can't be used across the project (well they have no name)
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct InlineFragment {
    #[serde(flatten)]
    pub common: ObjectLikeCommon,
}
pub type SharedInlineFrag = Rc<InlineFragment>;

impl InlineFragment {
    pub fn new(common: ObjectLikeCommon) -> Self {
        InlineFragment { common }
    }

    pub fn merge(&mut self, other: InlineFragment) {
        self.common.merge(other.common);
    }
}

pub type FragName = String;

#[derive(Debug, Serialize)]
pub struct FragmentContext {
    pub name: FragName,
    pub fragment_raw: String,
    /// Same shape as `fragment_raw`, but with internal-only directives (like
    /// `@unwrap` on nested spreads) stripped. This is the copy that must be
    /// used to build the literal query text sent to a real GraphQL server;
    /// `fragment_raw` itself is kept intact for runtime registration, since the
    /// Rust runtime needs to see `@unwrap` on nested spreads to know not to
    /// wrap them as observed refs.
    pub network_sdl: String,
    #[serde(skip_serializing)]
    pub file_path: PathBuf,
    pub typedefs: TypeDefs,
    pub root_type: Option<ObjectLikeCommon>,
    pub type_condition: String,
    pub observe: bool,
    /// Operation variables that this fragment, or a fragment it spreads,
    /// passes to a field argument. Their values are part of the cache keys
    /// the fragment is read and written with.
    pub argument_variables: BTreeSet<String>,
}
pub type SharedFragmentContext = Arc<FragmentContext>;

impl FragmentContext {
    pub fn new(
        name: String,
        fragment_raw: String,
        file_path: PathBuf,
        type_condition: String,
        observe: bool,
    ) -> Self {
        FragmentContext {
            name,
            network_sdl: fragment_raw.clone(),
            file_path,
            fragment_raw,
            typedefs: TypeDefs::new(),
            root_type: None,
            type_condition,
            observe,
            argument_variables: BTreeSet::new(),
        }
    }

    pub fn get_fragment_name(&self) -> &str {
        &self.name
    }

    pub fn get_type_condition(&self) -> &str {
        &self.type_condition
    }

    pub fn set_on_type(&mut self, root_type: ObjectLikeCommon) {
        self.root_type.replace(root_type);
    }

    pub fn get_on_type(&self) -> &ObjectLikeCommon {
        self.root_type.as_ref().unwrap()
    }

    pub fn is_observe(&self) -> bool {
        self.observe
    }
}

unsafe impl Send for FragmentContext {}
unsafe impl Sync for FragmentContext {}

impl ExecutableContext for FragmentContext {
    fn name(&self) -> &str {
        self.get_fragment_name()
    }
    fn typedefs(&self) -> &TypeDefs {
        &self.typedefs
    }
    fn typedefs_mut(&mut self) -> &mut TypeDefs {
        &mut self.typedefs
    }

    fn has_variables(&self) -> bool {
        false
    }
    fn get_variable(&self, _name: &str) -> Option<&crate::operation::context::OperationVariable> {
        None // Fragments don't have variables
    }

    fn get_root(&self) -> &ObjectLikeCommon {
        self.get_on_type()
    }
}

pub(crate) fn parse_fragment(
    global_ctx: &SharedShalomGlobalContext,
    mut fragment: Node<apollo_compiler::executable::Fragment>,
    fragment_ctx: &mut FragmentContext,
) -> anyhow::Result<()> {
    // Inject __typename into union and interface selections
    // and inject id into object selections that have an id field
    let schema = &global_ctx.schema_ctx.schema;
    let fragment_mut = fragment.make_mut();
    inject_typename_in_selection_set(schema, &mut fragment_mut.selection_set, global_ctx);
    inject_id_in_selection_set(schema, &mut fragment_mut.selection_set, global_ctx);
    fragment_mut
        .directives
        .0
        .retain(|d| d.name.as_str() != "observe");

    // Update fragment_raw with the injected fields (and @observe stripped for network use).
    // Nested `@unwrap` on spreads is intentionally preserved here - it must survive into
    // the document used for runtime registration (see `network_sdl` below for the copy
    // actually sent over the wire).
    fragment_ctx.fragment_raw = fragment.to_string();

    // Build the network-safe copy: same as fragment_raw, but with `@unwrap` recursively
    // stripped off every nested fragment spread so it never reaches a real GraphQL server.
    let mut network_fragment = fragment.clone();
    let network_fragment_mut = network_fragment.make_mut();
    crate::operation::parse::strip_directive_from_spreads_recursive(
        &mut network_fragment_mut.selection_set,
        "unwrap",
    );
    fragment_ctx.network_sdl = network_fragment.to_string();

    let argument_variables =
        super::variables::argument_variables(global_ctx, &fragment.selection_set);
    // An observed fragment is read at its entity, where no operation and so
    // no value for the variable is known.
    if let Some((variable, through)) = argument_variables.iter().next()
        && fragment_ctx.observe
    {
        let through = through
            .as_ref()
            .map(|spread| format!(" (through fragment `{spread}`)"))
            .unwrap_or_default();
        anyhow::bail!(
            "fragment `{}` is observed and is read without the variables of an operation, \
             so it cannot pass `${variable}` to a field argument{through}",
            fragment_ctx.name
        );
    }
    fragment_ctx.argument_variables = argument_variables.into_keys().collect();

    let selection_set = &fragment.selection_set;
    let type_name = fragment.type_condition();
    let frag_name = fragment_ctx.name.clone();
    let obj_like = parse_obj_like_from_selection_set(
        fragment_ctx,
        global_ctx,
        &frag_name,
        type_name.to_string().clone(),
        selection_set,
    );

    // If the fragment root type is an interface, register interface typedefs so the
    // codegen template generates concrete subclasses (e.g. AnimalWidgetData$Dog).
    if let Some(interface_type) = global_ctx.schema_ctx.get_interface(type_name.as_ref()) {
        let possible_concretes = global_ctx
            .schema_ctx
            .get_concrete_implementors_of_interface(&interface_type.name);
        let iface_selection =
            InterfaceSelection::new(interface_type, obj_like.clone(), false, possible_concretes);
        fragment_ctx
            .typedefs_mut()
            .add_interface_selection(frag_name.clone(), iface_selection);
    }

    fragment_ctx.set_on_type(obj_like);
    Ok(())
}
