#lang racket/base

;; Routing engine for Signal-to-Service mapping (the s2s core).
;;
;; A route connects a source endpoint to a target endpoint; both are
;; described by the DSL:
;;
;;   (kind path ...)            e.g. (can (signal EngineSpeed))
;;                                  (dds (member kph))
;;                                  (someip (field rpm))
;;
;; Kind semantics for SAMPLES (uniform across bindings: a hash of
;; symbol -> value):
;;   can     a decoded frame: signal name -> physical value
;;   dds     a decoded topic sample: member name -> value
;;   someip  a decoded event payload: member name -> value
;;
;; A route:
;;   '((name . "rpm-to-speed")                ; optional, for logs
;;     (from . (can (signal EngineSpeed)))
;;     (to   . (dds (member kph)))
;;     (transform . (scale 0.25)))            ; optional
;;
;; Transforms: (scale s) (offset o) (scale-offset s o) | a procedure
;; value -> value (applied after extraction, before the merge).
;;
;; Execution model: router-ingest! delivers a sample for one source
;; endpoint; every route from that endpoint extracts its member, applies
;; the transform and MERGES the result into the target endpoint's state
;; hash (initialized from the route's optional `template`), then emits
;; the complete merged state through the target's mounted sink. Merging
;; means a DDS writer always publishes a complete topic sample even
;; though only one member was routed - the engine maintains the mirror.
;;
;; Error isolation: one failing route (missing member, bad transform,
;; sink error) logs a warning and leaves the other routes untouched.

(require racket/contract
         racket/dict
         racket/list
         racket/match
         racket/set
         "logging.rkt")

(provide (struct-out route)
         (struct-out router)
         make-router
         router-mount!
         router-ingest!
         path-ref
         apply-transform)

(module+ test (require rackunit racket/list))

;; ------------------------------------------------------------------
;; Structures

;; from/to: endpoint descriptor (list kind path ...)
(struct route
  (name            ; string for logs, or #f
   from
   to
   transform)       ; #f | (list 'scale s) | ... | procedure
  #:transparent)

(struct router
  (routes          ; (listof route?)
   templates       ; hash: to-desc -> template hash (from route DSLs)
   sinks           ; hash: to-desc -> emit proc (hash -> any)
   states          ; hash: to-desc -> (box hash) mirror state
   )
  #:mutable)

;; ------------------------------------------------------------------
;; Path access

;; Path elements are tagged pairs: (signal EngineSpeed), (member kph),
;; (field rpm). The sample key is the tag's payload (the second
;; element of the last path element).
(define (path-key desc)
  (define elems (rest (descriptor-path desc)))
  (unless (and (list? elems) (pair? elems))
    (raise-argument-error 'path-key "descriptor with a path" desc))
  (define last-elem (car (reverse elems)))
  (match last-elem
    [(list tag key) key]
    [(? symbol? k) k]
    [_ (raise-argument-error 'path-key "(tag key) path element" last-elem)]))

;; Extract the member the descriptor's path names from a sample hash.
(define (path-ref desc sample)
  (dict-ref sample (path-key desc) #f))

;; descriptor kind / path accessors
(define (descriptor-kind desc) (car desc))
(define (descriptor-path desc) desc)

;; TARGET identity: kind + every path element except the last (the
;; topic / message / event the member lives in). Routes with the same
;; target identity share one state hash, so routing different members
;; of one DDS topic merges into the same complete sample.
(define (target-identity desc)
  (cons (car desc)
        (let ([elems (rest desc)])
          (if (<= (length elems) 1)
              '()
              (reverse (rest (reverse elems)))))))

;; ------------------------------------------------------------------
;; Transforms

(define (apply-transform transform value)
  (match transform
    [#f value]
    [(list 'scale s) (* value s)]
    [(list 'offset o) (+ value o)]
    [(list 'scale-offset s o) (+ (* value s) o)]
    [(? procedure?) (transform value)]
    [_ (raise-argument-error 'apply-transform
                             "(scale/offset/scale-offset ...) or procedure"
                             transform)]))

;; ------------------------------------------------------------------
;; Router

(define (check-route! r)
  (unless (route? r) (raise-argument-error 'make-router "route?" r))
  (unless (list? (route-from r)) (raise-argument-error 'make-router "from descriptor" r))
  (unless (list? (route-to r)) (raise-argument-error 'make-router "to descriptor" r))
  (unless (symbol? (car (route-from r)))
    (raise-argument-error 'make-router "from descriptor starting with a kind" r))
  (unless (symbol? (car (route-to r)))
    (raise-argument-error 'make-router "to descriptor starting with a kind" r))
  r)

;; Build a router. `routes` may also be a raw route DSL: a list whose
;; entries are association lists with from/to/name/transform keys
;; (the config-file shape); those are converted with `dsl->route`.
;; Templates declared in DSL routes are collected per target here.
(define (make-router routes)
  (define templates (make-hash))
  (define rs
    (for/list ([r routes])
      (cond
        [(route? r) (check-route! r) r]
        [(list? r)
         ;; collect the template before conversion (it is a DSL-only
         ;; key; the target sample starts complete from it)
         (define tpl (dict-ref r 'template #f))
         (when tpl
           (define to (dict-ref r 'to #f))
           (unless to
             (raise-argument-error 'make-router "route DSL with (to . ...)" r))
           (define ident (target-identity to))
           (dict-set! templates ident
                      (for/fold ([acc (dict-ref templates ident (hasheq))])
                                ([pair (in-list tpl)])
                        (dict-set acc (car pair) (cdr pair)))))
         (check-route! (dsl->route r))]
        [else (raise-argument-error 'make-router "route? or route DSL" r)])))
  (router rs templates (make-hash) (make-hash)))

;; Convert the DSL shape '((name . n) (from . d) (to . d)
;; (transform . t)) into a route struct.
(define (dsl->route dsl)
  (define (entry key)
    (dict-ref dsl key #f))
  (define from (entry 'from))
  (unless from (raise-argument-error 'dsl->route "route DSL with (from . ...)" dsl))
  (define to (entry 'to))
  (unless to (raise-argument-error 'dsl->route "route DSL with (to . ...)" dsl))
  (route (entry 'name) from to (entry 'transform)))

;; Mount a target sink: `emit!` receives the complete merged state
;; hash for `to-desc` after every successful route into it.
(define (router-mount! router to-desc emit!)
  (unless (procedure? emit!)
    (raise-argument-error 'router-mount! "procedure?" emit!))
  (define ident (target-identity to-desc))
  (dict-set! (router-sinks router) ident emit!)
  (unless (dict-ref (router-states router) ident #f)
    (dict-set! (router-states router)
               ident
               (box (dict-ref (router-templates router) ident (hasheq))))))

;; Deliver a sample from one source endpoint; fires every route whose
;; FROM TARGET matches the descriptor's target identity (members of
;; the same CAN message / DDS topic / SOME/IP event share a source).
;;
;; Cascading: after a successful emit, the merged state is re-ingested
;; as the target's own sample, so a CAN->DDS write ALSO drives the
;; DDS->SOME/IP routes of the same bridge (one engine watches both
;; sides of every topic it owns). Loop protection: an identity that is
;; already in `visited` never fires again, so CAN->DDS->SOME/IP->CAN
;; chains terminate after one pass.
;;
;; Returns the number of route firings (direct + cascaded).
(define (router-ingest! router desc sample)
  (unless (dict? sample)
    (raise-argument-error 'router-ingest! "dict sample" sample))
  ;; `desc` is normalized to its target identity here; ingest-impl
  ;; receives identities directly (cascades pass the target identity)
  (ingest-impl router (target-identity desc) sample (set)))

(define (ingest-impl router ident sample visited)
  (if (set-member? visited ident)
      0
      (let ([visited* (set-add visited ident)])
        (for/fold ([fired 0])
                  ([r (router-routes router)]
                   #:when (equal? (target-identity (route-from r)) ident))
          (with-handlers
              ([exn:fail?
                (lambda (e)
                  (s2s-log-warning
                   "s2s: route ~a failed: ~a"
                   (or (route-name r)
                       (format "~a -> ~a" (route-from r) (route-to r)))
                   (exn-message e)))])
            (define value (path-ref (route-from r) sample))
            (if value
                (let* ([transformed (apply-transform (route-transform r) value)]
                       [to-ident (target-identity (route-to r))]
                       [state-box (dict-ref (router-states router) to-ident #f)])
                  (if state-box
                      (let* ([key (path-key (route-to r))]
                             [new-state (dict-set (unbox state-box) key transformed)])
                        (set-box! state-box new-state)
                        (define emit! (dict-ref (router-sinks router) to-ident #f))
                        (when emit!
                          (emit! new-state))
                        ;; cascade: the target's own state drives its routes
                        (+ fired 1
                           (ingest-impl router to-ident new-state visited*)))
                      (begin
                        (s2s-log-warning
                         "s2s: route ~a into unmounted target ~a dropped"
                         (or (route-name r) "?") to-ident)
                        fired)))
                fired))))))

;; ------------------------------------------------------------------
;; Tests

(module+ test
  (define speed-route
    '((name . "rpm-to-kph")
      (from . (can (signal EngineSpeed)))
      (to . (dds (member kph)))
      (template . ((kph . 0) (label . "")))))

  (define r (make-router (list speed-route)))
  (define emitted (box '()))
  (router-mount! r '(dds (member kph))
                 (lambda (state) (set-box! emitted (cons state (unbox emitted)))))

  ;; ingest a CAN frame sample: hash of signal symbol -> value
  (define n (router-ingest! r '(can (signal EngineSpeed))
                            (hash 'EngineSpeed 4000 'Other 1)))
  (check-equal? n 1)
  (check-equal? (length (unbox emitted)) 1)
  (define state (car (unbox emitted)))
  (check-equal? (dict-ref state 'kph) 4000)
  (check-equal? (dict-ref state 'label) "" "template provides the other member")

  ;; second ingest merges over the state
  (router-ingest! r '(can (signal EngineSpeed)) (hash 'EngineSpeed 4200))
  (check-equal? (dict-ref (car (unbox emitted)) 'kph) 4200)
  (check-equal? (dict-ref (car (unbox emitted)) 'label) "")

  ;; no matching route: nothing happens
  (check-equal? (router-ingest! r '(can (signal Bogus)) (hash 'Bogus 1)) 0)
  (check-equal? (length (unbox emitted)) 2)

  ;; transform: scale
  (define r2 (make-router
              (list '((name . "scaled")
                      (from . (can (signal Raw)))
                      (to . (someip (field rpm)))
                      (transform . (scale 0.25))
                      (template . ((rpm . 0)))))))
  (define got2 (box '()))
  (router-mount! r2 '(someip (field rpm))
                 (lambda (s) (set-box! got2 (cons s (unbox got2)))))
  (router-ingest! r2 '(can (signal Raw)) (hash 'Raw 4000))
  (check-equal? (dict-ref (car (unbox got2)) 'rpm) 1000.0)

  ;; procedure transform
  (define r3 (make-router
              (list `((from . (can (signal A)))
                      (to . (dds (member A)))
                      (transform . ,add1)
                      (template . ((A . 0)))))))
  (define got3 (box '()))
  (router-mount! r3 '(dds (member A)) (lambda (s) (set-box! got3 (cons s (unbox got3)))))
  (router-ingest! r3 '(can (signal A)) (hash 'A 1))
  (check-equal? (dict-ref (car (unbox got3)) 'A) 2)

  ;; error isolation: a route whose source member is missing logs and
  ;; leaves the others working
  (define r4
    (make-router
     (list '((name . "broken")
             (from . (can (signal Missing)))
             (to . (dds (member X)))
             (template . ((X . 0))))
           '((name . "working")
             (from . (can (signal Present)))
             (to . (someip (field Y)))
             (template . ((Y . 0)))))))
  (define got4 (box '()))
  (router-mount! r4 '(someip (field Y)) (lambda (s) (set-box! got4 (cons s (unbox got4)))))
  (define fired4 (router-ingest! r4 '(can (signal Present)) (hash 'Present 7)))
  (check-equal? fired4 1 "the working route fired despite the broken sibling")
  (check-equal? (dict-ref (car (unbox got4)) 'Y) 7)

  ;; unmounted target: route dropped with a warning, no crash
  (define r5 (make-router (list '((from . (can (signal A)))
                                  (to . (dds (member A)))))))
  (check-equal? (router-ingest! r5 '(can (signal A)) (hash 'A 1)) 0)

  ;; two routes into one target merge independently
  (define r6 (make-router
              (list '((from . (can (signal S)))
                      (to . (dds (member kph)))
                      (template . ((kph . 0) (gear . 0))))
                    '((from . (can (signal G)))
                      (to . (dds (member gear)))))))
  (define got6 (box '()))
  (router-mount! r6 '(dds (member kph)) (lambda (s) (set-box! got6 (cons s (unbox got6)))))
  (router-ingest! r6 '(can (signal S)) (hash 'S 10))
  (router-ingest! r6 '(can (signal G)) (hash 'G 3))
  (check-equal? (dict-ref (car (unbox got6)) 'kph) 10)
  (check-equal? (dict-ref (car (unbox got6)) 'gear) 3))
