import 'dart:io';

/// Fixture-availability guard for repository-only tests.
///
/// Policy: the published Dart package ships `test/` but NOT the gitignored
/// `test/certs/` fixtures. In the repository the fixtures MUST be generated
/// (a missing fixture fails loudly); only in a published package (no
/// `scripts/generate-test-fixtures.sh` alongside) do these tests skip, so
/// `dart test` on the artifact runs reduced coverage rather than failing.
///
/// Returns true when fixtures are present (run the tests). Returns false in the
/// artifact context (skip). Throws in the repository when fixtures are missing.
bool certsAvailable() {
  if (File('test/certs/server.pem').existsSync()) {
    return true;
  }
  if (File('../scripts/generate-test-fixtures.sh').existsSync()) {
    throw StateError(
        'test/certs/ fixtures are missing; run scripts/generate-test-fixtures.sh');
  }
  return false; // published package: fixtures not shipped, reduced testing
}
