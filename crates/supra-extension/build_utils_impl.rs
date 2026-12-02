use anyhow::Result;
use foundry_compilers::utils;
use foundry_config::Config;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

// Shared build-time utility implementations.
//
// This file is `include!`-d into both `build.rs` (build script) and
// `src/build_utils.rs` (library, behind the `build-utils` feature) so that
// the logic lives in exactly one place while being reachable from both contexts.

/// Configuration for which Solidity contracts to compile, loaded from `compile_config.toml`.
#[derive(Serialize, Deserialize, Debug)]
pub struct CompileConfig {
    /// Path to the foundry project, relative to the crate's manifest directory.
    dapp_path: PathBuf,
    /// Names of contracts whose bytecode should be extracted after compilation.
    contract_names: Vec<String>,
}

impl CompileConfig {
    /// Load configuration from `compile_config.toml` located in `manifest_dir`.
    ///
    /// `manifest_dir` is typically `env!("CARGO_MANIFEST_DIR")` when called from a
    /// build script, and can be sourced from any directory when called from tests or
    /// other tooling.
    pub fn load(manifest_dir: &Path) -> Result<CompileConfig> {
        let path = manifest_dir.join("compile_config.toml");
        toml::from_str::<CompileConfig>(&std::fs::read_to_string(path)?)
            .map_err(|e| e.into())
            .inspect_err(|e| println!("Error: {}", e))
    }

    /// Resolve and canonicalize the foundry project directory relative to `manifest_dir`.
    pub fn contracts_dapp_path(&self, manifest_dir: &Path) -> PathBuf {
        utils::canonicalize(manifest_dir.join(&self.dapp_path))
            .expect("failed to canonicalize dapp path")
    }

    /// Names of contracts to compile and embed.
    pub fn contract_names(&self) -> &[String] {
        &self.contract_names
    }
}

/// Prefixes of the environment variables foundry-config merges over `foundry.toml`
/// (`Config::to_figment`: `DAPP_*`, `DAPP_TEST_*`, the `DAPP_BUILD_*` compatibility
/// variables and `FOUNDRY_*`, `FOUNDRY_CONFIG` included). Any of them can change the
/// compiled bytecode, so the embedded bytecode is compiled with none of them set.
const FOUNDRY_ENV_PREFIXES: &[&str] = &["FOUNDRY_", "DAPP_"];

/// The Foundry profile variable. `select_foundry_profile` always sets it from Cargo's build
/// profile, so its value on entry never reaches the compiler: `isolate_foundry_env` removes it,
/// and every variant of its name, even when a caller allows it.
const FOUNDRY_PROFILE_VAR: &str = "FOUNDRY_PROFILE";

/// `FOUNDRY_*` variables kept in the environment whatever the caller allows, because they cannot
/// change the compiled bytecode. `FOUNDRY_OFFLINE` only decides whether a missing solc may be
/// installed (`Config::offline`); the solc version itself comes from foundry.toml.
const BYTECODE_NEUTRAL_ENV_VARS: &[&str] = &["FOUNDRY_OFFLINE"];

/// The form in which foundry-config matches an environment variable name: figment's `Env`
/// trims the name and compares it ignoring ASCII case (`Env::iter`, `UncasedStr`), and so does
/// `Profile::from_env` for `FOUNDRY_PROFILE`. Every comparison here goes through this, so that
/// `foundry_optimizer` or ` FOUNDRY_OPTIMIZER` is treated exactly as `FOUNDRY_OPTIMIZER` is.
fn foundry_env_key(name: &str) -> String {
    name.trim().to_ascii_uppercase()
}

/// Whether `a` and `b` name the same variable for foundry-config (`foundry_env_key`).
fn same_foundry_env_key(a: &str, b: &str) -> bool {
    foundry_env_key(a) == foundry_env_key(b)
}

/// The variables in `allowed_env` this build re-runs for, via `cargo:rerun-if-env-changed`:
/// the allowed variables are the only `FOUNDRY_*`/`DAPP_*` variables that reach the compiler,
/// so a change to one of them can change the compiled bytecode. Every other such variable is
/// removed by `isolate_foundry_env` before compiling and cannot change it, so re-running for
/// it would rebuild for nothing. `FOUNDRY_PROFILE_VAR` is left out for the same reason, and the
/// `BYTECODE_NEUTRAL_ENV_VARS` because they cannot change the bytecode.
fn watched_env_vars<'a>(allowed_env: &[&'a str]) -> Vec<&'a str> {
    allowed_env
        .iter()
        .copied()
        .filter(|name| {
            !same_foundry_env_key(name, FOUNDRY_PROFILE_VAR)
                && !BYTECODE_NEUTRAL_ENV_VARS
                    .iter()
                    .any(|neutral| same_foundry_env_key(name, neutral))
        })
        .collect()
}

