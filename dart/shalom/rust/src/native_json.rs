//! Experimental Dart Handle interop. Handles never leave the FFI call's
//! isolate thread or automatic API scope.
use std::ffi::{CStr, c_char, c_int, c_void};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::slice;
use std::sync::OnceLock;

use anyhow::{Result, anyhow, bail, ensure};
use flutter_rust_bridge::for_generated::{Lockable, RustAutoOpaqueInner};
use serde_json::{Map, Number, Value};

use crate::api::runtime::RuntimeHandle;
use crate::frb_generated::{MoiArc, MoiArcValue, RustOpaqueMoi};

#[cfg(feature = "retained-dart-json")]
mod retained;

flutter_rust_bridge::frb_generated_rust_opaque_dart2rust!();

type Handle = *mut c_void;
type MapFactory = extern "C" fn(Handle) -> Handle;

// Layout from the SDK's runtime/include/internal/dart_api_dl_impl.h.
#[repr(C)]
struct ApiTable {
    major: c_int,
    minor: c_int,
    entries: *const ApiEntry,
}

#[repr(C)]
struct ApiEntry {
    name: *const c_char,
    function: *const c_void,
}

macro_rules! dart_api {
    ($($(#[$attr:meta])* $name:ident($($arg:ty),*) -> $ret:ty;)*) => {
        #[derive(Debug)]
        #[allow(non_snake_case)]
        struct DartApi {
            $($(#[$attr])* $name: unsafe extern "C" fn($($arg),*) -> $ret,)*
        }

        impl DartApi {
            unsafe fn load(table: &ApiTable) -> Option<Self> {
                if table.major != 2 || table.minor < 8 {
                    return None;
                }
                let mut entries = std::collections::HashMap::new();
                let mut entry = table.entries;
                unsafe {
                    while !(*entry).name.is_null() {
                        entries.insert(CStr::from_ptr((*entry).name).to_bytes(), (*entry).function);
                        entry = entry.add(1);
                    }
                    Some(Self {
                        $($(#[$attr])* $name: {
                            let name = stringify!($name).as_bytes();
                            let address = *entries.get(name)?;
                            if address.is_null() {
                                return None;
                            }
                            std::mem::transmute::<
                                *const c_void,
                                unsafe extern "C" fn($($arg),*) -> $ret,
                            >(address)
                        },)*
                    })
                }
            }
        }
    };
}

dart_api! {
    Dart_IsError(Handle) -> bool;
    Dart_GetError(Handle) -> *const c_char;
    Dart_IsNull(Handle) -> bool;
    Dart_Null() -> Handle;
    #[cfg(feature = "retained-dart-json")]
    Dart_CurrentIsolate() -> Handle;
    #[cfg(feature = "retained-dart-json")]
    Dart_NewPersistentHandle(Handle) -> Handle;
    #[cfg(feature = "retained-dart-json")]
    Dart_HandleFromPersistent(Handle) -> Handle;
    #[cfg(feature = "retained-dart-json")]
    Dart_DeletePersistentHandle(Handle) -> ();
    Dart_IsBoolean(Handle) -> bool;
    Dart_BooleanValue(Handle, *mut bool) -> Handle;
    Dart_IsInteger(Handle) -> bool;
    Dart_IntegerToInt64(Handle, *mut i64) -> Handle;
    Dart_IsDouble(Handle) -> bool;
    Dart_DoubleValue(Handle, *mut f64) -> Handle;
    Dart_IsString(Handle) -> bool;
    Dart_StringToUTF8(Handle, *mut *mut u8, *mut isize) -> Handle;
    Dart_IsList(Handle) -> bool;
    Dart_ListLength(Handle, *mut isize) -> Handle;
    Dart_ListGetAt(Handle, isize) -> Handle;
    Dart_IsMap(Handle) -> bool;
    Dart_MapKeys(Handle) -> Handle;
    Dart_MapGetAt(Handle, Handle) -> Handle;
    Dart_NewBoolean(bool) -> Handle;
    Dart_NewInteger(i64) -> Handle;
    Dart_NewDouble(f64) -> Handle;
    Dart_NewStringFromUTF8(*const u8, isize) -> Handle;
    Dart_NewList(isize) -> Handle;
    Dart_ListSetAt(Handle, isize, Handle) -> Handle;
}

static API: OnceLock<DartApi> = OnceLock::new();
const MAX_DEPTH: usize = 128;

#[unsafe(no_mangle)]
unsafe extern "C" fn shalom_native_json_init(table: *const ApiTable) -> bool {
    if API.get().is_some() {
        return true;
    }
    let Some(api) = (unsafe { table.as_ref().and_then(|table| DartApi::load(table)) }) else {
        return false;
    };
    let _ = API.set(api);
    true
}

// A DartApi reference alone is not proof of an active Dart API scope. Only
// construct this wrapper at the non-leaf FFI entry points below.
struct Scope<'a>(&'a DartApi);

impl Scope<'_> {
    fn checked(&self, handle: Handle) -> Result<Handle> {
        unsafe {
            if (self.0.Dart_IsError)(handle) {
                let error = CStr::from_ptr((self.0.Dart_GetError)(handle));
                bail!("{}", error.to_string_lossy());
            }
        }
        Ok(handle)
    }

    fn read_string(&self, handle: Handle) -> Result<String> {
        let mut bytes = std::ptr::null_mut();
        let mut len = 0;
        unsafe {
            self.checked((self.0.Dart_StringToUTF8)(handle, &mut bytes, &mut len))?;
            if len == 0 {
                return Ok(String::new());
            }
            Ok(std::str::from_utf8(slice::from_raw_parts(bytes, len.try_into()?))?.to_owned())
        }
    }

    fn length(&self, list: Handle) -> Result<isize> {
        let mut len = 0;
        unsafe { self.checked((self.0.Dart_ListLength)(list, &mut len))? };
        ensure!(len >= 0, "Negative Dart list length");
        Ok(len)
    }

    fn read(&self, handle: Handle, depth: usize) -> Result<Value> {
        ensure!(depth <= MAX_DEPTH, "JSON nesting exceeds {MAX_DEPTH}");
        let api = self.0;
        unsafe {
            if (api.Dart_IsNull)(handle) {
                Ok(Value::Null)
            } else if (api.Dart_IsBoolean)(handle) {
                let mut value = false;
                self.checked((api.Dart_BooleanValue)(handle, &mut value))?;
                Ok(Value::Bool(value))
            } else if (api.Dart_IsInteger)(handle) {
                let mut value = 0;
                self.checked((api.Dart_IntegerToInt64)(handle, &mut value))?;
                Ok(Value::from(value))
            } else if (api.Dart_IsDouble)(handle) {
                let mut value = 0.0;
                self.checked((api.Dart_DoubleValue)(handle, &mut value))?;
                Ok(Number::from_f64(value).map_or(Value::Null, Value::Number))
            } else if (api.Dart_IsString)(handle) {
                Ok(Value::String(self.read_string(handle)?))
            } else if (api.Dart_IsList)(handle) {
                (0..self.length(handle)?)
                    .map(|index| {
                        let item = self.checked((api.Dart_ListGetAt)(handle, index))?;
                        self.read(item, depth + 1)
                    })
                    .collect::<Result<Vec<_>>>()
                    .map(Value::Array)
            } else if (api.Dart_IsMap)(handle) {
                let keys = self.checked((api.Dart_MapKeys)(handle))?;
                let mut map = Map::new();
                for index in 0..self.length(keys)? {
                    let key = self.checked((api.Dart_ListGetAt)(keys, index))?;
                    ensure!((api.Dart_IsString)(key), "JSON object keys must be strings");
                    let value = self.checked((api.Dart_MapGetAt)(handle, key))?;
                    map.insert(self.read_string(key)?, self.read(value, depth + 1)?);
                }
                Ok(Value::Object(map))
            } else {
                bail!("Not a JSON value")
            }
        }
    }

    fn variables(&self, handle: Handle) -> Result<Option<Map<String, Value>>> {
        match self.read(handle, 0)? {
            Value::Null => Ok(None),
            Value::Object(map) => Ok((!map.is_empty()).then_some(map)),
            _ => bail!("variables must be a JSON object or null"),
        }
    }

    fn write_string(&self, value: &str) -> Result<Handle> {
        unsafe {
            self.checked((self.0.Dart_NewStringFromUTF8)(
                value.as_ptr(),
                value.len().try_into()?,
            ))
        }
    }

    fn write(&self, value: Value, make_map: MapFactory, depth: usize) -> Result<Handle> {
        ensure!(depth <= MAX_DEPTH, "JSON nesting exceeds {MAX_DEPTH}");
        let api = self.0;
        unsafe {
            match value {
                Value::Null => Ok((api.Dart_Null)()),
                Value::Bool(value) => self.checked((api.Dart_NewBoolean)(value)),
                Value::Number(value) => {
                    if let Some(value) = value.as_i64() {
                        self.checked((api.Dart_NewInteger)(value))
                    } else {
                        self.checked((api.Dart_NewDouble)(value.as_f64().unwrap()))
                    }
                }
                Value::String(value) => self.write_string(&value),
                Value::Array(values) => {
                    let list = self.checked((api.Dart_NewList)(values.len().try_into()?))?;
                    for (index, value) in values.into_iter().enumerate() {
                        let item = self.write(value, make_map, depth + 1)?;
                        self.checked((api.Dart_ListSetAt)(list, index as isize, item))?;
                    }
                    Ok(list)
                }
                Value::Object(values) => {
                    let len = isize::try_from(values.len())?
                        .checked_mul(2)
                        .ok_or_else(|| anyhow!("Too many JSON object entries"))?;
                    let entries = self.checked((api.Dart_NewList)(len))?;
                    for (index, (key, value)) in values.into_iter().enumerate() {
                        let key = self.write_string(&key)?;
                        let item = self.write(value, make_map, depth + 1)?;
                        let offset = index as isize * 2;
                        self.checked((api.Dart_ListSetAt)(entries, offset, key))?;
                        self.checked((api.Dart_ListSetAt)(entries, offset + 1, item))?;
                    }
                    self.checked(make_map(entries))
                }
            }
        }
    }
}

fn with_scope(operation: impl FnOnce(Scope<'_>) -> Result<Handle>) -> Handle {
    let Some(api) = API.get() else {
        // The Dart bindings never call the entry points if initialization fails.
        std::process::abort();
    };
    let error = match catch_unwind(AssertUnwindSafe(|| operation(Scope(api)))) {
        Ok(Ok(value)) => return value,
        Ok(Err(error)) => error.to_string(),
        Err(_) => "Shalom native JSON bridge panicked".into(),
    };
    // Both entry points return a map or null on success. A string is a
    // recoverable error; a Dart API error handle would abort the isolate.
    unsafe { (api.Dart_NewStringFromUTF8)(error.as_ptr(), error.len() as isize) }
}

#[unsafe(no_mangle)]
extern "C" fn shalom_native_json_cache_read(
    runtime: usize,
    name: Handle,
    variables: Handle,
    make_map: MapFactory,
) -> Handle {
    with_scope(|scope| {
        // Dart transferred one cloned reference to the generated FRB handle.
        let runtime = decode_rust_opaque_moi::<RustAutoOpaqueInner<RuntimeHandle>>(runtime);
        let name = scope.read_string(name)?;
        let variables = scope.variables(variables)?;
        let value = runtime
            .lockable_decode_sync_ref()
            .runtime
            .try_read_operation(&name, variables.as_ref())?;
        scope.write(value.unwrap_or(Value::Null), make_map, 0)
    })
}

#[unsafe(no_mangle)]
extern "C" fn shalom_native_json_cache_write(
    runtime: usize,
    name: Handle,
    data: Handle,
    variables: Handle,
) -> Handle {
    with_scope(|scope| {
        let runtime = decode_rust_opaque_moi::<RustAutoOpaqueInner<RuntimeHandle>>(runtime);
        let name = scope.read_string(name)?;
        let variables = scope.variables(variables)?;
        let data = scope.read(data, 0)?;
        runtime.lockable_decode_sync_ref().runtime.write_operation(
            &name,
            data,
            variables.as_ref(),
        )?;
        Ok(unsafe { (scope.0.Dart_Null)() })
    })
}
