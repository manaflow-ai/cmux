//! Whether the launch reads a file the last quit saved (CmuxNextDesign/Launch/LaunchFileReader.swift
//! `fromDisk`): only a file whose size the file system gives and that holds at most the cap.
//!
//! Stays in Swift: the read itself (`Data(blockingContentsOf:)` on `BackgroundWork`'s files lane),
//! the image decode (`CGImageSourceCreateImageAtIndex`) and `LaunchRead` (a once-written slot and
//! its continuations, all concurrency).

use serde::{Deserialize, Serialize};

/// Why a file is not read.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Skip {
    /// The file is missing, or its size could not be read.
    NoSize,
    /// It holds more than the cap.
    TooLarge,
}

/// The verdict on one file: read it, or why not.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Verdict {
    /// The launch reads it whole.
    pub reads: bool,
    /// Why not, when it does not.
    pub skip: Option<Skip>,
}

/// `fromDisk`'s guard: `size <= maximumBytes` (a file exactly at the cap is read).
pub fn verdict(size: Option<i64>, maximum_bytes: i64) -> Verdict {
    match size {
        None => Verdict { reads: false, skip: Some(Skip::NoSize) },
        Some(size) if size <= maximum_bytes => Verdict { reads: true, skip: None },
        Some(_) => Verdict { reads: false, skip: Some(Skip::TooLarge) },
    }
}
