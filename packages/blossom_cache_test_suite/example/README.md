# Example

Add the suite as a dev dependency:

```yaml
dev_dependencies:
  blossom_cache_test_suite: ^0.1.0
```

Then run it against your backend, with a new empty cache for each test, and a way to reopen it on the same storage:

```dart
import 'dart:io';

import 'package:blossom_cache_test_suite/blossom_cache_test_suite.dart';
import 'package:my_blossom_cache/my_blossom_cache.dart';
import 'package:test/test.dart';

void main() {
  runBlossomCacheTestSuite(
    name: 'MyBlossomCache',
    createCache: () async {
      final dir = await Directory.systemTemp.createTemp();
      addTearDown(() => dir.delete(recursive: true));
      return open(dir);
    },
    reopenCache: (cache) async {
      await (cache as MyBlossomCache).close();
      return open(cache.directory);
    },
  );
}

Future<MyBlossomCache> open(Directory dir) async {
  final cache = await MyBlossomCache.open(dir);
  addTearDown(cache.close);
  return cache;
}
```
