# Changelog

## 0.1.0

Initial release of `apns_kit`, the Dart implementation of apns-kit (design inspired
by Pushy; not a fork).

- HTTP/2 APNs client with token-based (`.p8`, ES256) and certificate-based auth.
- Standard push notifications, all 12 `apns-push-type` values, Live Activities
  (start/update/end, push-to-start), broadcast push, and channel management.
- Payload builders with defensive snapshots; typed `ApnsExpiration`; `copyWith`.
- Bounded connection pool: capacity-aware selection, acquisition queue/deadline
  bounds, response-body size limit, client-side stream cap.
- Caller-driven cancellation (`ApnsCancellation`) with stream-only reset and
  delivery-unknown semantics; ambiguous outcomes are never auto-replayed.
- Validating mock APNs server for offline tests.
