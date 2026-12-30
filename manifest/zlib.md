# fan.zlib — raw deflate/inflate limits

`fan.zlib` exposes raw deflate/inflate primitives used by WebSocket permessage-deflate and gzip helpers. Raw inflation starts with a bounded allocation and caps decompressed output at 64 MiB. Capacity growth checks overflow and refuses output beyond the cap.

A raw stream that ends with input exhaustion without `Z_STREAM_END` is rejected as truncated, while the RFC 7692 sync-flush trailer remains accepted for permessage-deflate workflows.

## Tests

`tests/lua/test_zlib.lua` covers round trips, binary data, compression levels, gzip framing, truncated streams, sync flush, and the decompressed-size cap. The suite passes in normal and ASan modes.
