/// Shared JSON ownership rules for payload builders (M5, M7, B4).
///
/// Builders snapshot caller-owned collections so mutating the original data
/// after passing it cannot change the payload. Supported JSON inputs are maps
/// with string-convertible keys, lists, and primitives (string, bool, num, nil).
/// Maps and lists are copied recursively, including nested collections;
/// primitives are returned as-is. Builders are not thread-safe.
library;

/// Recursively snapshots a JSON-like value. Maps become `Map<String, Object?>`
/// (keys stringified), lists become fresh `List<Object?>`, and primitives pass
/// through unchanged.
Object? snapshotJsonValue(Object? value) {
  if (value is Map) {
    return {
      for (final entry in value.entries) '${entry.key}': snapshotJsonValue(entry.value),
    };
  }
  if (value is List) {
    return value.map(snapshotJsonValue).toList();
  }
  return value;
}

/// Snapshots a string-keyed map, or returns `null` for `null`.
Map<String, Object?>? snapshotJsonMap(Map<String, Object?>? map) => map == null
    ? null
    : {for (final entry in map.entries) entry.key: snapshotJsonValue(entry.value)};
