# Launch Before First Unlock

After a reboot, iOS can launch the app in the background before the user first unlocks the
device. HealthKit background delivery, BGProcessing tasks and iOS 15+ prewarming all do this.
Until first unlock, the files and Keychain items protected until first unlock are unreadable.
HealthKit data is unreadable whenever the device is locked, including after first unlock.

The SDK must use these launches to set up HealthKit observers, because HealthKit expects them
at every launch. It must not sync, and it must not act on state that it cannot read.

## Storage map

| Store | Protection | Readable before first unlock | Contents |
|---|---|---|---|
| Gist Storage (`VitalGistStorage`, `Application Support/io.tryvital.VitalCore`) | `.noFileProtection` | Yes | Startup params, Core sign-out epoch, legacy JWT gist, Health configuration, Health sign-out epoch, `SyncProgress`, workout stream worklist, user history |
| Keychain (`VitalSecureStorage`) | `accessibleAfterFirstUnlock` | No | JWT record, legacy Health configuration (before migration to Gist) |
| UserDefaults suite `tryVital` (`VitalBackStorage.live`) | App default, until first unlock | No: reads empty | Anchors, `LocalSyncState`, pause flag, historical backfill state, connected source flags |
| Workout stream staging (`WorkoutStreamStagingStore`) | App default | No | Staged stream pages |
| Protected data probe (`io.tryvital.VitalCore/protected_data_probe`) | `.completeFileProtectionUntilFirstUserAuthentication` | No, by design | Empty |
| HealthKit store | Managed by HealthKit | No, and not while locked | Health data |

UserDefaults does not fail before first unlock: it reads empty. Any code that treats a
missing value as "fresh state" will act on wrong state, and may write it back over the real
state.

Moving the UserDefaults state to Gist Storage would not help. HealthKit reads fail while the
device is locked, so a sync cannot run before first unlock regardless of where its state is.

## Launch sequence

1. The host app calls `VitalHealthKitClient.automaticConfiguration()` during app launch.
2. Accessing `VitalHealthKitClient.shared` binds it to the Core SDK. `SignOutCatchUp.catchUp`
   runs first, then the sign-out task is registered, then the unlock observers.
3. `HealthConfigurationStore.get()` reads the configuration from Gist Storage. It throws only
   if the configuration is still in the legacy Keychain item, which happens only on the first
   launch after upgrading from 1.9.1 or earlier.
4. `setConfiguration` runs synchronously. Before it returns, on the main thread, it starts the
   observer queries and enables background delivery for the sample types observed at the last
   authorization check, read from Gist Storage (`ObservedSampleTypesStore`). HealthKit requires
   the observer queries to be set up before `application(_:didFinishLaunchingWithOptions:)`
   returns. It then spawns:
   - `getLocalSyncState()`, which throws `VitalJWTAuthError.keychainInaccessible` before first
     unlock.
   - `checkBackgroundUpdates`, which checks the authorization status, and replaces the
     observers only if the set of observed types has changed. It stores the new set for the
     next launch. It reads only the in-memory configuration, HealthKit authorization status,
     the static list of observed sample types, Gist Storage and `BGTaskScheduler`. It must not
     read UserDefaults.
   - `scheduleUnnotifiedResourceRescue`, 1 second later.
5. `VitalClient.automaticConfiguration()` configures the Core SDK from startup params in Gist
   Storage. JWT session reconciliation is scheduled, and is deferred while the Keychain is
   inaccessible.

## Invariants

**Tracking protected data**
- `ProtectedDataTracker` (VitalCore, SPI) is the only place that observes protected data
  becoming available. Do not observe `protectedDataDidBecomeAvailableNotification` elsewhere
  for first-unlock work. Background delivery enablement is the exception: it retries on every
  unlock, since HealthKit can fail it whenever the device is locked.
- `isAvailable` runs the probe. Use it for guards.
- `isAvailable(orOnceAvailable:)` registers work to run once protected data becomes
  available, and returns `false`. If protected data is already available, it returns `true`
  and the handler never runs: the caller must handle that case itself, since its own failed
  attempt may have raced the unlock.
- Handlers run once, on the unlock notification, on entering the foreground (which covers a
  notification missed while suspended), or on the main queue after any `isAvailable` check
  finds protected data available. They never run synchronously inside `isAvailable`, because
  callers may hold locks that the handlers need.
