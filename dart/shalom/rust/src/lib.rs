pub mod api;
mod frb_generated;

#[cfg(not(target_family = "wasm"))]
mod opaque_cache;
