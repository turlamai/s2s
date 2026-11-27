#lang racket/base

;; DDS binding: connects the s2s router to DDS topics through the
;; family's dds package (participant/topic API).
;;
;; Sample shape (router contract): hash of member symbol -> value.
;; dds topic values travel as association lists (the struct-t DSL
;; encodes via dict-ref), so this binding converts between the
;; assoc-list world and the router's hash world; one route table
;; serves both directions.
;;
;; wire-dds-source! registers the topic reader and ingests every
;; received sample; wire-dds-sink! mounts an emit that publishes the
;; merged router state through the topic's writer (the state must
;; cover every struct member - give the routes a template). The real
;; exchange over UDP is exercised in test/s2s-e2e.rkt.

(require racket/contract
         racket/dict
         dds
         "../route.rkt"
         "../logging.rkt")

(provide sample->hash
         wire-dds-source!
         wire-dds-sink!)

;; assoc list / hash -> hash with symbol keys (the router's sample
;; shape; dds delivers assoc lists, struct-t encodes from any dict)
(define (sample->hash value)
  (cond
    [(hash? value) value]
    [(list? value)
     (make-hash (for/list ([pair (in-list value)]) (cons (car pair) (cdr pair))))]
    [else (raise-argument-error 'sample->hash "assoc list or hash" value)]))

;; inbound: register the topic's reader; every received sample is
;; converted to a hash and ingested under `desc`. Desc shape:
;; (dds (topic Name) (member key)). Returns the topic.
(define (wire-dds-source! router desc topic)
  (unless (topic? topic)
    (raise-argument-error 'wire-dds-source! "dds topic" topic))
  (topic-reader!
   topic
   (lambda (value sn)
     (router-ingest! router desc (sample->hash value))))
  topic)

;; outbound: mount the topic's writer as the target sink; every merged
;; state is published through the writer. The topic must have its
;; writer declared (participant-topic! did that).
(define (wire-dds-sink! router desc topic)
  (define wh (topic-writer! topic))
  (router-mount! router desc
                 (lambda (state) (writer-write! wh state))))
