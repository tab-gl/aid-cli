//! Semver range compatibility checks for declared vs. installed SDK versions.

type CoreVersion = (u64, u64, u64);

fn parse_core(raw: &str) -> Option<(CoreVersion, bool)> {
    let trimmed = raw.trim();
    let trimmed = trimmed.strip_prefix('v').unwrap_or(trimmed);
    let without_build = trimmed.split('+').next()?;
    let (core, is_prerelease) = match without_build.split_once('-') {
        Some((core, pre)) if !pre.is_empty() => (core, true),
        Some(_) => return None,
        None => (without_build, false),
    };
    let mut parts = core.split('.');
    let major = parts.next()?.parse::<u64>().ok()?;
    let minor = parts.next()?.parse::<u64>().ok()?;
    let patch = parts.next()?.parse::<u64>().ok()?;
    if parts.next().is_some() {
        return None;
    }
    Some(((major, minor, patch), is_prerelease))
}

fn parse_plain(raw: &str) -> Option<CoreVersion> {
    let (version, is_prerelease) = parse_core(raw)?;
    if is_prerelease {
        None
    } else {
        Some(version)
    }
}

/// Check whether `version` satisfies a single npm-style semver comparator `range`.
///
/// Supported comparators: `*`, `latest`, `x.y.z`, `=x.y.z`, `^x.y.z`, `~x.y.z`,
/// `>=x.y.z`, `<=x.y.z`, `>x.y.z`, `<x.y.z`.
///
/// Returns `None` when the comparator or installed version is outside the
/// supported subset (for example compound ranges, `workspace:*`, or `file:`).
pub fn range_compatibility(range: &str, version: &str) -> Option<bool> {
    let trimmed = range.trim();
    if trimmed.is_empty() {
        return None;
    }
    if trimmed == "*" || trimmed.eq_ignore_ascii_case("latest") {
        return Some(true);
    }

    let (actual, actual_pre) = parse_core(version)?;

    if let Some(rest) = trimmed.strip_prefix(">=") {
        let expected = parse_plain(rest)?;
        return Some(actual > expected || (actual == expected && !actual_pre));
    }
    if let Some(rest) = trimmed.strip_prefix("<=") {
        let expected = parse_plain(rest)?;
        return Some(actual <= expected);
    }
    if let Some(rest) = trimmed.strip_prefix('>') {
        let expected = parse_plain(rest)?;
        return Some(actual > expected);
    }
    if let Some(rest) = trimmed.strip_prefix('<') {
        let expected = parse_plain(rest)?;
        return Some(actual < expected || (actual == expected && actual_pre));
    }
    if let Some(rest) = trimmed.strip_prefix('^') {
        let expected = parse_plain(rest)?;
        let above_floor = actual > expected || (actual == expected && !actual_pre);
        let below_ceiling = if expected.0 > 0 {
            actual.0 == expected.0
        } else if expected.1 > 0 {
            actual.0 == 0 && actual.1 == expected.1
        } else {
            actual == expected && !actual_pre
        };
        return Some(above_floor && below_ceiling);
    }
    if let Some(rest) = trimmed.strip_prefix('~') {
        let expected = parse_plain(rest)?;
        let above_floor = actual > expected || (actual == expected && !actual_pre);
        return Some(above_floor && actual.0 == expected.0 && actual.1 == expected.1);
    }

    let exact_raw = trimmed.strip_prefix('=').unwrap_or(trimmed);
    let (expected, expected_pre) = parse_core(exact_raw)?;
    if expected_pre || actual_pre {
        return Some(
            exact_raw
                .trim()
                .strip_prefix('v')
                .unwrap_or(exact_raw.trim())
                == version.trim().strip_prefix('v').unwrap_or(version.trim()),
        );
    }
    Some(actual == expected)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn caret_enforces_both_lower_and_upper_bounds() {
        assert_eq!(range_compatibility("^1.2.3", "1.2.3"), Some(true));
        assert_eq!(range_compatibility("^1.2.3", "1.9.0"), Some(true));
        assert_eq!(range_compatibility("^1.2.3", "1.2.2"), Some(false));
        assert_eq!(range_compatibility("^1.2.3", "1.0.0"), Some(false));
        assert_eq!(range_compatibility("^1.2.3", "2.0.0"), Some(false));
        assert_eq!(range_compatibility("^0.2.3", "0.2.5"), Some(true));
        assert_eq!(range_compatibility("^0.2.3", "0.2.2"), Some(false));
        assert_eq!(range_compatibility("^0.2.3", "0.3.0"), Some(false));
        assert_eq!(range_compatibility("^0.0.3", "0.0.3"), Some(true));
        assert_eq!(range_compatibility("^0.0.3", "0.0.4"), Some(false));
    }

    #[test]
    fn tilde_enforces_lower_and_minor_bounds() {
        assert_eq!(range_compatibility("~1.2.3", "1.2.3"), Some(true));
        assert_eq!(range_compatibility("~1.2.3", "1.2.9"), Some(true));
        assert_eq!(range_compatibility("~1.2.3", "1.2.0"), Some(false));
        assert_eq!(range_compatibility("~1.2.3", "1.3.0"), Some(false));
    }

    #[test]
    fn comparison_and_wildcard_ranges_work() {
        assert_eq!(range_compatibility(">=1.2.0", "1.2.0"), Some(true));
        assert_eq!(range_compatibility(">=1.2.0", "1.2.0-rc.1"), Some(false));
        assert_eq!(range_compatibility(">=1.2.0", "2.0.0"), Some(true));
        assert_eq!(range_compatibility(">1.2.0", "1.2.0"), Some(false));
        assert_eq!(range_compatibility(">1.2.0", "1.2.1"), Some(true));
        assert_eq!(range_compatibility("<=1.2.0", "1.2.0"), Some(true));
        assert_eq!(range_compatibility("<=1.2.0", "1.2.0-rc.1"), Some(true));
        assert_eq!(range_compatibility("<=1.2.0", "1.2.1"), Some(false));
        assert_eq!(range_compatibility("<1.2.0", "1.1.9"), Some(true));
        assert_eq!(range_compatibility("<1.2.0", "1.2.0"), Some(false));
        assert_eq!(range_compatibility("*", "3.4.5"), Some(true));
        assert_eq!(range_compatibility("latest", "3.4.5"), Some(true));
        assert_eq!(range_compatibility("=1.2.3", "1.2.3"), Some(true));
        assert_eq!(range_compatibility("1.2.3", "1.2.4"), Some(false));
    }

    #[test]
    fn unsupported_ranges_return_none() {
        assert_eq!(range_compatibility(">=1.0.0 <2.0.0", "1.2.0"), None);
        assert_eq!(range_compatibility("workspace:*", "1.2.0"), None);
        assert_eq!(range_compatibility("file:../sdk", "1.2.0"), None);
        assert_eq!(range_compatibility("1.2", "1.2.0"), None);
        assert_eq!(range_compatibility("", "1.2.0"), None);
    }
}
