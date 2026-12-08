use std::fmt::Debug;

use serde_json::{Map, Value};

/// A leaf in the normalized cache, including JSON-valued custom scalars.
pub trait CacheScalar: Debug + Clone + PartialEq {
    fn from_json(value: Value) -> Self;
    fn is_null(&self) -> bool;
    fn string(&self) -> Option<String>;
    fn is_scalar_list(&self) -> bool {
        false
    }

    fn same_list_item(&self, other: &Self) -> bool {
        self == other
    }
}

impl CacheScalar for Value {
    fn from_json(value: Value) -> Self {
        value
    }

    fn is_null(&self) -> bool {
        self.is_null()
    }

    fn string(&self) -> Option<String> {
        self.as_str().map(str::to_owned)
    }

    fn same_list_item(&self, other: &Self) -> bool {
        match (self, other) {
            (Value::Array(left), Value::Array(right)) => {
                left.len() == right.len()
                    && left
                        .iter()
                        .zip(right)
                        .all(|(left, right)| left.same_list_item(right))
            }
            (Value::Object(left), Value::Object(right)) => {
                left.len() == right.len()
                    && left
                        .iter()
                        .zip(right)
                        .all(|((left_key, left), (right_key, right))| {
                            left_key == right_key && left.same_list_item(right)
                        })
            }
            (Value::Number(left), Value::Number(right)) if left.is_f64() && right.is_f64() => {
                left.as_f64().map(f64::to_bits) == right.as_f64().map(f64::to_bits)
            }
            _ => self == other,
        }
    }
}

/// Read a response in its original representation. Child cursors borrow the
/// source; the normalizer retains only the selected leaves it writes.
pub trait JsonInput: Copy {
    type Scalar: CacheScalar;

    fn is_null(self) -> bool;
    fn is_object(self) -> bool;
    fn field(self, name: &str) -> anyhow::Result<Option<Self>>;
    fn list_len(self) -> anyhow::Result<Option<usize>>;
    fn item(self, index: usize) -> anyhow::Result<Self>;
    fn scalar(self) -> anyhow::Result<Self::Scalar>;
    fn scalar_for_write(self, _previous: Option<&Self::Scalar>) -> anyhow::Result<Self::Scalar> {
        self.scalar()
    }
    /// Return an immutable list with no null items, or use ordinary list
    /// normalization (which records the paths of missing non-null items).
    fn scalar_list(self, _previous: Option<&Self::Scalar>) -> anyhow::Result<Option<Self::Scalar>> {
        Ok(None)
    }
    fn string(self) -> anyhow::Result<Option<String>>;
    fn id(self) -> anyhow::Result<Option<String>>;
}

impl JsonInput for &Value {
    type Scalar = Value;

    fn is_null(self) -> bool {
        Value::is_null(self)
    }

    fn is_object(self) -> bool {
        Value::is_object(self)
    }

    fn field(self, name: &str) -> anyhow::Result<Option<Self>> {
        Ok(self.get(name))
    }

    fn list_len(self) -> anyhow::Result<Option<usize>> {
        Ok(self.as_array().map(Vec::len))
    }

    fn item(self, index: usize) -> anyhow::Result<Self> {
        self.get(index)
            .ok_or_else(|| anyhow::anyhow!("No JSON list item at {index}"))
    }

    fn scalar(self) -> anyhow::Result<Value> {
        Ok(self.clone())
    }

    fn string(self) -> anyhow::Result<Option<String>> {
        Ok(CacheScalar::string(self))
    }

    fn id(self) -> anyhow::Result<Option<String>> {
        Ok(match self {
            Value::String(value) => Some(value.clone()),
            Value::Number(value) => Some(value.to_string()),
            _ => None,
        })
    }
}

/// Construct result containers directly in the requested representation.
pub trait JsonOutput<S: CacheScalar> {
    type Value;

    fn scalar(&self, value: &S) -> anyhow::Result<Self::Value>;
    fn object(&self, fields: Vec<(String, Self::Value)>) -> anyhow::Result<Self::Value>;
    fn list(&self, items: Vec<Self::Value>) -> anyhow::Result<Self::Value>;

    fn json(&self, value: Value) -> anyhow::Result<Self::Value> {
        self.scalar(&S::from_json(value))
    }
}

pub struct SerdeOutput;

impl JsonOutput<Value> for SerdeOutput {
    type Value = Value;

    fn scalar(&self, value: &Value) -> anyhow::Result<Value> {
        Ok(value.clone())
    }

    fn object(&self, fields: Vec<(String, Value)>) -> anyhow::Result<Value> {
        Ok(Value::Object(fields.into_iter().collect::<Map<_, _>>()))
    }

    fn list(&self, items: Vec<Value>) -> anyhow::Result<Value> {
        Ok(Value::Array(items))
    }
}
