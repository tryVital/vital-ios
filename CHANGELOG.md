# Changelog

## Unreleased

- HealthKit sample metadata now includes numeric values (e.g. `HKMetadataKeySyncVersion`, which Oura sets to the Unix timestamp of each write), written as strings. Integers have no decimal point or exponent. Boolean and String values are unchanged. Sleep stitching metadata is unaffected.
- JWT session verification now reports `VitalJWTAuthError.keychainInaccessible` when protected data is unavailable. Retry after protected data becomes available; the session is preserved without a reset. Consumers with exhaustive switches over `VitalJWTAuthError` must handle this new public case.
- The `identifyExternalUser` authentication callback must fetch and return credentials without invoking or awaiting SDK lifecycle operations (`signIn`, `signOut`, or `identifyExternalUser`), because session operations are serialized.
- `VitalClient.status` now reports `.pendingReauthentication` for a JWT user whose refresh token was revoked. `.signedIn` remains set for that user, and while the Keychain is temporarily inaccessible. `.signedIn` is no longer set, and `currentUserId` is `nil`, when the JWT credentials are missing or belong to a different user.
- The SDK now verifies the JWT session at launch and whenever protected data becomes available. A session whose credentials are missing or broken (e.g., after restoring a backup to a new device) is signed out automatically.
- `identifyExternalUser` with the current external user re-authenticates if the JWT credentials are missing or pending reauthentication, instead of returning early. Switching from an API-key session to a JWT sign-in, or to a different API-key user or environment, signs out the previous session first.
- Switching from an API-key session to a JWT sign-in fails with `VitalJWTAuthError.keychainInaccessible` before the first device unlock, and keeps the API-key session.
- `signOut()` completes even if the Keychain credentials cannot be deleted; the leftover credentials are discarded later and never sign the user back in. Credentials are now removed before sign-out cleanup runs, so in-flight work fails with `VitalClient.Error.notConfigured`. `signOut()` waits for any in-progress `identifyExternalUser`, so calling it from the `authenticate` callback deadlocks.
- Before the first device unlock, API calls throw `VitalJWTAuthError.keychainInaccessible` instead of `VitalKeychainError.interactionNotAllowed`.
- Reinstalling the app no longer restores the previous JWT session from leftover Keychain items.
- The deprecated `signIn(withRawToken:)` now persists the sign-in across launches even if the SDK was already configured, and signs out a previous API-key session first.
- The Health SDK now cleans up the previous user's anchors and sync progress for sign-outs that happened before it was first used.
- The Health SDK configuration is now stored outside the Keychain (it contains no secrets), so `VitalHealthKitClient.automaticConfiguration()` can set up HealthKit observers during app launch even when the app is launched in the background before the first device unlock. Previously, the Health SDK stayed unconfigured, without observers or background delivery, until the next launch. Existing configurations are migrated on the first launch with the Keychain accessible.
- The Health SDK now retries enabling HealthKit background delivery for sample types that failed to enable, when the app enters the foreground or protected data becomes available.
- `SyncProgress.SystemEventType` has a new case, `syncDeferredUntilFirstUnlock`, recorded when a sync is deferred until the device is first unlocked. Consumers with exhaustive switches over `SyncProgress.SystemEventType` must handle it.
- `SyncProgress.Resource.backgroundDelivery` reports the HealthKit background delivery frequency the resource is registered at, or `nil` before it is registered.
