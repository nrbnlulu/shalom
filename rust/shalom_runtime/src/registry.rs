//! Schema and operation registry for caller-owned caches. Does not allocate a
//! secondary serde cache, start a transport, or schedule a background sweep.
use crate::{
    cache::NormalizedCache,
    read::CacheReader,
    selection::{resolve_object_selections, selection_cache_key},
};
use parking_lot::Mutex;
use serde_json::{Map, Value};
use shalom_core::{
    context::{ShalomGlobalContext, SharedShalomGlobalContext},
    entrypoint::{parse_document, parse_schema, register_fragments_from_document},
    operation::{
        context::{ExecutableContext, SharedOpCtx},
        fragments::SharedFragmentContext,
    },
};
use std::{
    collections::HashSet,
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
};
#[derive(Clone)]
pub struct CacheRegistry {
    ctx: Arc<Mutex<SharedShalomGlobalContext>>,
    pub(crate) cache_generation: Arc<AtomicU64>,
}
impl CacheRegistry {
    pub fn from_schema(sdl: &str) -> anyhow::Result<Self> {
        Ok(Self::new(ShalomGlobalContext::new(
            parse_schema(sdl)?,
            Default::default(),
            PathBuf::from("schema.graphql"),
        )))
    }
    pub(crate) fn new(ctx: SharedShalomGlobalContext) -> Self {
        Self {
            ctx: Arc::new(Mutex::new(ctx)),
            cache_generation: Arc::default(),
        }
    }
    pub(crate) fn global_ctx(&self) -> SharedShalomGlobalContext {
        self.ctx.lock().clone()
    }
    pub(crate) fn replace_global_ctx(&self, ctx: SharedShalomGlobalContext) {
        *self.ctx.lock() = ctx;
        self.advance_generation();
    }
    pub(crate) fn advance_generation(&self) {
        self.cache_generation.fetch_add(1, Ordering::Relaxed);
    }
    pub fn cache_generation(&self) -> u64 {
        self.cache_generation.load(Ordering::Relaxed)
    }
    /// Pre-register an operation SDL by name. Must be called before `request`.
    pub fn register_operation(&self, document: &str) -> anyhow::Result<SharedOpCtx> {
        let path = PathBuf::from("registered.graphql");
        let replaced_fragment = self.register_document_fragments(document, &path)?;
        let operations = parse_document(&self.global_ctx(), document, &path)?;
        if operations.is_empty() {
            return Err(anyhow::anyhow!("no operations found in document"));
        }
        let is_overwrite = operations
            .keys()
            .any(|name| self.global_ctx().operation_exists(name));
        let mut result = None;
        for (name, op_ctx) in &operations {
            self.global_ctx()
                .register_operations(std::iter::once((name.clone(), op_ctx.clone())).collect());
            result = Some(op_ctx.clone());
        }
        if is_overwrite && !replaced_fragment {
            self.advance_generation();
        }
        result.ok_or_else(|| anyhow::anyhow!("no operations registered"))
    }

    /// Pre-register a fragment SDL by name. Must be called before `observe_fragment`.
    pub fn register_fragment(&self, document: &str) -> anyhow::Result<()> {
        let path = PathBuf::from("registered_fragment.graphql");
        self.register_document_fragments(document, &path)
            .map(|_| ())
    }

    fn register_document_fragments(&self, document: &str, path: &PathBuf) -> anyhow::Result<bool> {
        let ctx = self.global_ctx();
        let fragments = ctx.fragments();
        let registration = register_fragments_from_document(&ctx, document, path, true);
        let replaced_fragment = fragments.into_iter().any(|(name, old)| {
            ctx.get_fragment(&name)
                .is_some_and(|new| !Arc::ptr_eq(&old, &new))
        });
        if replaced_fragment {
            self.advance_generation();
        }
        // A later definition can fail after earlier replacements were installed.
        registration?;
        Ok(replaced_fragment)
    }

