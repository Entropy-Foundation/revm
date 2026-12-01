//! Build-time utilities for Solidity contract compilation and bytecode extraction.
//!
//! These utilities are designed for use inside `build.rs` scripts. Other crates can
//! consume them by adding `revm-supra-extension` as a `[build-dependencies]` entry
//! with `features = ["build-utils"]`:
//!
//! ```toml
//! [build-dependencies]
//! revm-supra-extension = { ..., features = ["build-utils"] }
//! ```
//!
//! Then in the consuming `build.rs`:
//!
//! ```rust,ignore
//! use revm_supra_extension::build_utils::{CompileConfig, compile_and_load_contracts,
//!     dump_bytecodes};
//! use std::collections::BTreeMap;
//! use std::path::Path;
//!
//! fn main() {
//!     let manifest_dir = Path::new(env!("CARGO_MANIFEST_DIR"));
//!     let config = CompileConfig::load(manifest_dir).unwrap();
//!     let mut bytecodes = BTreeMap::new();
//!     compile_and_load_contracts(
//!         &config.contracts_dapp_path(manifest_dir),
//!         config.contract_names(),
//!         &mut bytecodes,
//!         &[],
//!     )
//!     .unwrap();
//!     dump_bytecodes(bytecodes, "my_contracts_bytecode").unwrap();
//! }
//! ```

// Shared implementation with build.rs — see build_utils_impl.rs at the crate root.
// Both build.rs (build script) and this module include the same file to avoid
// duplicating ~120 lines of implementation while staying within Rust's constraint
// that a build script cannot depend on its own library crate.
include!("../build_utils_impl.rs");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_foundry_and_dapp_variable_is_ambient() {
        let names = [
            "FOUNDRY_OPTIMIZER_RUNS",
            "FOUNDRY_REVERT_STRINGS",
            "FOUNDRY_DISABLE_NIGHTLY_WARNING",
            "DAPP_BUILD_OPTIMIZE_RUNS",
            "DAPP_TEST_FUZZ_RUNS",
            "PATH",
            "HOME",
            "MY_FOUNDRY_OPTIMIZER",
        ];
        assert_eq!(
            ambient_foundry_vars(names, &[]),
            [
                "DAPP_BUILD_OPTIMIZE_RUNS",
                "DAPP_TEST_FUZZ_RUNS",
                "FOUNDRY_DISABLE_NIGHTLY_WARNING",
                "FOUNDRY_OPTIMIZER_RUNS",
                "FOUNDRY_REVERT_STRINGS",
            ]
        );
    }

    #[test]
    fn allowed_variables_are_not_ambient() {
        assert_eq!(
            ambient_foundry_vars(
                ["FOUNDRY_PROFILE", "FOUNDRY_OPTIMIZER", "DAPP_SRC"],
                &["FOUNDRY_PROFILE", "DAPP_SRC"]
            ),
            ["FOUNDRY_OPTIMIZER"]
        );
    }

    /// The build re-runs for the allowed variables, which reach the compiler, and for no other:
    /// not for `FOUNDRY_PROFILE`, which `select_foundry_profile` overwrites, not for the
    /// bytecode-neutral `FOUNDRY_OFFLINE`, and not for the variables `isolate_foundry_env` removes.
    #[test]
    fn only_allowed_variables_other_than_the_profile_are_watched() {
        assert_eq!(watched_env_vars(&[]), Vec::<&str>::new());
        assert_eq!(watched_env_vars(&[FOUNDRY_PROFILE_VAR]), Vec::<&str>::new());
        assert_eq!(
            watched_env_vars(&[
                FOUNDRY_PROFILE_VAR,
                "FOUNDRY_OFFLINE",
                "FOUNDRY_OPTIMIZER",
                "DAPP_SRC"
            ]),
            ["FOUNDRY_OPTIMIZER", "DAPP_SRC"]
        );
    }

    /// `foundry.toml` is always watched; `remappings.txt` only once it exists, because Cargo
    /// re-runs the build script on every build for a watched path that does not exist.
    #[test]
    fn remappings_txt_is_watched_only_when_it_exists() {
        let root = std::env::temp_dir().join(format!(
            "revm-supra-extension-watched-config-{}",
            std::process::id()
        ));
        std::fs::create_dir_all(&root).expect("the project directory is creatable");
        let remappings = root.join("remappings.txt");
        let _ = std::fs::remove_file(&remappings);

        assert_eq!(watched_config_files(&root), [root.join("foundry.toml")]);

        std::fs::write(&remappings, "").expect("remappings.txt is writable");
        assert_eq!(
            watched_config_files(&root),
            [root.join("foundry.toml"), remappings]
        );

        let _ = std::fs::remove_dir_all(&root);
    }
}
