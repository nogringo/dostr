enum UploadStrategy {
  /// uploads to the first server that takes the blob, then has the others
  /// mirror it, and sends the blob to those that could not
  mirrorAfterSuccess,

  /// uploads to every server at once
  allSimultaneous,

  /// uploads to the first server that takes the blob, and to no other
  firstSuccess,
}
