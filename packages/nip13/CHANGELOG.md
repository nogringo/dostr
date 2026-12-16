## 0.1.0

 - Initial release, moved out of the `ndk` package. `Nip13` replaces the `ProofOfWork` usecase.
 - `mineEvent` takes a `cancel` future, which kills the mining isolate and throws a `MiningCancelledException`. It has no limit by default instead of 1,000,000 tries, which failed 38% of the time at a difficulty of 20. Past `maxIterations` tries, it throws a `MiningLimitReachedException`. Both are a `MiningException` instead of a bare `Exception`. A target outside 0 to 256 throws a `RangeError`, since no id can meet it, and so does a `maxIterations` below 1, which gave up before the first try.
 - `mineEvent` is about twice as fast: it serializes the event once and rewrites only the nonce between two tries, where it built and hashed a new event for each one.
 - `isolates` shares the nonces out across that many isolates, which mine about that many times faster on as many cores. The web ignores it.
 - On the web, `mineEvent` mines in slices of 8 ms and lets the event loop run between them, so the page keeps rendering and handling input. It used to block the main thread until done.
 - `mineEvent` counts the nonce up from 0 instead of drawing it from 2^32 values. From a difficulty of 32, no 32-bit nonce met the target at least a third of the time, and mining then never ended.
 - `meetsMinimum` checks an event against the minimum a client requires, and rejects one that commits to a lower target even when its id has the bits, as NIP-13 allows. `requireCommitment` also rejects an event that commits to no target.
 - `getTargetDifficultyFromEvent` reads only a decimal target: `0x20`, ` 20` or `+20` count as no target, where they read as 32 or 20. It reads only the first `nonce` tag: when that one has no target, a later `nonce` tag no longer gives one.
 - `Nip13` is an `abstract final class`, since it only has static methods.
 - `calculateCommitment` is gone: use `BigInt.one << getDifficulty(id)`.
 - `validateEvent` is gone, since it accepted an event with no `nonce` tag: use `meetsMinimum` with the minimum you require.
 - `getDifficulty` stops counting at the first character that is not a hex digit, so checking an event with a malformed id no longer throws a `FormatException`.
