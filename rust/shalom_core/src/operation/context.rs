use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::rc::Rc;
use std::sync::Arc;

use serde::Serialize;
use serde::ser::SerializeSeq;

use super::fragments::SharedFragmentContext;
use super::types::{
    FieldSelection, FullPathName, OperationType, SharedInterfaceSelection, SharedUnionSelection,
};
use crate::operation::fragments::{FragName, SharedInlineFrag};
use crate::operation::types::{
    MultiTypeSelection, ObjectLikeCommon, SelectionKind, SharedListSelection, SharedObjectSelection,
};
use crate::schema::{context::SharedSchemaContext, types::InputFieldDefinition};
pub type OperationVariable = InputFieldDefinition;

fn _used_frags_serialize_names_only<S: serde::Serializer>(
    x: &HashMap<String, SharedFragmentContext>,
    s: S,
) -> Result<S::Ok, S::Error> {
    let out = x.keys().collect::<Vec<_>>();
    let mut seq = s.serialize_seq(Some(out.len()))?;
    for frag_name in out {
        seq.serialize_element(frag_name)?;
    }
    seq.end()
}

#[derive(Debug, Serialize)]
pub struct TypeDefs {
    /// all selections
    pub selections: HashMap<FullPathName, FieldSelection>,
    /// all object selections in this executable
    pub objects: HashMap<FullPathName, SharedObjectSelection>,
    /// all interface selections in this executable
    pub interfaces: HashMap<FullPathName, SharedInterfaceSelection>,
    /// all list selections in this executable
    pub lists: HashMap<FullPathName, SharedListSelection>,
    /// all union types that was selected in this executable
    pub unions: HashMap<FullPathName, SharedUnionSelection>,
    /// all inline fragments in this executable
    pub used_inline_frags: HashMap<FullPathName, SharedInlineFrag>,
    /// all fragments (not flattened) used in this executable
    #[serde(serialize_with = "_used_frags_serialize_names_only")]
    used_fragments: HashMap<String, SharedFragmentContext>,
}

impl TypeDefs {
    pub fn new() -> Self {
        TypeDefs {
            selections: HashMap::new(),
            objects: HashMap::new(),
            unions: HashMap::new(),
            interfaces: HashMap::new(),
            lists: HashMap::new(),
            used_inline_frags: HashMap::new(),
            used_fragments: HashMap::new(),
        }
    }

    pub fn add_object_selection(&mut self, name: String, selection: SharedObjectSelection) {
        self.objects.entry(name.clone()).or_insert(selection);
    }

    pub fn get_object_selection(&self, name: &FullPathName) -> Option<&SharedObjectSelection> {
        self.objects.get(name)
    }

    pub fn add_union_selection(&mut self, name: String, selection: SharedUnionSelection) {
        self.unions.entry(name.clone()).or_insert(selection);
    }

    pub fn get_union_selection(&self, name: &FullPathName) -> Option<&SharedUnionSelection> {
        self.unions.get(name)
    }
    /// iface or union
    pub fn get_multitype_selection(
        &self,
        name: &FullPathName,
    ) -> Option<Rc<dyn MultiTypeSelection>> {
        self.get_union_selection(name)
            .map(|u| u.clone() as Rc<dyn MultiTypeSelection>)
            .or_else(|| {
                self.get_interface_selection(name)
                    .map(|i| i.clone() as Rc<dyn MultiTypeSelection>)
            })
    }

    pub fn add_interface_selection(&mut self, name: String, selection: SharedInterfaceSelection) {
        self.interfaces.entry(name.clone()).or_insert(selection);
    }
    pub fn get_interface_selection(
        &self,
        name: &FullPathName,
    ) -> Option<&SharedInterfaceSelection> {
        self.interfaces.get(name)
    }

    pub fn add_list_selection(&mut self, name: String, selection: SharedListSelection) {
        self.lists.entry(name.clone()).or_insert(selection);
    }
    pub fn get_list_selection(&self, name: &FullPathName) -> Option<&SharedListSelection> {
        self.lists.get(name)
    }

    pub fn add_used_inline_frag(&mut self, path_name: FullPathName, frag: SharedInlineFrag) {
        self.used_inline_frags.insert(path_name, frag);
    }
    pub fn get_used_inline_frags(&self) -> &HashMap<FullPathName, SharedInlineFrag> {
        &self.used_inline_frags
    }

    pub fn add_used_fragment(&mut self, frag: SharedFragmentContext) {
        self.used_fragments.insert(frag.name.clone(), frag);
    }
    pub fn get_used_fragments(&self) -> &HashMap<FragName, SharedFragmentContext> {
        &self.used_fragments
    }
    pub fn get_used_fragment(&self, name: &str) -> Option<&SharedFragmentContext> {
        self.used_fragments.get(name)
    }

    pub fn flatten_used_fragments(&self) -> Vec<SharedFragmentContext> {
        let mut visited = HashSet::new();
        let mut result = Vec::new();
        fn collect_fragments_recursive<'a, T: Iterator<Item = &'a SharedFragmentContext>>(
            fragments: T,
            visited: &mut HashSet<String>,
            result: &mut Vec<SharedFragmentContext>,
        ) {
            for frag in fragments {
                let frag_name = frag.name.clone();
                if visited.insert(frag_name) {
                    // First collect nested fragments
                    collect_fragments_recursive(
                        frag.typedefs.used_fragments.values(),
                        visited,
                        result,
                    );
                    // Then add this fragment
                    result.push(frag.clone());
                }
            }
        }
        collect_fragments_recursive(self.used_fragments.values(), &mut visited, &mut result);
        result
    }
}

