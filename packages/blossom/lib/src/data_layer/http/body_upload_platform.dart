export 'body_upload.dart';

/// Exposes `createBodyUpload()` implemented per platform.
export 'body_upload_stub.dart'
    if (dart.library.js_interop) 'body_upload_web.dart';
