#lang racket/base

;; SOME/IP binding: connects the s2s router to SOME/IP events through
;; the family's someip package (provider notify / consumer callback).
;;
;; Sample shape (router contract): hash of member symbol -> value.
;; Event payloads are a member sequence (someip's members-c codec):
;; the binding declares the member list once and converts payload
;; bytes <-> hash at both ends, so routes address named fields.
;;
;; The provider/consumer objects come from (someip) wired by the app
;; (static configuration or SD); this binding only bridges the event
;; payload boundary.

(require racket/contract
         racket/dict
         someip
         "../route.rkt"
         "../logging.rkt")

(provide make-event-codec
         wire-someip-source!
         wire-someip-sink!)

(module+ test (require rackunit))

;; Declare an event payload: (field-name codec) pairs in wire order;
;; the router's member keys are the field symbols. Returns the codec
;; value used by encode/decode (someip members-c).
(define (make-event-codec fields)
  (unless (and (list? fields) (pair? fields))
    (raise-argument-error 'make-event-codec "non-empty (field codec) list" fields))
  (members-c
   (for/list ([f (in-list fields)])
     (unless (and (list? f) (= 2 (length f)) (symbol? (car f)) (codec? (cadr f)))
       (raise-argument-error 'make-event-codec "(symbol codec) field" f))
     (struct-member (car f) (cadr f)))))

;; inbound: register the consumer's event callback; every received
;; payload is decoded into a hash and ingested under `desc`.
;; Desc shape: (someip (event 0x8010) (field rpm)).
(define (wire-someip-source! router desc consumer event-id codec)
  (consumer-set-event-callback!
   consumer event-id
   (lambda (payload sender)
     (define sample (decode-payload codec payload))
     (router-ingest! router desc
                     (if (hash? sample)
                         sample
                         ;; members-c decodes to a dict; normalize keys
                         (for/hash ([pair (in-dict sample)])
                           (values (car pair) (cdr pair)))))))
  void)

;; outbound: mount an emit that encodes the merged state through the
;; event codec and notifies via the provider.
(define (wire-someip-sink! router desc provider event-id codec)
  (router-mount! router desc
                 (lambda (state)
                   (provider-notify! provider event-id
                                     (encode-payload codec state)))))

;; ------------------------------------------------------------------
;; Tests

(module+ test
  (define codec
    (make-event-codec `((kph ,uint16-c) (gear ,uint8-c))))
  (define payload (encode-payload codec (hash 'kph 42 'gear 3)))
  (check-equal? payload (bytes 0 42 3) "members in wire order, no length field")
  (define back (decode-payload codec payload))
  (check-equal? (dict-ref back 'kph) 42)
  (check-equal? (dict-ref back 'gear) 3)

  ;; partial state: absent members error on encode (required members)
  (check-exn exn:fail?
             (lambda () (encode-payload codec (hash 'kph 42)))))
