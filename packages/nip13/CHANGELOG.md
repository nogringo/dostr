## 0.1.0

 - Initial release, moved out of the `ndk` package. `Nip13` replaces the `ProofOfWork` usecase.
 - `mineEvent` takes a `cancel` future, which kills the mining isolate and throws a `MiningCancelledException`. It has no limit by default instead of 1,000,000 tries, which failed 38% of the time at a difficulty of 20. Past `maxIterations` tries, it throws a `MiningLimitReachedException`. Both are a `MiningException` instead of a bare `Exception`. A target outside 0 to 256 throws a `RangeError`, since no id can meet it.
 - On the web, `mineEvent` mines in slices of 16 ms and lets the event loop run between them, so the page keeps rendering and handling input. It used to block the main thread until done.
 - `mineEvent` counts the nonce up from 0 instead of drawing it from 2^32 values. From a difficulty of 32, no 32-bit nonce met the target at least a third of the time, and mining then never ended.
 - `meetsMinimum` checks an event against the minimum a client requires, and rejects one that commits to a lower target even when its id has the bits, as NIP-13 allows. `requireCommitment` also rejects an event that commits to no target.
 - `calculateCommitment` is gone: use `BigInt.one << getDifficulty(id)`.
 - `validateEvent` is gone, since it accepted an event with no `nonce` tag: use `meetsMinimum` with the minimum you require.
 - `getDifficulty` stops counting at the first character that is not a hex digit, so checking an event with a malformed id no longer throws a `FormatException`.
