# Changelog

## Unreleased

- JWT session verification now reports `VitalJWTAuthError.keychainInaccessible` when protected data is unavailable. Retry after protected data becomes available; the session is preserved without a reset. Consumers with exhaustive switches over `VitalJWTAuthError` must handle this new public case.
- The `identifyExternalUser` authentication callback must fetch and return credentials without invoking or awaiting SDK lifecycle operations (`signIn`, `signOut`, or `identifyExternalUser`), because session operations are serialized.
