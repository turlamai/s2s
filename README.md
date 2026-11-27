# s2s

Signal-to-Service mapping engine: config-driven CAN ↔ DDS ↔ SOME/IP
bridging in pure Racket, on top of the family's protocol packages —
[`dbc`](https://github.com/turlamai/dbc) (CAN database),
[`dds`](https://github.com/turlamai/dds) (RTPS/DDS),
[`someip`](https://github.com/turlamai/someip) (SOME/IP). The
user-space take on Adaptive AUTOSAR's Signal-to-Service conversion.

## Example

```racket
(require s2s)

(define router
  (make-router
   (list
    ;; CAN telemetry -> DDS topic
    '((name . "telemetry-up")
      (from . (can (message 100) (signal EngineSpeed)))
      (to . (dds (topic Speed) (member kph)))
      (template . ((kph . 0) (gear . 0))))
    ;; SOME/IP command -> CAN downlink (own message: no echo loop)
    '((name . "command-down")
      (from . (someip (event 0x8010) (field rpm)))
      (to . (can (message 200) (signal CmdSpeed)))))))

;; CAN inbound: decoded frames feed the engine
(define handle-frame
  (wire-can-source! router
                    (list '(can (message 100) (signal EngineSpeed)))
                    can-bridge))

;; DDS outbound: the merged state publishes through the topic writer
(wire-dds-sink! router '(dds (topic Speed) (member kph)) speed-topic)

;; SOME/IP outbound: the merged state notifies subscribers
(wire-someip-sink! router '(someip (event 0x8010) (field rpm))
                   provider #x8010 event-codec)
```

The engine merges routed values into per-target state (from the
route's `template`) and emits the complete sample, so DDS writers
always publish a full topic; a successful emit cascades into the same
engine (CAN→DDS→SOME/IP on one bridge), with a per-chain loop guard.

## Design notes

- **Uniform samples**: CAN physical values, DDS topic members and
  event fields are all hashes of symbol → value; routes address them
  with tagged paths `(can (message 100) (signal EngineSpeed))`.
- **Transforms** adapt units and types at the route level — CAN
  physical values are inexact (signal scale), service members often
  exact integers; the E2E test rounds at the route.
- **Error isolation**: one failing route logs a warning and leaves
  siblings untouched.
- **Routing loops**: the engine breaks loops within one ingest chain;
  cross-transport feedback needs config discipline (downlink on its
  own messages) — see the E2E test for the uplink/downlink split.

## Roadmap

SocketCAN transport, ARXML mapping import, per-route QoS (debounce,
deadband), a config-file loader.

## Development

```sh
raco pkg install --auto --link ~/Codes/dbc ~/Codes/dds ~/Codes/someip
raco test .
raco setup s2s     # build the scribble docs
```

The E2E test (`test/s2s-e2e.rkt`) exchanges real UDP on 127.0.0.1:
fake CAN frames via dbc, real DDS participants, a static SOME/IP
provider/consumer.

## License

Apache-2.0