/// Whether foundry-config would read the variable `name` (a prefix in `FOUNDRY_ENV_PREFIXES`,
/// matched as foundry-config matches it) and `isolate_foundry_env` removes it: it is not in
/// `allowed_env`, or it is a variant of `FOUNDRY_PROFILE_VAR`, which is never kept.
fn is_ambient_foundry_var(name: &str, allowed_env: &[&str]) -> bool {
    let key = foundry_env_key(name);
    if !FOUNDRY_ENV_PREFIXES
        .iter()
        .any(|prefix| key.starts_with(prefix))
    {
        return false;
    }
    key == FOUNDRY_PROFILE_VAR
        || !allowed_env
            .iter()
            .any(|allowed| foundry_env_key(allowed) == key)
}

/// Removes from this process's environment every `FOUNDRY_*`/`DAPP_*` variable not
/// listed in `allowed_env`, so that the Solidity project compiles with its own
/// `foundry.toml` and nothing else (Entropy-Foundation/smr-moonshot#4923). The embedded
/// bytecode decides every CREATE2 genesis contract address derived from it, so it must not
/// depend on the environment of the machine that builds it. Names are matched as
/// foundry-config matches them (`foundry_env_key`), and every variant of `FOUNDRY_PROFILE` is
/// removed. Each removed variable is reported with `cargo:warning`. A caller that sets one of
/// these variables on purpose passes its name in `allowed_env`.
///
/// Also emits `cargo:rerun-if-env-changed` for each variable `watched_env_vars` returns.
fn isolate_foundry_env(allowed_env: &[&str]) {
    for var in watched_env_vars(allowed_env) {
        println!("cargo:rerun-if-env-changed={var}");
    }

    // A name that is not valid UTF-8 is matched in its lossy form, as figment reads it, and
    // removed by its original bytes.
    let mut ambient: Vec<(String, std::ffi::OsString)> = std::env::vars_os()
        .map(|(name, _)| (name.to_string_lossy().into_owned(), name))
        .filter(|(lossy, _)| is_ambient_foundry_var(lossy, allowed_env))
        .collect();
    ambient.sort_unstable();
    for (lossy, name) in ambient {
        println!(
            "cargo:warning=Ignoring {lossy:?}: the embedded Solidity bytecode is compiled from \
             foundry.toml alone, not from the environment"
        );
        std::env::remove_var(&name);
    }
}

/// Creates a new, empty directory under `parent` that only this user can access (mode 0700 on
/// Unix), with a name no other process can predict, and returns its path. `create_dir` fails on
/// an existing path, so a directory that already exists, whoever made it, is never used; another
/// name is tried instead.
fn create_private_dir(parent: &Path, prefix: &str) -> Result<PathBuf> {
    use std::hash::{BuildHasher, Hasher};

    const ATTEMPTS: usize = 16;
    for _ in 0..ATTEMPTS {
        // `RandomState` keys are seeded from the operating system's random source, so the
        // suffix cannot be guessed ahead of time by another user.
        let mut hasher = std::collections::hash_map::RandomState::new().build_hasher();
        hasher.write_u32(std::process::id());
        hasher.write_u128(
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map_or(0, |elapsed| elapsed.as_nanos()),
        );
        let path = parent.join(format!("{prefix}-{:016x}", hasher.finish()));

        let mut builder = std::fs::DirBuilder::new();
        #[cfg(unix)]
        {
            use std::os::unix::fs::DirBuilderExt;
            builder.mode(0o700);
        }
        match builder.create(&path) {
            Ok(()) => return Ok(path),
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(error) => {
                return Err(anyhow::anyhow!(
                    "cannot create a private directory under {}: {error}",
                    parent.display()
                ))
            }
        }
    }
    Err(anyhow::anyhow!(
        "cannot create a private directory under {}: {ATTEMPTS} names were already taken",
        parent.display()
    ))
}

