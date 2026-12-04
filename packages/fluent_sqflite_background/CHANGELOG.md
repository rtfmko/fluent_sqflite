## 2.0.0-dev.4 (pre-release for testing)

* First version: `FluentBackgroundSync.initialize`, `schedule`, `syncWhenOnline`, `cancel`, `handleTasks`, `runTask`
  on top of `workmanager` 0.10; `FluentBackgroundBudget` per platform (iOS 25 s, Android 9 min by default).
* `unmeteredOnly` on `schedule` / `syncWhenOnline` (Wi-Fi / unmetered networks, Android).
