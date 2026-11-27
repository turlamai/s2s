#lang racket/base

;; End-to-end acceptance test for the s2s stack over REAL transports:
;;
;;   CAN frame (fake bytes via dbc) -> router -> DDS topic -> router
;;   -> SOME/IP event -> router -> CAN frame
;;
;; Participants A (the bridge, holding the CAN source, the DDS writer
;; and the SOME/IP provider) and B (the DDS counterpart) exchange
;; 127.0.0.1 UDP traffic exactly as the dds/someip integration tests
;; do; no multicast is used.
;;
;; This module is excluded from `raco setup` (test-omit-paths) and is
;; meant for `raco test test/s2s-e2e.rkt`.

(require racket/list
         racket/dict
         racket/set
         dbc
         dds
         (prefix-in si: someip)
         "../logging.rkt"
         "../route.rkt"
         "../binding/can.rkt"
         "../binding/dds.rkt"
         "../binding/someip.rkt")

(module+ test
  (require rackunit)
  (define lr (make-log-receiver (current-s2s-logger) 'debug))
  (thread (lambda () (let loop () (define v (sync lr)) (eprintf "LOG: ~a
" (vector-ref v 1)) (loop))))

  (define (wait-until proc [timeout-secs 5.0])
    (let loop ([deadline (+ (current-inexact-milliseconds)
                            (* 1000 timeout-secs))])
      (or (proc)
          (and (< (current-inexact-milliseconds) deadline)
               (sleep 0.05)
               (loop deadline)))))

  ;; ---- CAN world: the DBC database --------------------------------
  (define db
    (parse-dbc #<<DBC
VERSION "1.0"

BU_: PCM TCM

BO_ 100 EngineData: 8 PCM
 SG_ EngineSpeed : 0|16@1+ (0.25,0) [0|16383.75] "rpm"  TCM
 SG_ GearPos : 55|8@0+ (1,0) [0|255] ""  TCM

BO_ 200 CommandFrame: 8 TCM
 SG_ CmdSpeed : 0|16@1+ (0.25,0) [0|16383.75] "rpm"  PCM
DBC
))
  (define engine-msg
    (for/first ([e (in-list (dbc-entries db))]
                #:when (and (entry-bo? e)
                            (= (message-id (entry-bo-message e)) 100)))
      (entry-bo-message e)))
  (check-true (message? engine-msg))
  (define command-msg
    (for/first ([e (in-list (dbc-entries db))]
                #:when (and (entry-bo? e)
                            (= (message-id (entry-bo-message e)) 200)))
      (entry-bo-message e)))
  (check-true (message? command-msg))

  ;; ---- participants: A = bridge, B = DDS counterpart --------------
  (define p-a (make-participant #:bind-port 0))
  (define p-b (make-participant #:bind-port 0))
  (spdp-writer-add-target! (participant-spdp-w p-a) "127.0.0.1"
                           (endpoint-udp-port (participant-endpoint p-b)))
  (spdp-writer-add-target! (participant-spdp-w p-b) "127.0.0.1"
                           (endpoint-udp-port (participant-endpoint p-a)))
  (spdp-writer-announce! (participant-spdp-w p-a))
  (spdp-writer-announce! (participant-spdp-w p-b))
  (check-true (wait-until (lambda ()
                            (and (positive? (hash-count (participant-peers p-a)))
                                 (positive? (hash-count (participant-peers p-b))))))
              "participants discover each other")

  ;; topic on both sides: A writes what CAN reports, B reads
  (define speed-type
    (struct-t (struct-member 'kph u16-t)
              (struct-member 'gear u8-t)))
  (define t-a (participant-topic! p-a "Speed" speed-type
                                  #:durability 'transient-local
                                  #:history-depth 5))
  (define t-b (participant-topic! p-b "Speed" speed-type
                                  #:durability 'transient-local
                                  #:history-depth 5))
  (check-true (wait-until (lambda ()
                            (not (null? (hash-keys
                                         (writer-handle-targets
                                          (topic-writer-handle t-a)))))))
              "SEDP match converged")

  ;; ---- SOME/IP world: static provider + consumer on loopback ------
  (define provider-endpoint
    (si:make-someip-endpoint #:udp-port 0 #:message-handler void))
  (define provider
    (si:make-service-provider
     #:endpoint provider-endpoint
     #:service-id #x4321
     #:instance-id 1
     #:interface-version 3
     #:methods '()
     #:events (list (si:event #x8010 #x1))))
  (si:set-someip-endpoint-message-handler!
   provider-endpoint (si:provider-message-handler provider))

  (define consumer-endpoint
    (si:make-someip-endpoint #:udp-port 0 #:message-handler void))
  (define consumer
    (si:make-service-consumer
     #:service-id #x4321
     #:instance-id 1
     #:interface-version 3
     #:client-id 7
     #:server-host "127.0.0.1"
     #:server-port (si:endpoint-udp-port provider-endpoint)
     #:timeout-ms 2000))
  (si:consumer-attach-endpoint! consumer consumer-endpoint)
  (si:set-someip-endpoint-message-handler!
   consumer-endpoint (si:consumer-message-handler consumer))
  (si:provider-subscribe! provider #x1
                       (list "127.0.0.1" (si:endpoint-udp-port consumer-endpoint)))

  ;; ---- the bridge: one router, three bindings ---------------------
  (define router
    (make-router
     (list
      ;; CAN -> DDS: crankshaft rpm * 0.25 is kph-ish; keep 1:1
      `((name . "can-rpm-to-dds-kph")
        (from . (can (message 100) (signal EngineSpeed)))
        (to . (dds (topic Speed) (member kph)))
        ;; CAN physical values carry the signal's (inexact) scale; the
        ;; DDS member is an exact integer - the route adapts
        (transform . ,(lambda (v) (inexact->exact (round v))))
        (template . ((kph . 0) (gear . 0))))
      ;; CAN -> DDS: gear position
      '((name . "can-gear-to-dds-gear")
        (from . (can (message 100) (signal GearPos)))
        (to . (dds (topic Speed) (member gear))))
      ;; DDS -> SOME/IP: publish kph onto the event
      '((name . "dds-kph-to-event-rpm")
        (from . (dds (topic Speed) (member kph)))
        (to . (someip (event 0x8010) (field rpm)))
        (template . ((rpm . 0) (gear . 0))))
      ;; DDS -> SOME/IP: gear
      '((name . "dds-gear-to-event-gear")
        (from . (dds (topic Speed) (member gear)))
        (to . (someip (event 0x8010) (field gear))))
      ;; SOME/IP -> CAN: downlink commands ride their own message - a
      ;; full-circle route (same message up AND down) would self-oscillate
      '((name . "event-rpm-to-can-cmd")
        (from . (someip (event 0x8010) (field rpm)))
        (to . (can (message 200) (signal CmdSpeed)))))))

  (define event-codec
    (make-event-codec `((rpm ,si:uint16-c) (gear ,si:uint8-c))))

  ;; CAN binding (A): in from a fake bus, out to a captured wire
  (define can-in (make-can-bridge engine-msg))
  (define can-out (make-can-bridge command-msg))
  (define can-wire (box '()))
  (set-can-bridge-send-hook!
   can-out (lambda (id payload)
             (set-box! can-wire (cons (list id payload) (unbox can-wire)))))

  ;; wire CAN inbound into the router (both member paths of the frame)
  (define can-frame-in!
    (wire-can-source! router
                      (list '(can (message 100) (signal EngineSpeed))
                            '(can (message 100) (signal GearPos)))
                      can-in))

  ;; wire DDS sink (A publishes the merged topic state) and source
  ;; (A's reader feeds the DDS->SOME/IP routes; it never fires here
  ;; because A is the writer, but the wiring proves it works)
  (wire-dds-sink! router '(dds (topic Speed) (member kph)) t-a)
  (wire-dds-source! router '(dds (topic Speed) (member kph)) t-a)

  ;; wire SOME/IP both ways
  (wire-someip-sink! router '(someip (event 0x8010) (field rpm))
                     provider #x8010 event-codec)
  (define consumer-samples (box '()))
  (si:consumer-set-event-callback!
   consumer #x8010
   (lambda (payload sender)
     (define sample (si:decode-payload event-codec payload))
     (set-box! consumer-samples (cons sample (unbox consumer-samples)))
     (router-ingest! router
                     '(someip (event 0x8010) (field rpm))
                     (if (hash? sample) sample
                         (for/hash ([pair (in-dict sample)])
                           (values (car pair) (cdr pair)))))
     (router-ingest! router
                     '(someip (event 0x8010) (field gear))
                     (if (hash? sample) sample
                         (for/hash ([pair (in-dict sample)])
                           (values (car pair) (cdr pair)))))))

  ;; wire CAN outbound as the final sink
  (wire-can-sink! router '(can (message 200) (signal CmdSpeed)) can-out)

  ;; B's reader must exist BEFORE the first frame: the reliable
  ;; machine consumes samples even without a callback
  (define b-received (box '()))
  (topic-reader! t-b (lambda (value sn)
                       (set-box! b-received
                                 (cons (make-hash value) (unbox b-received)))))

  ;; ---- scenario 1: CAN frame -> DDS topic (B receives) ------------
  ;; 1000 rpm at scale 0.25 -> 4000 = 0x0FA0; gear 3
  (define can-frame
    (message-encode engine-msg (hash 'EngineSpeed 1000 'GearPos 3)))
  (can-frame-in! 100 can-frame)

  (check-true (wait-until (lambda () (pair? (unbox b-received))))
              "B received the routed topic sample")
  (define b-sample (car (unbox b-received)))
  (check-equal? (dict-ref b-sample 'kph) 1000 "CAN signal routed to DDS member")
  (check-equal? (dict-ref b-sample 'gear) 3)

  ;; ---- scenario 2: SOME/IP event carried the values ---------------
  ;; (the DDS sink fired during scenario 1; the event went out)
  (check-true (wait-until (lambda () (pair? (unbox consumer-samples))))
              "consumer received the SOME/IP event")
  (define ev-sample (car (unbox consumer-samples)))
  (check-equal? (dict-ref ev-sample 'rpm) 1000 "DDS member routed to event field")
  (check-equal? (dict-ref ev-sample 'gear) 3)

  ;; ---- scenario 3: SOME/IP event back to a CAN frame --------------
  ;; the consumer callback ingests into the router; the SOME/IP -> CAN
  ;; route merges state and the CAN sink encodes + transmits
  (check-true (wait-until (lambda () (pair? (unbox can-wire))))
              "CAN transmit hook fired from the SOME/IP event")
  (define can-out-entry (car (unbox can-wire)))
  (check-equal? (car can-out-entry) 200)
  (define out-payload (cadr can-out-entry))
  (check-equal? (dict-ref (message-decode command-msg out-payload) 'CmdSpeed)
                1000.0 "event value drove the downlink CAN command frame")

  ;; ---- teardown -----------------------------------------------------
  (participant-close! p-a)
  (participant-close! p-b)
  (si:endpoint-close! provider-endpoint)
  (si:endpoint-close! consumer-endpoint))