/// Loads the foundry-config of the project rooted at `root` from the project's own
/// `foundry.toml`, without the global `~/.foundry/foundry.toml`: the same reason as
/// `isolate_foundry_env`. foundry-config finds the global file through the home directory
/// (`Config::foundry_dir_toml`), which on Linux and macOS is `$HOME`, so `HOME` is pointed
/// at a new, empty, private directory (`create_private_dir`) for the duration of the load and
/// restored before this returns. The directory is made under `OUT_DIR` when it is set (in a
/// build script), and under the system temporary directory otherwise. Compilation runs after
/// the restore, so the compiler is found in the usual place.
///
/// Changes `HOME` for the whole process while it runs, so no other thread may read the
/// environment while the configuration loads. On the retry path of `compile_and_load_contracts`
/// the compiler's thread pool already exists, but it is idle then: the first compilation has
/// returned and the second has not started.
fn load_project_config(root: &Path) -> Result<Config> {
    let parent = std::env::var_os("OUT_DIR").map_or_else(std::env::temp_dir, PathBuf::from);
    let empty_home = create_private_dir(&parent, "supra-foundry-config-home")?;

    let home = std::env::var_os("HOME");
    std::env::set_var("HOME", &empty_home);
    let loaded = Config::load_with_root(root);
    match home {
        Some(home) => std::env::set_var("HOME", home),
        None => std::env::remove_var("HOME"),
    }
    // Best effort: the directory is empty, private and named for this load only.
    let _ = std::fs::remove_dir(&empty_home);

    Ok(loaded?.sanitized())
}

/// Explicitly select the Foundry profile to compile with, based on Cargo's own build
/// profile rather than leaving profile selection to an ambient `FOUNDRY_PROFILE`.
/// Release builds — the ones whose genesis bytecode actually ships — compile under
/// `[profile.production]`; everything else compiles under `[profile.default]`.
fn select_foundry_profile() {
    let profile = match std::env::var("PROFILE").as_deref() {
        Ok("release") => "production",
        _ => "default",
    };
    std::env::set_var(FOUNDRY_PROFILE_VAR, profile);
}

/// The configuration files of the foundry project rooted at `root` that this build re-runs
/// for: `foundry.toml`, and `remappings.txt` when it exists.
///
/// `remappings.txt` is watched only when it exists because Cargo treats a watched path that
/// does not exist as changed on every build, which would re-run the build script and rebuild
/// every dependent crate each time. A `remappings.txt` added later is picked up by the next
/// re-run for another reason (a source, a library or `foundry.toml` changing), or after
/// `cargo clean -p revm-supra-extension`; run that after adding one.
fn watched_config_files(root: &Path) -> Vec<PathBuf> {
    let mut files = vec![root.join("foundry.toml")];
    let remappings = root.join("remappings.txt");
    if remappings.exists() {
        files.push(remappings);
    }
    files
}

/// Compile all Solidity contracts in the foundry project rooted at `path`.
///
/// Emits `cargo:rerun-if-changed` for every Solidity source file discovered by the
/// project, for the project's `lib/` directories and its configuration files
/// (`watched_config_files`),
/// and sets `cargo:rustc-env=COMPILED_CONTRACTS_DIR` to the artifacts directory so
/// downstream code can locate the compiled output.
///
/// Compiles from the project's `foundry.toml` alone: every `FOUNDRY_*`/`DAPP_*` variable
/// not in `allowed_env` is removed from the environment first (`isolate_foundry_env`), and
/// the global `~/.foundry/foundry.toml` is not read (`load_project_config`). The Foundry
/// profile used is always `FOUNDRY_PROFILE`, selected by `select_foundry_profile`; an allowed
/// `FOUNDRY_PROFILE`, or a variant of its name, is removed all the same.
/// `BYTECODE_NEUTRAL_ENV_VARS` are always kept.
///
/// Changes process-wide state: it removes those variables from the environment for good, and
/// points `HOME` elsewhere while the configuration loads (`load_project_config`). Call it only
/// where no other thread reads the environment at the same time, such as a build script, or a
/// test binary that runs it from a single test.
///
/// Returns the path to the compiled artifacts directory.
pub fn compile_contracts(path: &impl AsRef<Path>, allowed_env: &[&str]) -> Result<PathBuf> {
    let mut allowed = BYTECODE_NEUTRAL_ENV_VARS.to_vec();
    allowed.extend_from_slice(allowed_env);
    isolate_foundry_env(&allowed);
    select_foundry_profile();

    let foundry_config = load_project_config(path.as_ref())?;
    let _ = foundry_config.install_lib_dir();
    let project = foundry_config.project()?;

    let output = project.compile()?;
    // `has_compiler_errors` honours the project's severity filter and ignored error
    // codes, so warnings do not fail the build. `Display` renders the compiler's own
    // diagnostics, filtered the same way.
    if output.has_compiler_errors() {
        return Err(anyhow::anyhow!(
            "Solidity compilation failed for the project at {}:\n{output}",
            path.as_ref().display()
        ));
    }
    // Instruct Cargo to re-run this build script whenever a Solidity source changes.
    project.rerun_if_sources_changed();
    // `rerun_if_sources_changed` above only watches `src/`; also watch `lib/` and
    // `foundry.toml`/`remappings.txt` below (Entropy-Foundation/smr-moonshot#3473).
    for library in &project.paths.libraries {
        println!("cargo:rerun-if-changed={}", library.display());
    }
    for config_file in watched_config_files(&project.paths.root) {
        println!("cargo:rerun-if-changed={}", config_file.display());
    }

    let artifacts_dir = project.paths.artifacts.clone();
    println!(
        "cargo:rustc-env=COMPILED_CONTRACTS_DIR={}",
        artifacts_dir.display()
    );

    Ok(artifacts_dir)
}

