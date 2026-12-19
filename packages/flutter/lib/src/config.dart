import 'package:flutter/foundation.dart';

/// Where `DostrFlutter` saves the accounts unless given an `accountsKey`. It is
/// the same in every app.
const defaultAccountsKey = kDebugMode
    ? 'dev_ndk_flutter_accounts'
    : 'ndk_flutter_accounts';