impl Default for TypeDefs {
    fn default() -> Self {
        Self::new()
    }
}

#[derive(Debug, Serialize)]
pub struct OperationContext {
    #[serde(skip_serializing)]
    #[allow(unused)]
    schema: SharedSchemaContext,
    operation_name: String,
    pub file_path: PathBuf,
    pub query: String,
    /// Operation text for runtime registration, with `__typename`/`id`
    /// auto-injection and internal spread directives such as `@unwrap` intact.
    /// Contains no fragment definitions or root `@observe` directive.
    /// Use `query` for transport: its operation and fragments are network-safe.
    pub op_sdl: String,
    variables: HashMap<String, OperationVariable>,
    /// The declared default of each variable that has one, as JSON.
    #[serde(skip_serializing)]
    variable_defaults: serde_json::Map<String, serde_json::Value>,
    pub typedefs: TypeDefs,
    root_type: Option<ObjectLikeCommon>,
    op_ty: OperationType,
    observe: bool,
    pub updateable: bool,
}

unsafe impl Send for OperationContext {}
unsafe impl Sync for OperationContext {}

impl OperationContext {
    pub fn new(
        schema: SharedSchemaContext,
        operation_name: String,
        query: String,
        op_sdl: String,
        file_path: PathBuf,
        op_ty: OperationType,
        observe: bool,
    ) -> Self {
        OperationContext {
            schema,
            operation_name,
            file_path,
            query,
            op_sdl,
            variables: HashMap::new(),
            variable_defaults: serde_json::Map::new(),
            typedefs: TypeDefs::new(),
            root_type: None,
            op_ty,
            observe,
            updateable: false,
        }
    }
    pub fn get_operation_name(&self) -> &str {
        &self.operation_name
    }
    pub fn op_type(&self) -> OperationType {
        self.op_ty
    }
    pub fn is_observe(&self) -> bool {
        self.observe
    }
    pub fn has_variables(&self) -> bool {
        !self.variables.is_empty()
    }

    pub fn set_root_type(&mut self, root_type: ObjectLikeCommon) {
        self.root_type = Some(root_type);
    }

    pub fn add_variable(&mut self, name: String, variable: OperationVariable) {
        if let Some(default) = &variable.default_value
            && !self.variables.contains_key(&name)
        {
            let default = serde_json::from_str(&default.to_string()).unwrap_or_default();
            self.variable_defaults.insert(name.clone(), default);
        }
        self.variables.entry(name).or_insert(variable);
    }
    pub fn get_variable(&self, name: &str) -> Option<&OperationVariable> {
        self.variables.get(name)
    }
    pub fn variables(&self) -> &HashMap<String, OperationVariable> {
        &self.variables
    }
    /// What the server uses for a variable that a request omits. A field
    /// argument bound to such a variable is cached under this value.
    pub fn variable_defaults(&self) -> &serde_json::Map<String, serde_json::Value> {
        &self.variable_defaults
    }
}

pub type SharedOpCtx = Arc<OperationContext>;

// Trait to abstract over OperationContext and FragmentContext
pub trait ExecutableContext: Send + Sync + 'static {
    fn name(&self) -> &str;
    fn get_variable(&self, name: &str) -> Option<&crate::operation::context::OperationVariable>;
    fn has_variables(&self) -> bool;
    fn typedefs(&self) -> &TypeDefs;
    fn typedefs_mut(&mut self) -> &mut TypeDefs;
    fn get_root(&self) -> &ObjectLikeCommon;

    fn get_selection(&self, name: &String) -> Option<&FieldSelection> {
        let td = self.typedefs();
        td.selections.get(name)
    }

    fn add_selection(&mut self, name: String, selection: FieldSelection) {
        let td = self.typedefs_mut();
        let name_clone = name.clone();
        match &selection.kind {
            SelectionKind::Interface(iface) => td.add_interface_selection(name, iface.clone()),
            SelectionKind::Object(obj) => td.add_object_selection(name, obj.clone()),
            SelectionKind::List(list) => td.add_list_selection(name, list.clone()),
            SelectionKind::Union(union) => td.add_union_selection(name, union.clone()),
            // other selection kinds shouldn't be available globally.
            _ => (),
        }
        td.selections.insert(name_clone, selection);
    }

    fn get_selection_strict(&self, name: &String) -> &FieldSelection {
        self.get_selection(name).unwrap_or_else(|| {
            panic!("selection for {name} not found neither in this context nor in its fragments")
        })
    }
}

impl ExecutableContext for OperationContext {
    fn name(&self) -> &str {
        self.get_operation_name()
    }
    fn has_variables(&self) -> bool {
        self.has_variables()
    }
    fn typedefs(&self) -> &TypeDefs {
        &self.typedefs
    }
    fn typedefs_mut(&mut self) -> &mut TypeDefs {
        &mut self.typedefs
    }
    fn get_variable(&self, name: &str) -> Option<&crate::operation::context::OperationVariable> {
        self.get_variable(name)
    }
    fn get_root(&self) -> &ObjectLikeCommon {
        self.root_type.as_ref().unwrap()
    }
}