/// EIP-170's limit on deployed contract code size, in bytes. A genesis deployment
/// exceeding it reverts on-chain even though `forge build` reports no error, so
/// `load_contracts_bytecode` enforces this against every contract's deployed
/// (runtime) bytecode as part of loading — not the larger creation bytecode it
/// extracts for embedding, and not as an opt-in check callers must remember to run.
const EIP170_DEPLOYED_CODE_LIMIT: usize = 24_576;

/// Populate `bytecodes` with the compiled deployment bytecode for each contract in
/// `contract_names`, reading Foundry's default artifact layout under `artifacts_path`:
/// `<artifacts_path>/<ContractName>.sol/<ContractName>.json`.
///
/// Returns an error if any artifact is missing, its bytecode field is empty, its
/// deployed bytecode exceeds `EIP170_DEPLOYED_CODE_LIMIT`, or a contract name appears
/// more than once.
pub fn load_contracts_bytecode(
    contract_names: &[String],
    artifacts_path: &Path,
    bytecodes: &mut BTreeMap<String, Vec<u8>>,
) -> Result<()> {
    // Two contracts with the same name would silently overwrite each other, which is a
    // configuration error rather than a damaged artifact. It is checked before any file
    // is read so that every later error in this function means the artifacts themselves
    // are unusable, and are therefore worth recompiling.
    for (index, contract_name) in contract_names.iter().enumerate() {
        if contract_names[..index].contains(contract_name) || bytecodes.contains_key(contract_name)
        {
            return Err(anyhow::anyhow!(
                "Duplicate contract name: {contract_name} in {artifacts_path:?} path"
            ));
        }
    }

    for contract_name in contract_names {
        let path = artifacts_path
            .join(format!("{contract_name}.sol"))
            .join(format!("{contract_name}.json"));

        if !path.exists() {
            return Err(anyhow::anyhow!(
                "Failed to find contract artifact at: {}",
                path.display()
            ));
        }

        let file = std::fs::File::open(&path)?;
        let buf_reader = std::io::BufReader::new(file);
        // `CompactContractBytecode`, not `ContractBytecode`: only the former has
        // `#[serde(rename_all = "camelCase")]`, which `deployedBytecode` needs to
        // deserialize at all — `ContractBytecode::deployed_bytecode` silently stays
        // `None` against this same JSON.
        let contract: foundry_compilers::artifacts::CompactContractBytecode =
            serde_json::from_reader(buf_reader).map_err(|e| {
                anyhow::anyhow!(
                    "Failed to parse contract artifact at {}: {e}",
                    path.display()
                )
            })?;

        let deployed_len = contract
            .deployed_bytecode
            .as_ref()
            .and_then(|d| d.bytes())
            .map(|b| b.len())
            .ok_or_else(|| {
                anyhow::anyhow!(
                    "Failed to load deployed bytecode for contract {contract_name} from {}",
                    path.display()
                )
            })?;

        if deployed_len > EIP170_DEPLOYED_CODE_LIMIT {
            return Err(anyhow::anyhow!(
                "{contract_name}'s deployed bytecode is {deployed_len} bytes, \
                 exceeding EIP-170's {EIP170_DEPLOYED_CODE_LIMIT}-byte limit"
            ));
        }

        let bytecode: Vec<u8> = contract
            .bytecode
            .and_then(|b| b.bytes().cloned())
            .map(|b| b.to_vec())
            .filter(|b| !b.is_empty())
            .ok_or_else(|| {
                anyhow::anyhow!(
                    "Failed to load bytecode for contract {contract_name} from {}",
                    path.display()
                )
            })?;

        bytecodes.insert(contract_name.to_string(), bytecode);
    }
    Ok(())
}

