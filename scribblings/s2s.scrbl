#lang scribble/manual

@; SPDX-License-Identifier: Apache-2.0

@title{s2s: Signal-to-Service mapping engine}
@defmodule[s2s]

S2S bridges the CAN signal world and the service world (DDS topics,
SOME/IP events) with a config-driven routing engine, on top of the
family's @hyperlink["https://github.com/turlamai/dbc"]{dbc},
@hyperlink["https://github.com/turlamai/dds"]{dds} and
@hyperlink["https://github.com/turlamai/someip"]{someip} packages - the user-space
take on Adaptive AUTOSAR's Signal-to-Service conversion.

@table-of-contents[]

@; ---------------------------------------------------------------------
@section{Concepts}

@itemlist[
 @item{@bold{Endpoints} describe where a value lives, as tagged paths:
   @racketresult[(can (message 100) (signal EngineSpeed))],
   @racketresult[(dds (topic Speed) (member kph))],
   @racketresult[(someip (event 0x8010) (field rpm))]}
 @item{@bold{Samples} are uniform hashes of symbol -> value across all
   three worlds (CAN physical values, DDS topic members, event fields)}
 @item{@bold{Routes} connect a source endpoint to a target endpoint
   with an optional @bold{transform} (@racketresult[(scale s)],
   @racketresult[(offset o)], or any procedure)}
 @item{The engine @bold{merges} routed values into per-target state
   (initialized from the route's @racket[(template . (...))]) and emits
   the complete state, so a DDS writer always publishes a full topic
   sample}
 @item{@bold{Cascading}: a successful emit re-ingests the target state
   into the same engine, so CAN->DDS->SOME/IP chains run on one
   bridge; a visited-set breaks per-chain loops}]

@; ---------------------------------------------------------------------
@section{Example}

@racketblock[
(require s2s)

(define router
  (make-router
   (list
    '((name . "telemetry-up")
      (from . (can (message 100) (signal EngineSpeed)))
      (to . (dds (topic Speed) (member kph)))
      (template . ((kph . 0) (gear . 0))))
    '((name . "command-down")
      (from . (someip (event 0x8010) (field rpm)))
      (to . (can (message 200) (signal CmdSpeed)))))))

;; CAN inbound: decode a frame and feed the engine
(define bridge (make-can-bridge engine-msg))
(define handle-frame (wire-can-source! router
                       (list '(can (message 100) (signal EngineSpeed)))
                       bridge))

;; DDS outbound: publish the merged state through the topic's writer
(wire-dds-sink! router '(dds (topic Speed) (member kph)) speed-topic)

;; SOME/IP outbound: notify subscribers with the merged state
(wire-someip-sink! router '(someip (event 0x8010) (field rpm))
                   provider #x8010 event-codec)
]

@; ---------------------------------------------------------------------
@section{Routing-loop discipline}

The engine breaks loops within one ingest chain, but cross-transport
feedback (a SOME/IP event that routes back onto the CAN message the
telemetry came from) re-enters as a fresh chain and oscillates.
Configure downlink traffic on its own messages/topics - the E2E test
(@tt{test/s2s-e2e.rkt}) demonstrates the uplink/downlink split.

SocketCAN transport runs on the @tt{canbus} package (@racket[run-can-bridge!]).
Roadmap: ARXML mapping import, per-route QoS
(debounce, deadband), a config-file loader.
