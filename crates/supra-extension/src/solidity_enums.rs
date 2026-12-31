//! Test support: checks a native enum against the Solidity enum it mirrors.
//!
//! The registry's enums cross the ABI as `uint8`, so the bindings `sol!` generates from the JSON
//! ABI (`supra_contract_bindings`) carry no variant names, and nothing in the build compares a
//! native mirror such as [`crate::transactions::automation_record::AutomationTaskRemovalReason`]
//! with its Solidity definition (Entropy-Foundation/smr-moonshot#4923). The Forge artifacts the
//! build script writes hold no AST either, so the variants are read from the Solidity source.

use std::fmt::Debug;

/// `LibCommon.sol`, which defines every enum the registry's ABI carries as `uint8`. The path is
/// the build's `dapp_path` (`compile_config.toml`) followed by the source's place in the project.
const LIB_COMMON_SOURCE: &str = concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../solidity/supra_contracts/src/libraries/LibCommon.sol"
);

/// Returns the variant names of the Solidity enum `enum_name` defined in `LibCommon.sol`, in
/// declaration order, which is the order of their `uint8` values.
///
/// Panics if the source cannot be read or defines `enum_name` other than exactly once, so that a
/// renamed or moved enum fails the caller's test instead of comparing against nothing.
pub(crate) fn lib_common_enum_variants(enum_name: &str) -> Vec<String> {
    let source = std::fs::read_to_string(LIB_COMMON_SOURCE)
        .unwrap_or_else(|e| panic!("{LIB_COMMON_SOURCE} is readable: {e}"));
    enum_variants(&source, enum_name)
        .unwrap_or_else(|| panic!("LibCommon.sol defines enum {enum_name} exactly once"))
}

/// Returns the variant names of the enum `enum_name` declared in the Solidity `source`, in
/// declaration order, or `None` unless `source` declares it exactly once.
fn enum_variants(source: &str, enum_name: &str) -> Option<Vec<String>> {
    let source = strip_comments(source);
    let mut bodies = source
        .match_indices("enum")
        // `enum` is a keyword only when no identifier character precedes it.
        .filter(|(at, _)| {
            !source[..*at]
                .chars()
                .next_back()
                .is_some_and(|ch| ch.is_alphanumeric() || ch == '_' || ch == '$')
        })
        .filter_map(|(at, _)| enum_body(&source[at..], enum_name));
    let body = bodies.next()?;
    if bodies.next().is_some() {
        return None;
    }
    Some(
        body.split(',')
            .map(str::trim)
            .filter(|variant| !variant.is_empty())
            .map(str::to_owned)
            .collect(),
    )
}

/// If `text` starts with the declaration `enum <enum_name> {`, returns the text between its
/// braces. Returns `None` for any other `enum` occurrence, such as another enum's declaration or
/// an identifier that contains `enum`.
fn enum_body<'a>(text: &'a str, enum_name: &str) -> Option<&'a str> {
    let rest = text.strip_prefix("enum")?;
    // `enum` is a keyword only when followed by whitespace.
    if !rest.starts_with(char::is_whitespace) {
        return None;
    }
    let rest = rest.trim_start().strip_prefix(enum_name)?;
    let rest = rest.trim_start().strip_prefix('{')?;
    let end = rest.find('}')?;
    Some(&rest[..end])
}

/// Removes `//` line comments and `/* */` block comments, so that a comment inside an enum body
/// is not read as a variant. String literals (`"..."` and `'...'`, with backslash escapes) are
/// copied unchanged, so that `//` or `/*` inside one does not start a comment.
fn strip_comments(source: &str) -> String {
    let mut out = String::with_capacity(source.len());
    let mut rest = source;
    while !rest.is_empty() {
        if let Some(quote) = rest.chars().next().filter(|ch| *ch == '"' || *ch == '\'') {
            let end = string_literal_len(rest, quote);
            out.push_str(&rest[..end]);
            rest = &rest[end..];
        } else if let Some(after) = rest.strip_prefix("//") {
            // Keep the newline, so that tokens on either side of the comment stay separate.
            rest = after.find('\n').map_or("", |end| &after[end..]);
        } else if let Some(after) = rest.strip_prefix("/*") {
            rest = after.find("*/").map_or("", |end| &after[end + 2..]);
            out.push(' ');
        } else {
            let ch = rest.chars().next().expect("rest is not empty");
            out.push(ch);
            rest = &rest[ch.len_utf8()..];
        }
    }
    out
}

/// Length in bytes of the string literal at the start of `text`, which opens with `quote`: up
/// to and including the closing quote, or all of `text` if the literal is unterminated.
fn string_literal_len(text: &str, quote: char) -> usize {
    let mut chars = text.char_indices().skip(1);
    while let Some((at, ch)) = chars.next() {
        if ch == '\\' {
            chars.next();
        } else if ch == quote {
            return at + ch.len_utf8();
        }
    }
    text.len()
}

