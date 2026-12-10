//! Hue device types and behavior tracking shared by the hub and mobile/web clients.

pub mod behavior;
pub mod device_types;

pub use behavior::HueBehaviorTracker;
pub use device_types::{HueButton, HueRoom, HueSwitchDevice};
