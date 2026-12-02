#lang racket/base

;; CAN binding: connects the s2s router to CAN frames decoded through
;; the family's dbc package.
;;
;; Sample shape (router contract): hash of signal symbol -> physical
;; value, as dbc's message-decode produces. A frame identity is the
;; (raw) CAN id; the binding works per one dbc message struct - a CAN
;; segment is usually wired as one bridge per message.
;;
;; Real SocketCAN delivery runs on the family's canbus package (Linux,
;; virtual vcan interfaces included); the frame-in/frame-out procs stay
;; public so tests, log replay and other transports can still drive the
;; bridge directly.

(require racket/contract
         racket/dict
         dbc
         canbus
         "../route.rkt"
         "../logging.rkt")

(provide (struct-out can-bridge)
         make-can-bridge
         can-bridge-decode
         can-bridge-encode
         can-bridge-transmit!
         wire-can-sink!
         wire-can-source!
         (struct-out can-bridge-runner)
         run-can-bridge!
         stop-can-bridge!)

(module+ test (require rackunit))

;; msg: dbc message struct (from dbc's parser); send-hook: (-> id
;; payload any) for the outbound direction (the CAN transmit hook),
;; attachable after construction (e.g. once a socket exists).
(struct can-bridge
  (msg
   send-hook)
  #:transparent
  #:mutable)

(define (make-can-bridge msg #:send! [send! #f])
  (unless (message? msg)
    (raise-argument-error 'make-can-bridge "dbc message struct" msg))
  (when (and send! (not (procedure? send!)))
    (raise-argument-error 'make-can-bridge "procedure send! or #f" send!))
  (can-bridge msg send!))

;; inbound: payload bytes -> sample hash (signal symbol -> physical)
(define (can-bridge-decode bridge payload)
  (message-decode (can-bridge-msg bridge) payload))

;; outbound: sample hash -> payload bytes (missing signals stay zero)
(define (can-bridge-encode bridge sample)
  (message-encode (can-bridge-msg bridge) sample))

;; outbound with transmit: encode and hand to the bridge's send hook
(define (can-bridge-transmit! bridge sample)
  (define send! (can-bridge-send-hook bridge))
  (unless send!
    (raise-argument-error 'can-bridge-transmit! "bridge built with #:send!" bridge))
  (send! (message-id (can-bridge-msg bridge))
         (can-bridge-encode bridge sample)))

;; ------------------------------------------------------------------
;; Tests

(module+ test
  (define db
    (parse-dbc #<<DBC
VERSION "1.0"

BU_: PCM TCM

BO_ 100 EngineData: 8 PCM
 SG_ EngineSpeed : 0|16@1+ (0.25,0) [0|16383.75] "rpm"  TCM
DBC
))
  (define msg
    (for/first ([e (in-list (dbc-entries db))]
                #:when (entry-bo? e))
      (entry-bo-message e)))
  (check-true (message? msg))

  (define sent (box '()))
  (define bridge (make-can-bridge msg #:send! (lambda (id payload)
                                                (set-box! sent (cons (list id payload) (unbox sent))))))
  ;; decode a known frame: raw 4000 (0x0FA0) at scale 0.25 = 1000 rpm
  (define sample (can-bridge-decode bridge (bytes #xA0 #x0F 0 0 0 0 0 0)))
  (check-equal? (dict-ref sample 'EngineSpeed) 1000.0)

  ;; encode the same value back
  (define payload (can-bridge-encode bridge (hash 'EngineSpeed 1000.0)))
  (check-equal? (bytes-ref payload 0) #xA0)
  (check-equal? (bytes-ref payload 1) #x0F)

  ;; transmit hands id + encoded payload to the hook
  (can-bridge-transmit! bridge (hash 'EngineSpeed 1000.0))
  (check-equal? (unbox sent) (list (list 100 payload)))

  ;; a bridge without a hook refuses transmit
  (check-exn exn:fail?
             (lambda () (can-bridge-transmit! (make-can-bridge msg) (hash)))))

;; outbound wiring: mount the bridge's encode+transmit as the target
;; sink for the descriptor's target identity. Desc shape:
;; (can (message 100) (signal EngineSpeed)).
(define (wire-can-sink! router desc bridge)
  (router-mount! router desc
                 (lambda (state) (can-bridge-transmit! bridge state))))

;; inbound convenience: decode one frame and ingest it under every
;; (message id) descriptor in `descs`. Frame routing in CAN is by id,
;; so a real bus handler calls this with each received frame.
(define (wire-can-source! router descs bridge)
  (lambda (id payload)
    (when (= id (message-id (can-bridge-msg bridge)))
      (define sample (can-bridge-decode bridge payload))
      (for ([desc (in-list descs)])
        (router-ingest! router desc sample)))))

;; ------------------------------------------------------------------
;; SocketCAN delivery (the canbus package)
;; ------------------------------------------------------------------

;; One live CAN segment: the bus socket, the pump thread feeding the
;; router, and the stop flag the pump observes. send is mounted as the
;; bridge's transmit hook, so can-bridge-transmit! and wire-can-sink!
;; both flow onto the real bus.
(struct can-bridge-runner
  (bus        ; canbus can-bus
   thread     ; pump thread
   stop-box)  ; #t once stop-can-bridge! started
  #:transparent)

;; dbc keeps message ids raw from the file, so extended messages carry
;; the 0x80000000 EFF bit; canbus frames split that into id +
;; extended?. Convert at this boundary, nowhere else.
(define (raw-id->frame raw-id data)
  (make-can-frame (bitwise-and raw-id can-eff-mask)
                  data
                  #:extended? (not (zero? (bitwise-and raw-id can-eff-flag)))))

(define (frame->raw-id frame)
  (bitwise-ior (can-frame-id frame)
               (if (can-frame-extended? frame) can-eff-flag 0)))

;; Open one CAN interface, mount the outbound hook, and pump inbound
;; frames into the router through wire-can-source!'s handler. The pump
;; polls with a bounded receive so it notices stop-can-bridge! promptly
;; and never blocks the scheduler. Raises off Linux (open-can's error).
(define (run-can-bridge! router descs bridge
                         #:interface [interface "vcan0"]
                         #:fd? [fd? #f]
                         #:queue-size [queue-size 1024])
  (define bus (open-can interface #:fd? fd? #:queue-size queue-size))
  (set-can-bridge-send-hook!
   bridge
   (lambda (id payload)
     (can-send! bus (raw-id->frame id payload))))
  (define inbound (wire-can-source! router descs bridge))
  (define stop-box (box #f))
  (define pump
    (thread
     (lambda ()
       (let loop ()
         (unless (unbox stop-box)
           (define frame (can-recv! bus #:timeout-ms 100))
           (when frame
             (with-handlers ([exn:fail?
                              (lambda (e)
                                (s2s-log-warning
                                 "can bridge '~a': frame ~a dropped (~a)"
                                 interface (frame->raw-id frame)
                                 (exn-message e)))])
               (inbound (frame->raw-id frame) (can-frame-data frame))))
           (loop))))))
  (can-bridge-runner bus pump stop-box))

;; Idempotent: signal the pump, join it, close the bus. After it
;; returns, the bridge keeps its decode/encode procs but has no
;; transmit hook, so can-bridge-transmit! refuses until a new runner
;; (or an explicit hook) mounts one.
(define (stop-can-bridge! runner)
  (set-box! (can-bridge-runner-stop-box runner) #t)
  (sync/timeout 1.5 (thread-dead-evt (can-bridge-runner-thread runner)))
  (close-can! (can-bridge-runner-bus runner)))

(module+ test
  (require rackunit)

  ;; id conversion: dbc's raw ids carry the EFF bit, canbus splits it
  (check-equal? (raw-id->frame #x81ABCDEF #"x")
                (make-can-frame #x1ABCDEF #"x" #:extended? #t))
  (check-equal? (raw-id->frame 100 #"y") (make-can-frame 100 #"y"))
  (check-equal? (frame->raw-id (make-can-frame #x1ABCDEF #"x" #:extended? #t))
                #x81ABCDEF)
  (check-equal? (frame->raw-id (make-can-frame 100 #"y")) 100)

  ;; full SocketCAN round-trip: a frame injected by a second bus on
  ;; vcan0 flows through the pump, gets decoded by the bridge and
  ;; routed to the mounted sink. Gated: needs Linux with a usable
  ;; AF_CAN (canbus probes for real) and vcan0 up.
  (define vcan-up?
    (and (canbus-available?) (member "vcan0" (can-interfaces) equal?)))

  (when vcan-up?
    (define db
      (parse-dbc #<<DBC
VERSION "1.0"

BU_: PCM TCM

BO_ 100 EngineData: 8 PCM
 SG_ EngineSpeed : 0|16@1+ (0.25,0) [0|16383.75] "rpm"  TCM
DBC
))
    (define msg
      (for/first ([e (in-list (dbc-entries db))]
                  #:when (entry-bo? e))
        (entry-bo-message e)))
    (define router
      (make-router
       (list '((name . "can-telemetry")
               (from . (can (message 100) (signal EngineSpeed)))
               (to . (dds (topic Speed) (member EngineSpeed)))
               (template . ((EngineSpeed . 0)))))))
    (define sink-box (box #f))
    (router-mount! router '(dds (topic Speed) (member EngineSpeed))
                   (lambda (state) (set-box! sink-box state)))

    (define bridge (make-can-bridge msg))
    (define runner
      (run-can-bridge! router
                       (list '(can (message 100) (signal EngineSpeed)))
                       bridge
                       #:interface "vcan0"))
    ;; a second socket injects the frame the bridge should decode:
    ;; raw 4000 * 0.25 = 1000 rpm
    (define injector (open-can "vcan0"))
    (can-send! injector
               (make-can-frame 100 (can-bridge-encode bridge (hash 'EngineSpeed 1000.0))))

    ;; the pump's receive poll is bounded; wait for the sink
    (define deadline (+ (current-inexact-milliseconds) 5000))
    (let wait ()
      (unless (or (unbox sink-box)
                  (> (current-inexact-milliseconds) deadline))
        (sync/timeout 0.05)
        (wait)))
    (stop-can-bridge! runner)
    (close-can! injector)

    (check-true (thread-dead? (can-bridge-runner-thread runner)))
    (check-equal? (dict-ref (unbox sink-box) 'EngineSpeed #f) 1000.0)))
