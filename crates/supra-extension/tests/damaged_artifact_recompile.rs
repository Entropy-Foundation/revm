//! `compile_and_load_contracts` recovers from a damaged artifact by discarding the compiled
//! output and the compiler cache and compiling once more (Entropy-Foundation/smr-moonshot#3906).

mod common;

use common::{TempProject, CONTRACT};
use revm_supra_extension::build_utils::{
    compile_and_load_contracts, compile_contracts, load_contracts_bytecode,
};
use std::collections::BTreeMap;

/// The artifact is damaged in a way the compiler cache does not detect: it is valid JSON with an
/// empty deployment bytecode. Compiling again alone leaves it in place (checked first), so the
/// bytecode `compile_and_load_contracts` returns can only come from its own recompilation.
#[test]
fn an_artifact_without_bytecode_is_recompiled() {
    let project = TempProject::new("damaged-artifact", true);
    let names = [CONTRACT.to_owned()];

    let mut bytecodes = BTreeMap::new();
    compile_and_load_contracts(&project.root, &names, &mut bytecodes, &[])
        .expect("the project compiles and loads");
    let compiled = bytecodes.remove(CONTRACT).expect("the contract was loaded");

    let artifact = project.artifact();
    let mut json: serde_json::Value = serde_json::from_str(
        &std::fs::read_to_string(&artifact).expect("the artifact is readable"),
    )
    .expect("the artifact is JSON");
    json["bytecode"]["object"] = serde_json::Value::String("0x".to_owned());
    std::fs::write(&artifact, json.to_string()).expect("the artifact is writable");

    // A plain compilation keeps the damaged artifact: the sources are unchanged, so the cache
    // considers them built.
    let artifacts = compile_contracts(&project.root, &[]).expect("the project compiles");
    let error = load_contracts_bytecode(&names, &artifacts, &mut BTreeMap::new())
        .expect_err("the damaged artifact is still in place after a plain compilation");
    assert!(
        error.to_string().contains("Failed to load bytecode"),
        "unexpected error: {error:#}"
    );

    let mut bytecodes = BTreeMap::new();
    compile_and_load_contracts(&project.root, &names, &mut bytecodes, &[])
        .expect("the damaged artifact is discarded and recompiled");
    assert_eq!(bytecodes.get(CONTRACT), Some(&compiled));
}