    /// Replace the GraphQL schema with a freshly parsed one.
    ///
    /// Clears all registered operations and fragments (they will be re-registered
    /// by the hot-reload `registerShalomDefinitions` call that follows) and
    /// invalidates the cache so widgets restart with fresh data.
    pub fn reload_schema(&self, schema_sdl: &str) -> anyhow::Result<()> {
        let new_schema_ctx = parse_schema(schema_sdl)?;
        let config = shalom_core::shalom_config::ShalomConfig::default();
        let new_global_ctx = shalom_core::context::ShalomGlobalContext::new(
            new_schema_ctx,
            config,
            std::path::PathBuf::from("schema.graphql"),
        );
        self.replace_global_ctx(new_global_ctx);
        Ok(())
    }

    /// Read a caller-owned cache using this runtime's registered operation.
    /// The caller controls the lifetime and threading of its scalar storage.
    pub fn read_operation_from_cache<'a, S: crate::json_value::ShalomCacheValue + 'a>(
        &self,
        cache: &NormalizedCache<S>,
        op_name: &str,
        anchor: Option<&str>,
        variables: Option<&Map<String, Value>>,
        output: S::Output<'a>,
        plans: &crate::selection::SelectionPlans,
    ) -> anyhow::Result<
        crate::read::ReadResult<<S::Output<'a> as crate::json_value::JsonOutput<S>>::Value>,
    > {
        plans.bind_registry(&self.cache_generation);
        let reader = CacheReader::with_output(self.global_ctx(), cache, variables, output);
        let mut result = match anchor {
            Some(key) => {
                reader.read_fragment_with_plans(&self.fragment_by_name(op_name)?, key, plans)
            }
            None => reader.read_operation_with_plans(&self.operation_by_name(op_name)?, plans),
        }?;
        cache.include_entity_dependencies(&mut result.used_refs);
        cache.include_entity_dependencies(&mut result.missing_refs);
        Ok(result)
    }

