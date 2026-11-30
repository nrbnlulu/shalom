#[cfg(target_arch = "wasm32")]
pub(crate) use wasm_bindgen_futures::spawn_local as spawn;

#[cfg(not(target_arch = "wasm32"))]
pub(crate) use tokio::{spawn, time::sleep};

#[cfg(target_arch = "wasm32")]
pub(crate) async fn sleep(duration: std::time::Duration) {
    // Browser timers take a signed 32-bit delay in milliseconds.
    let max_delay = std::time::Duration::from_millis(i32::MAX as u64);
    let mut remaining = duration;
    while remaining > max_delay {
        futures_timer::Delay::new(max_delay).await;
        remaining -= max_delay;
    }
    futures_timer::Delay::new(remaining).await;
}
