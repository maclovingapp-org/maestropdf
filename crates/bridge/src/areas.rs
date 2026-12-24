//! One module per feature area of the app. Each adds `#[uniffi::export] impl Engine { … }` blocks
//! and records for its own calls only.

mod home;
mod comments;
mod navigation;
mod organize;
mod forms;
mod signing;
mod edit_content;
mod convert_protect;
mod dialogs;
mod review_tools;

pub(crate) use navigation::forget_text;
#[cfg(test)]
mod robustness_tests;
