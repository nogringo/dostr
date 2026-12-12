/// Whether the sockets are opened by a browser.
///
/// Chrome holds back each socket a page opens, up to 5 seconds before its
/// handshake, once about 16 are opening at once or failures outnumber recent
/// successes 16 to 1. See `WebSocketPerProcessThrottler` in Chromium.
const bool inBrowser = bool.fromEnvironment('dart.library.js_interop');

/// How long a socket may take to open: 4 seconds, and 8 in a browser, where it
/// may be held back up to 5 seconds before its handshake.
const Duration defaultWebSocketConnectTimeout = inBrowser
    ? Duration(seconds: 8)
    : Duration(seconds: 4);

/// How many sockets may be opening at once: 8 in a browser, which then holds
/// none back for long, and no limit elsewhere.
const int? defaultMaxOpeningSockets = inBrowser ? 8 : null;

/// How long a REQ leaves alone a relay it could not reach. A publish always
/// tries again.
const Duration defaultUnreachableRelayRetryAfter = Duration(minutes: 1);

/// The wait before the second attempt to bring back a dropped connection. The
/// first attempt is immediate.
const Duration reconnectInitialDelay = Duration(milliseconds: 500);

/// The longest wait between two attempts to bring back a dropped connection:
/// 4 seconds, and 30 in a browser, where each failed attempt holds back the
/// next sockets of the page.
const Duration defaultReconnectMaximumDelay = inBrowser
    ? Duration(seconds: 30)
    : Duration(seconds: 4);

/// How long a dropped connection is retried before its requests are given up.
const Duration defaultReconnectGiveUpAfter = Duration(hours: 1);

/// How long a socket that came back must live for its next drop to be retried
/// at once. One that drops sooner waits for the next step of its backoff.
const Duration reconnectStableAfter = Duration(seconds: 10);

/// How long an anonymous connection stays open with nothing to do.
const Duration defaultAnonymousIdleTimeout = Duration(minutes: 1);

/// How long a connection bound to an identity stays open with nothing to do.
/// It is longer than [defaultAnonymousIdleTimeout] because opening it again
/// means authenticating again.
const Duration defaultAuthenticatedIdleTimeout = Duration(minutes: 5);

/// How many REQs a connection keeps open at once when its relay does not say.
const int defaultMaxSubscriptionsPerConnection = 20;

/// How long a `SubscriptionLimit` or a `MessageLengthLimit` may take to
/// answer.
const Duration subscriptionLimitTimeout = Duration(seconds: 2);