- Register work only after recording what it must pick up. The tracker registers the handler
  before probing, so a handler registered while unavailable cannot be missed.
- Inject the tracker in tests: `Current.protectedData`, `VitalHealthKitClient.protectedData`,
  and `DeferredDefaultsClean(protectedData:)`.

**Observer setup**
- `setConfiguration` must stay synchronous, and must execute the observer queries before it
  returns, without an async hop, and without waiting on the network, the Keychain, UserDefaults
  or HealthKit authorization status. The authorization status cannot be read synchronously, so
  the observed set comes from Gist Storage.
- On the first launch with background delivery, there is no stored set, and the observers are
  set up asynchronously after the authorization check. The app is in the foreground then,
  asking for permissions.
- The observed set is every sample type whose authorization was asked for
  (`askedPermissions`). Not `determinedObjectTypes`: it stops at the first determined
  optional type of a resource, and that type varies between launches, which would replace the
  launch observers every launch.
- Before first unlock, `checkBackgroundUpdates` keeps the observers set up at launch, since
  HealthKit may report authorization as undetermined. Resuming after unlock checks again.
- `checkBackgroundUpdates` submits the BGProcessing task on every check, including when the
  observed set is unchanged, so that a broken chain of processing tasks is repaired.
- Observers are started synchronously only on the main thread. App launch runs there. Starting
  them asynchronously from elsewhere could replace the observers set up by the check.
- Everything `checkBackgroundUpdates` needs must be readable before first unlock. Do not add
  a UserDefaults or Keychain read to this path. Store new inputs in Gist Storage.
- Enabling background delivery commonly fails before first unlock. Failures are retried on
  `protectedDataDidBecomeAvailableNotification` and on foreground.

**Sync**
- Sync must not read or write UserDefaults sync state before first unlock. The gate is
  `VitalHealthKitClient.protectedData.isAvailable`, and it is checked in:
  - `run(_:_:mode:)`: the resource is recorded in `resourcesDeferredUntilUnlock`, then
    `syncDeferredResources` is registered with the tracker, and the sync returns `.skipped`.
  - `nudgeHistory`: returns without starting history.
  - `getLocalSyncState`: throws `VitalJWTAuthError.keychainInaccessible`, which sync records
    as an expected failure, and which public callers such as `connect()` see as well.
- The gate runs before `canStartSync`, because the pause flag is itself in UserDefaults and
  reads `false` before first unlock.
- A skipped sync must not move anchors forward. The HealthKit completion handler is still
  called, and the samples are picked up by a later sync.
- `getLocalSyncState` must never create a new `LocalSyncState` from an empty read. A new state
  starts the backfill over from now, and turns on windowed history.

- `connect()` and `disconnect()` fail with `keychainInaccessible` before first unlock, before
  changing the connection on the backend, since the outcome cannot be applied to sync state.
- Some paths outside sync still touch UserDefaults before first unlock: the
  `pauseSynchronization` setter and getter, `connectionStatus` (read by the unnotified-resource
  rescue and the public publisher), and the Core connected-source flag. None of them create
  sync state. A pause set before first unlock may not persist.

**Resuming after unlock**
- When the Health SDK binds, `resumeSyncOnUnlock` registers `resumeSyncDeferredUntilUnlock`
  with the tracker. If protected data is already available at launch, nothing is registered.
- `resumeSyncDeferredUntilUnlock` runs once. It publishes the connection status again:
  `connectionStatus` reads sync state, which read empty before.
- It then requires a configured and signed-in SDK, since the in-memory configuration outlives
  sign-out. Sign-out (`resetAutoSync`) forgets the deferred resources.
- It revalidates `LocalSyncState`, calls `checkBackgroundUpdates` again, and syncs the
  deferred resources inside `withUIKitBackgroundTask`.
- Each deferred sync also registers `syncDeferredResources`, after recording its resource.
  If protected data became available in between, `run` syncs the deferred resources itself.
- Calling `checkBackgroundUpdates` again is safe: calls are serialized, because it suspends
  between reading and replacing the observer task. It rebuilds observers only if the set of
  active resources or determined object types has changed. It covers HealthKit reporting
  authorization as undetermined before first unlock, if it does.