    /// [`Self::read_operation_from_cache`] for a watcher that reads the same
    /// target repeatedly: unchanged list entities come from [memo].
    #[allow(clippy::too_many_arguments)]
    pub fn read_operation_reusing<'a, S, O>(
        &self,
        cache: &NormalizedCache<S>,
        op_name: &str,
        anchor: Option<&str>,
        variables: Option<&Map<String, Value>>,
        output: O,
        plans: &crate::selection::SelectionPlans,
        memo: &mut crate::read_memo::ReadMemo<O::Kept>,
    ) -> anyhow::Result<crate::read::ReadResult<O::Value>>
    where
        S: crate::json_value::ShalomCacheValue + 'a,
        O: crate::read_memo::KeepOutput<S>,
    {
        plans.bind_registry(&self.cache_generation);
        let reader = CacheReader::with_output(self.global_ctx(), cache, variables, output);
        let mut result = match anchor {
            Some(key) => {
                reader.read_fragment_with_memo(&self.fragment_by_name(op_name)?, key, plans, memo)
            }
            None => reader.read_operation_with_memo(&self.operation_by_name(op_name)?, plans, memo),
        }?;
        cache.include_entity_dependencies(&mut result.used_refs);
        cache.include_entity_dependencies(&mut result.missing_refs);
        Ok(result)
    }

    /// Normalize into a caller-owned cache without building a response tree.
    pub fn write_operation_to_cache<'a, S: crate::json_value::ShalomCacheValue + 'a>(
        &self,
        cache: &mut NormalizedCache<S>,
        op_name: &str,
        anchor: Option<&str>,
        variables: Option<&Map<String, Value>>,
        input: S::Input<'a>,
        plans: &crate::selection::SelectionPlans,
    ) -> anyhow::Result<HashSet<String>> {
        plans.bind_registry(&self.cache_generation);
        let ctx = self.global_ctx();
        let (root, selections) = if let Some(key) = anchor {
            let fragment = self.fragment_by_name(op_name)?;
            (key, resolve_object_selections(fragment.get_root(), &ctx))
        } else {
            let op = self.operation_by_name(op_name)?;
            (
                crate::normalization::operation_root(&op),
                resolve_object_selections(op.get_root(), &ctx),
            )
        };
        crate::normalization::Normalizer::write_input(
            ctx, cache, variables, root, selections, input, plans,
        )
    }

    /// Upsert one identified object and append its reference, if absent, to
    /// the selected query list. `None` means the target was absent or null.
    #[allow(clippy::too_many_arguments)]
    pub fn upsert_list_item<'a, S: crate::json_value::ShalomCacheValue + 'a>(
        &self,
        cache: &mut NormalizedCache<S>,
        name: &str,
        path: &[String],
        parent_id: Option<&str>,
        variables: Option<&Map<String, Value>>,
        input: S::Input<'a>,
        plans: &crate::selection::SelectionPlans,
    ) -> anyhow::Result<Option<HashSet<String>>> {
        use shalom_core::operation::types::{FieldSelection, OperationType, SelectionKind};

        plans.bind_registry(&self.cache_generation);
        let ctx = self.global_ctx();
        let op = self.operation_by_name(name)?;
        anyhow::ensure!(
            matches!(op.op_type(), OperationType::Query),
            "expected a query"
        );
        let (field, ancestors) = path
            .split_last()
            .ok_or_else(|| anyhow::anyhow!("empty list path"))?;
        anyhow::ensure!(
            ancestors.is_empty() == parent_id.is_none(),
            "provide a parent ID only for a nested list"
        );
        let select = |selections: Vec<FieldSelection>, name: &str| {
            selections
                .into_iter()
                .find(|s| s.self_selection_name() == name)
                .ok_or_else(|| anyhow::anyhow!("{name} is not selected at this path"))
        };
        let mut selections = resolve_object_selections(op.get_root(), &ctx);
        let mut parent_type = None;
        for field in ancestors {
            let selected = select(selections, field)?;
            let mut kind = &selected.kind;
            while let SelectionKind::List(list) = kind {
                kind = &list.of_kind;
            }
            let SelectionKind::Object(object) = kind else {
                anyhow::bail!("{field} is not a concrete object");
            };
            parent_type = Some(object.common.schema_typename.clone());
            selections = resolve_object_selections(&object.common, &ctx);
        }
        let selected = select(selections, field)?;
        let SelectionKind::List(list) = &selected.kind else {
            anyhow::bail!("{field} is not a list");
        };
        let parent = match parent_type.zip(parent_id) {
            Some((typename, id)) => format!("{typename}:{id}"),
            None => crate::normalization::operation_root(&op).to_owned(),
        };
        let key = selection_cache_key(&selected, variables);
        crate::normalization::Normalizer::upsert_list_item(
            ctx,
            cache,
            variables,
            &parent,
            key,
            &list.of_kind,
            input,
            plans,
        )
    }

    /// The `@connection` field of a registered query and its edge selection.
    fn connection_selection(
        &self,
        name: &str,
    ) -> anyhow::Result<(
        shalom_core::operation::types::FieldSelection,
        shalom_core::operation::types::SelectionKind,
    )> {
        use shalom_core::operation::types::SelectionKind;

        let ctx = self.global_ctx();
        let op = self.operation_by_name(name)?;
        let selection = resolve_object_selections(op.get_root(), &ctx)
            .into_iter()
            .find(|selection| selection.connection)
            .ok_or_else(|| anyhow::anyhow!("operation '{name}' has no @connection field"))?;
        let edges = match &selection.kind {
            SelectionKind::Object(connection) => {
                resolve_object_selections(&connection.common, &ctx)
                    .into_iter()
                    .find(|field| field.schema_field_name() == crate::connection::EDGES)
            }
            _ => None,
        };
        match edges.map(|edges| edges.kind) {
            Some(SelectionKind::List(edges)) => Ok((selection, edges.of_kind.clone())),
            _ => anyhow::bail!("operation '{name}' does not select connection edges"),
        }
    }

    /// The cache key of the list that `variables` select. Variables that only
    /// page through a list do not change it.
    pub fn connection_list_key(
        &self,
        name: &str,
        variables: Option<&Map<String, Value>>,
    ) -> anyhow::Result<String> {
        let (selection, _) = self.connection_selection(name)?;
        Ok(selection_cache_key(&selection, variables))
    }

    /// The stored `pageInfo` of a query's connection. `None` until a first
    /// page is loaded.
    pub fn connection_page_info<'c, S: crate::json_value::ShalomCacheValue>(
        &self,
        cache: &'c NormalizedCache<S>,
        name: &str,
        variables: Option<&Map<String, Value>>,
    ) -> anyhow::Result<Option<&'c crate::cache::CacheValue<S>>> {
        let (selection, _) = self.connection_selection(name)?;
        let key = selection_cache_key(&selection, variables);
        Ok(cache
            .get("ROOT_QUERY")
            .and_then(|root| root.get(&key))
            .and_then(crate::connection::page_info))
    }

    /// Insert one edge into a loaded connection, at the start unless `at_end`.
    /// An edge whose node is already listed is updated where it is. `None`
    /// means the connection is not loaded.
    pub fn insert_connection_edge<'a, S: crate::json_value::ShalomCacheValue + 'a>(
        &self,
        cache: &mut NormalizedCache<S>,
        name: &str,
        variables: Option<&Map<String, Value>>,
        input: S::Input<'a>,
        at_end: bool,
        plans: &crate::selection::SelectionPlans,
    ) -> anyhow::Result<Option<HashSet<String>>> {
        plans.bind_registry(&self.cache_generation);
        let (selection, edge) = self.connection_selection(name)?;
        crate::normalization::Normalizer::insert_connection_edge(
            self.global_ctx(),
            cache,
            variables,
            "ROOT_QUERY",
            selection_cache_key(&selection, variables),
            &edge,
            input,
            at_end,
            plans,
        )
    }

    /// Remove the edge of the node with `id` from one loaded connection and
    /// keep the entity. Returns the changed cache paths, empty if not listed.
    pub fn remove_connection_node<S: crate::json_value::ShalomCacheValue>(
        &self,
        cache: &mut NormalizedCache<S>,
        name: &str,
        variables: Option<&Map<String, Value>>,
        id: &str,
    ) -> anyhow::Result<HashSet<String>> {
        let (selection, _) = self.connection_selection(name)?;
        Ok(cache.remove_connection_edges(
            "ROOT_QUERY",
            &selection_cache_key(&selection, variables),
            |node| node.split_once(':').is_some_and(|(_, node)| node == id),
        ))
    }

    /// Normalize one absolute list window into an unpublished staging cache.
    pub fn write_operation_window<'a, S: crate::json_value::ShalomCacheValue + 'a>(
        &self,
        cache: &mut NormalizedCache<S>,
        name: &str,
        variables: Option<&Map<String, Value>>,
        input: S::Input<'a>,
        range: std::ops::Range<usize>,
        plans: &crate::selection::SelectionPlans,
    ) -> anyhow::Result<HashSet<String>> {
        plans.bind_registry(&self.cache_generation);
        crate::normalization::Normalizer::write_window(
            self.global_ctx(),
            cache,
            variables,
            &self.operation_by_name(name)?,
            input,
            range,
            plans,
        )
    }

    /// Look up a pre-registered (or remembered) operation by name.
    pub fn operation_by_name(&self, name: &str) -> anyhow::Result<SharedOpCtx> {
        self.global_ctx().get_operation(name).ok_or_else(|| {
            anyhow::anyhow!("operation '{name}' not registered — call registerOperation first")
        })
    }

    pub fn evict_from_cache<S: crate::json_value::ShalomCacheValue>(
        &self,
        cache: &mut NormalizedCache<S>,
        name: &str,
        variables: Option<&Map<String, Value>>,
    ) -> anyhow::Result<HashSet<String>> {
        let op = self.operation_by_name(name)?;
        let root = crate::normalization::operation_root(&op);
        let mut changed = HashSet::new();
        if let Some(record) = cache.get_mut(root) {
            for selection in resolve_object_selections(op.get_root(), &self.global_ctx()) {
                let name = selection.schema_field_name();
                if name != "__typename" {
                    let key = selection_cache_key(&selection, variables);
                    if record.remove(&key).is_some() {
                        changed.insert(format!("{root}.{key}"));
                    }
                }
            }
        }
        Ok(changed)
    }

    pub(crate) fn fragment_by_name(&self, name: &str) -> anyhow::Result<SharedFragmentContext> {
        self.global_ctx()
            .get_fragment(name)
            .ok_or_else(|| anyhow::anyhow!("fragment '{name}' not registered"))
    }
}