/// Asserts that the native enum `T` decodes the Solidity enum `solidity_enum` of `LibCommon.sol`:
/// `expected` lists, in the native mapping's order, each Solidity variant name with the native
/// variant its `uint8` value must decode to.
///
/// Fails if the Solidity enum's variants differ from `expected`'s names in name, order or number,
/// if a value `0..n` decodes to a different native variant, or if the first value past the last
/// variant decodes at all.
pub(crate) fn assert_mirrors_lib_common_enum<T, E>(solidity_enum: &str, expected: &[(&str, T)])
where
    T: TryFrom<u8, Error = E> + PartialEq + Debug,
    E: Debug,
{
    let solidity_variants = lib_common_enum_variants(solidity_enum);
    let expected_names: Vec<&str> = expected.iter().map(|(name, _)| *name).collect();
    assert_eq!(
        solidity_variants, expected_names,
        "LibCommon.{solidity_enum} and its native mirror list the same variants in the same order; \
         update the native enum and its TryFrom<u8> together with the Solidity enum"
    );

    for (value, (name, variant)) in expected.iter().enumerate() {
        let value = u8::try_from(value).expect("a Solidity enum has at most 256 variants");
        let decoded = T::try_from(value)
            .unwrap_or_else(|e| panic!("{solidity_enum}.{name} ({value}) decodes: {e:?}"));
        assert_eq!(&decoded, variant, "{solidity_enum}.{name} ({value})");
    }

    let past_end = u8::try_from(expected.len()).expect("a Solidity enum has at most 256 variants");
    assert!(
        T::try_from(past_end).is_err(),
        "{past_end} is not a {solidity_enum} value and must not decode"
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Every enum declared in `LibCommon.sol` is found, so a test naming one of them reads the
    /// variants rather than an empty list.
    #[test]
    fn reads_every_lib_common_enum() {
        for (name, variants) in [
            (
                "CycleState",
                &["READY", "STARTED", "FINISHED", "SUSPENDED"][..],
            ),
            ("TaskState", &["PENDING", "ACTIVE", "CANCELLED"][..]),
            ("TaskType", &["UST", "GST"][..]),
            ("TaskRemovalReason", &["ERROR", "CONFIG_UPDATE"][..]),
            // Ordinals 0 to 3 match the Move registry's skip reasons and are append-only:
            // indexers decode them from TaskRemovalSkipped's log data.
            (
                "TaskRemovalSkipReason",
                &[
                    "TASK_NOT_FOUND",
                    "CYCLE_NOT_STARTED",
                    "STALE_CYCLE_INDEX",
                    "ADMITTED_BY_GAS_CONFIG",
                ][..],
            ),
            ("RefundPolicy", &["PARTIAL", "FULL"][..]),
        ] {
            assert_eq!(lib_common_enum_variants(name), variants, "{name}");
        }
    }

    #[test]
    fn comments_inside_an_enum_body_are_not_variants() {
        let source = "enum A {\n  X, // first, still a comment\n  /* the, second */ Y\n}";
        assert_eq!(
            enum_variants(source, "A"),
            Some(vec!["X".into(), "Y".into()])
        );
    }

    #[test]
    fn an_enum_whose_name_extends_the_requested_one_is_not_a_match() {
        let source = "enum AB { Z }\nenum A { X }";
        assert_eq!(enum_variants(source, "A"), Some(vec!["X".into()]));
        assert_eq!(enum_variants(source, "AB"), Some(vec!["Z".into()]));
    }

    #[test]
    fn an_enum_declared_twice_or_not_at_all_is_not_read() {
        assert_eq!(enum_variants("enum A { X }\nenum A { Y }", "A"), None);
        assert_eq!(enum_variants("enum B { X }", "A"), None);
    }

    #[test]
    fn an_identifier_containing_enum_is_not_a_declaration() {
        assert_eq!(enum_body("enumerable A { X }", "A"), None);
    }

    #[test]
    fn an_identifier_ending_in_enum_is_not_a_declaration() {
        assert_eq!(enum_variants("fooenum A { X }", "A"), None);
        assert_eq!(
            enum_variants("foo_enum A { X }\nenum A { Y }", "A"),
            Some(vec!["Y".into()])
        );
    }

    /// `//` and `/*` inside a string literal, escaped quotes included, start no comment, so the
    /// enum after them is still read.
    #[test]
    fn comment_markers_inside_string_literals_are_not_comments() {
        let source = concat!(
            "string constant URL = \"https://example.org/*\";\n",
            "string constant Q = 'it\\'s // here';\n",
            "enum A { X, Y }\n",
        );
        assert_eq!(
            enum_variants(source, "A"),
            Some(vec!["X".into(), "Y".into()])
        );
    }
}
