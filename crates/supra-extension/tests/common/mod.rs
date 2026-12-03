//! A throwaway Foundry project for the `build-utils` integration tests.
//!
//! Each test binary compiles this module on its own and uses part of it, so an item one binary
//! does not use is dead code there.
#![allow(dead_code, reason = "each test binary uses part of this shared module")]

use std::path::{Path, PathBuf};

/// The solc version the tests compile with: the one `solidity/supra_contracts/foundry.toml`
/// pins, so the compiler the main build installs is the one these tests find.
pub(crate) const SOLC_VERSION: &str = "0.8.34";

/// The contract the test project holds.
pub(crate) const CONTRACT: &str = "Counter";

/// A Foundry project with one contract, [`CONTRACT`], in a fresh directory under the system
/// temporary directory. Removed when dropped.
pub(crate) struct TempProject {
    pub(crate) root: PathBuf,
}

impl TempProject {
    /// Creates the project `name` (unique per process) whose `foundry.toml` turns the optimizer
    /// on or off. The optimizer setting changes the compiled bytecode, so a test can tell which
    /// configuration a compilation used.
    pub(crate) fn new(name: &str, optimizer: bool) -> Self {
        let root = std::env::temp_dir().join(format!(
            "revm-supra-extension-{name}-{}",
            std::process::id()
        ));
        if root.exists() {
            std::fs::remove_dir_all(&root).expect("a leftover test project is removable");
        }
        std::fs::create_dir_all(root.join("src")).expect("the test project is creatable");
        write_foundry_toml(&root.join("foundry.toml"), optimizer);
        std::fs::write(
            root.join("src").join(format!("{CONTRACT}.sol")),
            format!(
                "// SPDX-License-Identifier: MIT\n\
                 pragma solidity {SOLC_VERSION};\n\
                 contract {CONTRACT} {{\n\
                 \x20   uint256 public count;\n\
                 \x20   function increment() external {{ count += 1; }}\n\
                 }}\n"
            ),
        )
        .expect("the test contract is writable");
        Self { root }
    }

    /// The path of [`CONTRACT`]'s artifact under the project's `out` directory.
    pub(crate) fn artifact(&self) -> PathBuf {
        self.root
            .join("out")
            .join(format!("{CONTRACT}.sol"))
            .join(format!("{CONTRACT}.json"))
    }
}

impl Drop for TempProject {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

/// Writes a Foundry configuration at `path` whose default profile pins [`SOLC_VERSION`] and
/// turns the optimizer on or off.
pub(crate) fn write_foundry_toml(path: &Path, optimizer: bool) {
    std::fs::write(
        path,
        format!(
            "[profile.default]\n\
             src = \"src\"\n\
             out = \"out\"\n\
             libs = []\n\
             solc_version = \"{SOLC_VERSION}\"\n\
             optimizer = {optimizer}\n\
             optimizer_runs = 200\n"
        ),
    )
    .expect("a Foundry configuration is writable");
}