/// Compile the Solidity project rooted at `path` and populate `bytecodes` with the
/// deployment bytecode of each contract in `contract_names`.
///
/// An artifact that is missing, empty, unparsable or devoid of deployment bytecode is
/// treated as damaged rather than fatal: the compiled output and the compiler cache are
/// discarded and the project is compiled once more before the error is reported. The
/// cache must go with the artifacts, because the compiler considers unchanged sources
/// already built and would otherwise leave the damaged output in place.
///
/// This matters because these artifacts live in Cargo's git checkout directory, outside
/// any workspace and beyond the reach of CI cleanup steps: a build interrupted mid-write
/// leaves a truncated artifact that every later build on that machine would read, and a
/// build script cannot be re-run by hand to clear it.
///
/// Changes the process environment as `compile_contracts` does; the same restriction on
/// concurrent threads applies.
///
/// Returns the path to the compiled artifacts directory.
pub fn compile_and_load_contracts(
    path: &impl AsRef<Path>,
    contract_names: &[String],
    bytecodes: &mut BTreeMap<String, Vec<u8>>,
    allowed_env: &[&str],
) -> Result<PathBuf> {
    let artifacts_dir = compile_contracts(path, allowed_env)?;
    let first_attempt = match load_contracts_bytecode(contract_names, &artifacts_dir, bytecodes) {
        Ok(()) => return Ok(artifacts_dir),
        Err(e) => e,
    };

    println!(
        "cargo:warning=Discarding the compiled Solidity output at {} and recompiling, because it \
         could not be read: {first_attempt:#}",
        artifacts_dir.display()
    );
    // A failed load may have inserted bytecodes for the contracts it did reach.
    for contract_name in contract_names {
        bytecodes.remove(contract_name);
    }
    discard_compiled_output(path)?;

    let artifacts_dir = compile_contracts(path, allowed_env)?;
    load_contracts_bytecode(contract_names, &artifacts_dir, bytecodes).map_err(|e| {
        anyhow::anyhow!(
            "Recompiling the Solidity project at {} did not produce readable artifacts. \
             Before recompiling: {first_attempt:#}. After recompiling: {e:#}",
            path.as_ref().display()
        )
    })?;

    Ok(artifacts_dir)
}

/// Delete the compiled artifacts and the compiler cache of the Solidity project rooted
/// at `path`, so that the next compilation rebuilds every source from scratch.
///
/// Does not re-run `isolate_foundry_env`/`select_foundry_profile`: this is only called
/// from `compile_and_load_contracts`'s retry path, after a `compile_contracts` call that
/// already did both, and the environment that call left is still this process's.
fn discard_compiled_output(path: &impl AsRef<Path>) -> Result<()> {
    let foundry_config = load_project_config(path.as_ref())?;
    let project = foundry_config.project()?;
    project.cleanup()?;
    Ok(())
}

/// Serialize `bytecodes` with bincode and write the result to
/// `$OUT_DIR/<bin_file_name>.bin`.
///
/// Also emits `cargo:rustc-env=CONTRACTS_DUMPED=1` so that the library crate can
/// assert at compile time that the build step ran successfully.
///
/// `OUT_DIR` is set by Cargo when executing build scripts; calling this function
/// outside a build script context will return an error.
pub fn dump_bytecodes(bytecodes: BTreeMap<String, Vec<u8>>, bin_file_name: &str) -> Result<()> {
    let out_dir = std::env::var("OUT_DIR")?;
    let out_path = Path::new(&out_dir)
        .join(bin_file_name)
        .with_extension("bin");

    std::fs::write(
        &out_path,
        bincode::serde::encode_to_vec(&bytecodes, bincode::config::standard())
            .expect("the bytecode map is serializable"),
    )
    .expect("the serialized bytecode is written to OUT_DIR");

    println!("cargo:rustc-env=CONTRACTS_DUMPED=1");
    Ok(())
}