- The deferred set is in memory. If the process dies before unlock, the next launch's
  observer callouts and unnotified-resource rescue cover it.

**Clearing UserDefaults**
- Sign-out (Core and Health) and the Health sign-out catch-up clear the `tryVital` suite with
  `VitalBackStorage.clean`. Before first unlock, the clear may not persist.
- `DeferredDefaultsClean` handles this: a clear before first unlock also sets
  `vital_pending_defaults_clean` in Gist Storage. Once protected data is available, the clear
  is repeated before the next access to the suite, and the flag is removed.
- Every closure in `VitalBackStorage.live` must call `performIfNeeded()` before touching
  UserDefaults. This is what guarantees that nothing reads the previous user's state after
  unlock. Do not add another UserDefaults suite or a direct `UserDefaults` access without it.
- The repeated clear runs at most once per process, so it cannot wipe state written after it,
  even if the flag cannot be removed.

**Probe**
- `ProtectedDataProbe` writes a file, rather than reading `UIApplication.isProtectedDataAvailable`:
  that flag reflects `complete` protection, which is lost every time the device locks, and is
  main-thread only.
- A positive result is cached for the process lifetime: once available, the protected data
  stays available until reboot.
- The probe reads the file if it exists, and otherwise creates it. Both fail before first
  unlock. Do not change its protection class, and do not delete it in sign-out cleanup.
- Apps whose default file protection is `complete` may have UserDefaults that are unreadable
  whenever the device is locked. The probe does not detect this.

**Core SDK**
- Keychain items are `accessibleAfterFirstUnlock`, so a successful read means the Keychain
  stays readable until reboot.
- Startup params in Gist Storage are the install-scoped record of the sign-in. Status and
  `currentUserId` trust them when the Keychain is inaccessible.
- `identifyExternalUser` with the same external user (per startup params) and an unreadable
  Keychain is a no-op. Only an unreadable Keychain counts: a broken record that fails to be
  deleted also reports `keychainInaccessible`, and must still fail.
- Migration of Keychain secrets in `automaticConfiguration`, and JWT reconciliation, register
  a retry with the tracker when the Keychain is inaccessible. Repeated migration attempts
  register one retry. If protected data is available by the time they register, they retry
  once right away: a broken record that fails to be deleted also reports
  `keychainInaccessible`, so retrying more would loop.
- Session operations hold the session gate. `signOut()` from the `identifyExternalUser`
  authenticate closure runs inside a sign-out barrier scope instead, since the gate is taken.
  The scope covers only the closure, and only reaches tasks that inherit its task-local
  value: the closure itself, and `Task {}` created in it. A sign-out from `Task.detached` or
  another queue waits for the gate, so the closure must not await it. Identification waits for every sign-out admitted by the
  scope before it continues. A sign-out started after the closure returns acquires the gate.

## Timings

| What | Value | Where |
|---|---|---|
| Budget for each HealthKit background delivery, including stream drain | 20 seconds | `backgroundSyncBudget` |
| Unnotified-resource rescue | 1 second after launch or `ask`, bounded by 20 seconds | `scheduleUnnotifiedResourceRescue` |
| Foreground history after moving to the background | Cancelled after 20 seconds | `HistoricalBackfillCoordinator.appStateDidChange` |
| BGProcessing | At least 6 hours apart; requires power and network | `submitProcessingTasks` |
| `LocalSyncState` revalidation | Backend `expires_in`, default 4 hours | `getLocalSyncState` |

The HealthKit completion handler must be called for every delivery, including skipped ones.
The 20-second budget keeps the SDK inside the time HealthKit allows for the callback.

## Known gaps

- On the first launch after upgrading from 1.9.1 or earlier, before first unlock, the Health
  configuration is still in the Keychain. The Health SDK stays unconfigured until the next
  launch.

## Testing on a device

The simulator does not enforce file protection. To test:

1. Install a build with background delivery enabled and permissions granted.
2. Reboot the device, and do not unlock it.
3. Trigger a background launch, e.g. by saving a sample from a paired Apple Watch.
4. Unlock, then check the SDK logs (sources `ProtectedData`, `Sync`, `EnableBgDelivery`,
   `Identify`) for: observers registered at launch, syncs deferred, and deferred syncs run
   after unlock.
