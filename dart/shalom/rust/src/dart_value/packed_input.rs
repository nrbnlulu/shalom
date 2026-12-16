use super::{Handle, Leaf, Scalar, Scope, checked};
use anyhow::{Result, anyhow, bail, ensure};
use serde::Deserialize;
use serde_json::Value;
use shalom_runtime::json_value::JsonInput;
use std::{cell::Cell, rc::Rc};

const CHUNK: usize = 128;
const CONTAINER: &str = "\0";

pub(crate) struct PackedInput {
    tree: Value,
    chunks: Vec<(Rc<Leaf>, Cell<u128>)>,
    // Kept for the write only. A JSON-valued scalar never retains this list.
    containers: Rc<Leaf>,
}

impl PackedInput {
    pub fn new(scope: &Scope<'_>, bytes: &[u8], values: Handle) -> Result<Self> {
        let mut decoder = serde_json::Deserializer::from_slice(bytes);
        // The Dart packer bounds nesting at 128, including inert markers at
        // the boundary. Its root and container headers consume extra depth.
        decoder.disable_recursion_limit();
        let tree = Value::deserialize(&mut decoder)?;
        decoder.end()?;
        let chunks = checked((scope.api.at)(values, 0))?;
        let count = (scope.api.length)(chunks);
        ensure!(count >= 0, "Invalid scalar chunks");
        let chunks = (0..count)
            .map(|index| {
                Ok((
                    scope.retain(checked((scope.api.at)(chunks, index))?)?,
                    Cell::new(0),
                ))
            })
            .collect::<Result<_>>()?;
        let containers = scope.retain(checked((scope.api.at)(values, 1))?)?;
        Ok(Self {
            tree,
            chunks,
            containers,
        })
    }

    pub fn cursor<'a>(&'a self, scope: &'a Scope<'a>) -> Cursor<'a> {
        Cursor {
            scope,
            input: self,
            node: &self.tree,
            typename: false,
        }
    }

    pub fn release_unselected(&self, scope: &Scope<'_>) {
        for (chunk, used) in &self.chunks {
            let mask = used.get();
            if mask != u128::MAX && Rc::strong_count(chunk) > 1 {
                (scope.api.prune)(chunk.local(), mask as u64, (mask >> 64) as u64);
            }
        }
    }
}

#[derive(Clone, Copy)]
pub(crate) struct Cursor<'a> {
    scope: &'a Scope<'a>,
    input: &'a PackedInput,
    node: &'a Value,
    typename: bool,
}

impl Cursor<'_> {
    fn slot(self, slot: usize) -> Result<Scalar> {
        let (chunk, used) = self
            .input
            .chunks
            .get(slot / CHUNK)
            .ok_or_else(|| anyhow!("Missing scalar chunk"))?;
        let index = slot % CHUNK;
        used.set(used.get() | (1 << index));
        Ok(Scalar::Dart(chunk.clone(), index as isize))
    }

    fn compound(self, index: i64) -> Result<Scalar> {
        let index = if index < 0 { -1 - index } else { index };
        let value = checked((self.scope.api.at)(
            self.input.containers.local(),
            index.try_into()?,
        ))?;
        let mut ok = 0;
        let value = checked((self.scope.api.freeze)(value, &mut ok))?;
        ensure!(ok == 1, "Not a JSON value");
        Ok(Scalar::Dart(self.scope.retain(value)?, -1))
    }
}

impl<'a> Cursor<'a> {
    fn tagged(self) -> Result<Option<(u8, usize, &'a str)>> {
        let Some(value) = self.node.as_str() else {
            return Ok(None);
        };
        let (&kind, _) = value
            .as_bytes()
            .split_first()
            .ok_or_else(|| anyhow!("Missing scalar tag"))?;
        let (slot, content) = value
            .get(1..)
            .and_then(|v| v.split_once(':'))
            .ok_or_else(|| anyhow!("Invalid scalar metadata"))?;
        Ok(Some((kind, slot.parse()?, content)))
    }
}

impl JsonInput for Cursor<'_> {
    type Scalar = Scalar;
    fn is_null(self) -> bool {
        self.node.is_null()
    }
    fn is_object(self) -> bool {
        self.node.is_object()
    }
    fn field(self, name: &str) -> Result<Option<Self>> {
        let found = self.node.get(name);
        if found.is_none()
            && self
                .node
                .get(CONTAINER)
                .and_then(Value::as_i64)
                .is_some_and(|i| i < 0)
        {
            bail!("expected concrete data, found observed fragment ref");
        }
        Ok(found.map(|node| Self {
            node,
            typename: name == "__typename",
            ..self
        }))
    }
    fn list_len(self) -> Result<Option<usize>> {
        Ok(self
            .node
            .as_array()
            .map(|list| list.len().saturating_sub(1)))
    }
    fn item(self, i: usize) -> Result<Self> {
        let node = self
            .node
            .get(i + 1)
            .ok_or_else(|| anyhow!("No packed list item at {i}"))?;
        Ok(Self {
            node,
            typename: false,
            ..self
        })
    }
    fn string(self) -> Result<Option<String>> {
        Ok(self
            .tagged()?
            .and_then(|(kind, _, text)| (kind == b's').then(|| text.to_owned())))
    }
    fn id(self) -> Result<Option<String>> {
        if self.node == &Value::Bool(true) {
            bail!("Invalid numeric entity id");
        }
        Ok(match self.tagged()? {
            Some((b's', _, text)) => Some(text.to_owned()),
            Some((b'u', _, _)) => bail!("Unsafe numeric entity id; send a quoted ID"),
            Some((b'n', _, text)) => {
                Some(serde_json::from_str::<serde_json::Number>(text)?.to_string())
            }
            _ => None,
        })
    }
    fn scalar(self) -> Result<Scalar> {
        match self.node {
            Value::Null | Value::Bool(true) => Ok(Scalar::Native(Value::Null)),
            Value::Number(slot) => self.slot(
                slot.as_u64()
                    .ok_or_else(|| anyhow!("Invalid scalar slot"))?
                    .try_into()?,
            ),
            Value::String(_) => {
                let (kind, slot, text) = self.tagged()?.expect("string node");
                if self.typename && kind == b's' {
                    Ok(Scalar::Native(Value::String(text.to_owned())))
                } else {
                    self.slot(slot)
                }
            }
            Value::Array(values) => self.compound(
                values
                    .first()
                    .and_then(Value::as_i64)
                    .ok_or_else(|| anyhow!("Missing list header"))?,
            ),
            Value::Object(fields) => self.compound(
                fields
                    .get(CONTAINER)
                    .and_then(Value::as_i64)
                    .ok_or_else(|| anyhow!("Missing object header"))?,
            ),
            Value::Bool(false) => bail!("Not a JSON value"),
        }
    }
}
