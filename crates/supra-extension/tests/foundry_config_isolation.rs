//! `compile_contracts` compiles a Solidity project from its own `foundry.toml` alone: neither
//! `FOUNDRY_*`/`DAPP_*` environment variables nor the global `~/.foundry/foundry.toml` change
//! the bytecode it produces (Entropy-Foundation/smr-moonshot#4923).
//!
//! The steps change this process's environment (`HOME`, `FOUNDRY_*`, `DAPP_*`), so they run
//! in one test function, in order, in a test binary of their own. They rely on `HOME` and on
//! Unix symbolic links, so the file builds on Unix only.

#![cfg(unix)]

mod common;

use common::{write_foundry_toml, TempProject, CONTRACT};
use foundry_config::Config;
use revm_supra_extension::build_utils::{compile_contracts, load_contracts_bytecode};
use std::collections::BTreeMap;
use std::ffi::OsString;
use std::path::{Path, PathBuf};

/// Compiles `project` with `compile_contracts` and returns [`CONTRACT`]'s deployment bytecode.
fn compile(project: &TempProject, allowed_env: &[&str]) -> Vec<u8> {
    let artifacts = compile_contracts(&project.root, allowed_env).expect("the project compiles");
    let mut bytecodes = BTreeMap::new();
    load_contracts_bytecode(&[CONTRACT.to_owned()], &artifacts, &mut bytecodes)
        .expect("the artifact is readable");
    bytecodes.remove(CONTRACT).expect("the contract was loaded")
}

/// A home directory whose global Foundry configuration turns CBOR metadata off, a key the test
/// project's own foundry.toml does not set (a key it sets would take precedence over the global
/// file). solc requires `bytecode_hash = "none"` with it. Without the metadata the bytecode is
/// shorter, so it differs. The compiler
/// installs of the real home directory are linked into it, so that a compilation under it
/// finds the same solc rather than downloading one.
fn home_with_global_foundry_toml(real_home: &Path) -> PathBuf {
    let home = std::env::temp_dir().join(format!(
        "revm-supra-extension-fake-home-{}",
        std::process::id()
    ));
    if home.exists() {
        std::fs::remove_dir_all(&home).expect("a leftover fake home is removable");
    }
    std::fs::create_dir_all(home.join(".foundry")).expect("the fake home is creatable");
    std::fs::write(
        home.join(".foundry").join("foundry.toml"),
        "[profile.default]\ncbor_metadata = false\nbytecode_hash = \"none\"\n",
    )
    .expect("the global foundry.toml is writable");
    for svm in [
        PathBuf::from(".svm"),
        Path::new(".local").join("share").join("svm"),
    ] {
        let real = real_home.join(&svm);
        if real.exists() {
            let link = home.join(&svm);
            std::fs::create_dir_all(link.parent().expect("a relative path has a parent"))
                .expect("the link's directory is creatable");
            std::os::unix::fs::symlink(&real, &link).expect("the solc installs are linkable");
        }
    }
    home
}

#[test]
fn compiled_bytecode_depends_on_the_project_foundry_toml_alone() {
    let baseline = compile(&TempProject::new("baseline", true), &[]);

    // The optimizer setting does change the bytecode, so the comparisons below can tell
    // whether a compilation used `optimizer = false` from somewhere else.
    let unoptimized = compile(&TempProject::new("unoptimized", false), &[]);
    assert_ne!(unoptimized, baseline);

    // Environment variables foundry-config merges over foundry.toml, each of which turns the
    // optimizer off: directly, through the dapptools compatibility layer, and by naming another
    // configuration file. They are ignored, and removed from the environment.
    let project = TempProject::new("ambient-env", true);
    write_foundry_toml(&project.root.join("unoptimized.toml"), false);
    std::env::set_var("FOUNDRY_OPTIMIZER", "false");
    std::env::set_var("DAPP_BUILD_OPTIMIZE", "0");
    std::env::set_var("FOUNDRY_CONFIG", project.root.join("unoptimized.toml"));
    assert_eq!(
        compile(&project, &[]),
        baseline,
        "ambient FOUNDRY_*/DAPP_* variables"
    );
    for var in ["FOUNDRY_OPTIMIZER", "DAPP_BUILD_OPTIMIZE", "FOUNDRY_CONFIG"] {
        assert!(std::env::var_os(var).is_none(), "{var} is removed");
    }

    // foundry-config trims variable names and matches them ignoring ASCII case, so these
    // variants turn the optimizer off just as FOUNDRY_OPTIMIZER does. They are removed too.
    let project = TempProject::new("ambient-env-variants", true);
    std::env::set_var("foundry_optimizer", "false");
    std::env::set_var(" Foundry_Optimizer ", "false");
    assert_eq!(
        compile(&project, &[]),
        baseline,
        "case and space variants of FOUNDRY_* names"
    );
    for var in ["foundry_optimizer", " Foundry_Optimizer "] {
        assert!(std::env::var_os(var).is_none(), "{var} is removed");
    }

    // A variable the caller allows is kept and applies.
    let project = TempProject::new("allowed-env", true);
    std::env::set_var("FOUNDRY_OPTIMIZER", "false");
    assert_eq!(
        compile(&project, &["FOUNDRY_OPTIMIZER"]),
        unoptimized,
        "an allowed variable applies"
    );
    assert_eq!(std::env::var("FOUNDRY_OPTIMIZER").as_deref(), Ok("false"));
    std::env::remove_var("FOUNDRY_OPTIMIZER");

    // A global ~/.foundry/foundry.toml that turns CBOR metadata off. foundry-config reads it on
    // its own (the control), and compile_contracts does not.
    let real_home: OsString = std::env::var_os("HOME").expect("HOME is set");
    let fake_home = home_with_global_foundry_toml(Path::new(&real_home));
    std::env::set_var("HOME", &fake_home);
    let project = TempProject::new("global-toml", true);
    let control = Config::load_with_root(&project.root).expect("the configuration loads");
    assert!(
        !control.cbor_metadata,
        "foundry-config applies the global foundry.toml when loaded directly"
    );
    let compiled = compile(&project, &[]);
    let home_after = std::env::var_os("HOME");
    std::env::set_var("HOME", &real_home);
    let _ = std::fs::remove_dir_all(&fake_home);
    assert_eq!(compiled, baseline, "the global foundry.toml");
    assert_eq!(
        home_after.as_deref(),
        Some(fake_home.as_os_str()),
        "HOME is restored after the configuration is loaded"
    );
}
