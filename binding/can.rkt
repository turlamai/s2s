#lang racket/base

;; CAN binding: connects the s2s router to CAN frames decoded through
;; the family's dbc package.
;;
;; Sample shape (router contract): hash of signal symbol -> physical
;; value, as dbc's message-decode produces. A frame identity is the
;; (raw) CAN id; the binding works per one dbc message struct - a CAN
;; segment is usually wired as one bridge per message.
;;
;; Real SocketCAN delivery is roadmap; the bridge today exposes the
;; frame-in/frame-out procs so any transport (tests, log replay, a
;; future SocketCAN binding) can drive it.

(require racket/contract
         racket/dict
         dbc
         "../route.rkt"
         "../logging.rkt")

(provide (struct-out can-bridge)
         make-can-bridge
         can-bridge-decode
         can-bridge-encode
         can-bridge-transmit!
         wire-can-sink!
         wire-can-source!)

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
