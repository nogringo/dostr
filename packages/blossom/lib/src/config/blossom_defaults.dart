/// How long a signed kind 24242 event stays valid [BUD-11].
const Duration defaultBlossomAuthExpiration = Duration(minutes: 5);

/// How long a server may send nothing: before its answer starts, then between
/// two parts of it. It is how long it may take nothing of an upload too.
const Duration defaultBlossomResponseTimeout = Duration(seconds: 10);
