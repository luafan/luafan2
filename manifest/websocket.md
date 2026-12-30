# fan.websocket — WebSocket framing and server API

`fan.websocket` provides the server-side RFC 6455 API over the Lua TCP backend and the C HTTPD backend. Client-to-server frames must be masked; control frames are non-fragmented and limited to 125 bytes.

## Safety limits

Both frame implementations cap a single frame and assembled message at 64 MiB. Fragmented messages maintain a running total, so fragmented input cannot grow without bound. Server-side Lua `ping`, `pong`, and `close` reject control payloads over 125 bytes. The C encoder rejects invalid control-frame FIN/RSV/length combinations.

## RFC 6455 close + text validation

Both backends validate inbound CLOSE frames per §5.5.1/§7.4.1: the payload must be empty or carry a 2-byte status code (a 1-byte payload is a protocol error), the code must not be reserved (1004–1006 or 1015–2999, or outside 1000–4999), and any reason must be valid UTF-8. On violation the connection is dropped **without echoing** the bad close. TEXT messages are validated as UTF-8 (after any permessage-deflate inflate) per §8.1; invalid text fails the connection with close code 1007. Locally generated CLOSE frames apply the same code/reason/size validation; if queuing a locally generated CLOSE fails, the C backend still marks the connection closed and schedules deferred teardown before returning the write error.

## Tests

`tests/lua/test_websocket.lua` covers masked-frame enforcement, oversized fragmented messages, oversized C and Lua control frames, reserved/short CLOSE rejection and valid CLOSE echo on both backends, invalid-UTF-8 TEXT rejection on both backends, normal framing boundaries, close/ping behavior, fragmentation, and permessage-deflate. Normal and ASan runs pass; the 64 MiB fragmented regression is skipped under `LUAFAN_COVERAGE=1` because luacov's debug hook makes the per-byte Lua unmask path far too slow.
