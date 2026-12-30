//! The browser host lends small indices for the duration of a synchronous
//! command. Retained leaves are real JS references to boxed Dart objects;
//! dropping the last Rc releases the Wasm externref, without a global ID map.
use anyhow::{Result, anyhow, bail};
use js_sys::{Array, Function};
use serde_json::Value;
use shalom_runtime::{
    cache::CacheValue,
    json_value::{JsonInput, JsonOutput, ShalomCacheValue},
    read_memo::KeepOutput,
};
use std::{cell::Cell, rc::Rc};
use wasm_bindgen::JsValue;

pub(super) type Handle = u32;
pub(super) type Callbacks = Function;
#[derive(Default, Debug)]
pub(super) struct Counts {
    pub live: Cell<usize>,
    pub peak: Cell<usize>,
}
#[derive(Debug)]
pub(super) struct Leaf {
    value: JsValue,
    host: Function,
    counts: Rc<Counts>,
}
impl Drop for Leaf {
    fn drop(&mut self) {
        self.counts.live.set(self.counts.live.get() - 1)
    }
}
#[derive(Clone, Debug)]
pub(super) enum Scalar {
    Native(Value),
    Dart(Rc<Leaf>),
}
fn call(host: &Function, op: &str, a: &JsValue, b: &JsValue) -> Result<JsValue> {
    host.call3(&JsValue::UNDEFINED, &JsValue::from_str(op), a, b)
        .map_err(|e| anyhow!("Dart cache callback {op} failed: {e:?}"))
}
impl PartialEq for Scalar {
    fn eq(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Native(a), Self::Native(b)) => a == b,
            (Self::Dart(a), Self::Dart(b)) => {
                Rc::ptr_eq(a, b)
                    || call(&a.host, "equal", &a.value, &b.value)
                        .ok()
                        .and_then(|v| v.as_bool())
                        .unwrap_or(false)
            }
            _ => false,
        }
    }
}
impl ShalomCacheValue for Scalar {
    type Input<'a> = Cursor<'a>;
    type Output<'a> = &'a Scope<'a>;
    fn from_json(v: Value) -> Self {
        Self::Native(v)
    }
    fn is_null(&self) -> bool {
        matches!(self, Self::Native(Value::Null))
    }
    fn string(&self) -> Option<String> {
        match self {
            Self::Native(Value::String(s)) => Some(s.clone()),
            _ => None,
        }
    }
    fn equals_json(&self, value: &Value) -> bool {
        match self {
            Self::Native(native) => native == value,
            Self::Dart(leaf) => serde_json::to_string(value)
                .ok()
                .and_then(|json| call(&leaf.host, "literal", &json.into(), &JsValue::NULL).ok())
                .and_then(|slot| call(&leaf.host, "retain", &slot, &JsValue::NULL).ok())
                .and_then(|other| call(&leaf.host, "equal", &leaf.value, &other).ok())
                .and_then(|equal| equal.as_bool())
                .unwrap_or(false),
        }
    }
}
pub(super) struct Scope<'a> {
    host: &'a Function,
    counts: &'a Rc<Counts>,
}
impl<'a> Scope<'a> {
    pub fn resolve_output(&self, value: Handle) -> Result<Handle> {
        Ok(value)
    }
    pub fn new(host: &'a Function, counts: &'a Rc<Counts>) -> Self {
        Self { host, counts }
    }
    fn leaf(&self, value: JsValue) -> Rc<Leaf> {
        let counts = self.counts.clone();
        let live = counts.live.get() + 1;
        counts.live.set(live);
        counts.peak.set(live.max(counts.peak.get()));
        Rc::new(Leaf {
            value,
            host: self.host.clone(),
            counts,
        })
    }
    pub fn input(&self, node: Handle) -> Cursor<'_> {
        Cursor {
            scope: self,
            node,
            typename: false,
        }
    }
    fn slot(&self, op: &str, a: JsValue, b: JsValue) -> Result<Handle> {
        let v = call(self.host, op, &a, &b)?;
        v.as_f64()
            .filter(|n| *n >= 0.)
            .map(|n| n as u32)
            .ok_or_else(|| anyhow!("Invalid {op} result"))
    }
    pub fn inspect(&self, v: &CacheValue<Scalar>) -> Result<Handle> {
        match v {
            CacheValue::Scalar(s) => self.scalar(s),
            CacheValue::Ref(k) => self.json(serde_json::json!({"__ref":k})),
            CacheValue::List(a) => {
                self.list(a.iter().map(|v| self.inspect(v)).collect::<Result<_>>()?)
            }
            CacheValue::Object(m) => self.object(
                m.iter()
                    .map(|(k, v)| Ok((k.clone(), self.inspect(v)?)))
                    .collect::<Result<_>>()?,
            ),
        }
    }
}
#[derive(Clone, Copy)]
pub(super) struct Cursor<'a> {
    scope: &'a Scope<'a>,
    node: Handle,
    typename: bool,
}
impl Cursor<'_> {
    fn get(&self, op: &str) -> Result<JsValue> {
        call(self.scope.host, op, &self.node.into(), &JsValue::NULL)
    }
}
impl JsonInput for Cursor<'_> {
    type Scalar = Scalar;
    fn is_null(self) -> bool {
        self.node == 0
    }
    fn is_object(self) -> bool {
        self.get("isMap")
            .ok()
            .and_then(|v| v.as_bool())
            .unwrap_or(false)
    }
    fn field(self, name: &str) -> Result<Option<Self>> {
        let id = call(self.scope.host, "field", &self.node.into(), &name.into())?
            .as_f64()
            .ok_or_else(|| anyhow!("Invalid field"))? as i64;
        match id {
            -1 => Ok(None),
            -2 => bail!("expected concrete data, found observed fragment ref"),
            _ => Ok(Some(Self {
                node: id.try_into()?,
                typename: name == "__typename",
                ..self
            })),
        }
    }
    fn list_len(self) -> Result<Option<usize>> {
        Ok(self.get("length")?.as_f64().map(|n| n as usize))
    }
    fn item(self, i: usize) -> Result<Self> {
        Ok(Self {
            node: self.scope.slot("at", self.node.into(), (i as u32).into())?,
            typename: false,
            ..self
        })
    }
    fn string(self) -> Result<Option<String>> {
        Ok(self.get("string")?.as_string())
    }
    fn id(self) -> Result<Option<String>> {
        Ok(self.get("id")?.as_string())
    }
    fn scalar(self) -> Result<Scalar> {
        if self.typename
            && let Some(s) = self.string()?
        {
            return Ok(Scalar::Native(Value::String(s)));
        }
        let value = self.get("retain")?;
        if value.is_null() {
            return Ok(Scalar::Native(Value::Null));
        }
        Ok(Scalar::Dart(self.scope.leaf(value)))
    }
}
impl JsonOutput<Scalar> for &Scope<'_> {
    type Value = Handle;
    fn scalar(&self, s: &Scalar) -> Result<Handle> {
        match s {
            Scalar::Native(v) => self.json(v.clone()),
            Scalar::Dart(v) => self.slot("local", v.value.clone(), JsValue::NULL),
        }
    }
    fn json(&self, v: Value) -> Result<Handle> {
        self.slot("literal", serde_json::to_string(&v)?.into(), JsValue::NULL)
    }
    fn list(&self, items: Vec<Handle>) -> Result<Handle> {
        let a = Array::new();
        for i in items {
            a.push(&i.into());
        }
        self.slot("list", a.into(), JsValue::NULL)
    }
    fn object(&self, items: Vec<(String, Handle)>) -> Result<Handle> {
        let a = Array::new();
        for (k, i) in items {
            a.push(&k.into());
            a.push(&i.into());
        }
        self.slot("map", a.into(), JsValue::NULL)
    }
}
impl KeepOutput<Scalar> for &Scope<'_> {
    type Kept = Rc<Leaf>;
    fn keep(&self, value: Handle) -> Result<(Handle, Option<Rc<Leaf>>)> {
        // "keep" freezes and boxes the value behind a slot, if it can.
        let boxed = call(self.host, "keep", &value.into(), &JsValue::NULL)?;
        if boxed.is_null() || boxed.is_undefined() {
            return Ok((value, None));
        }
        let kept = self.leaf(boxed);
        Ok((self.restore(&kept)?, Some(kept)))
    }
    fn restore(&self, kept: &Rc<Leaf>) -> Result<Handle> {
        self.slot("local", kept.value.clone(), JsValue::NULL)
    }
}
