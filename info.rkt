#lang info

(define name "s2s")

(define collection "s2s")

(define version "0.1")

;; dbc/someip/dds are the family's protocol packages (github
;; turlamai/*, dbc also on the catalog); rackunit-lib stays a runtime
;; dep because test/ ships inside this package (someip/dds precedent).
(define deps '("base" "rackunit-lib" "dbc" "someip" "dds" "canbus"))

(define build-deps '("base" "scribble-lib" "racket-doc" "rackunit-doc" "rackunit-lib"))

(define scribblings '(("scribblings/s2s.scrbl" ())))

(define pkg-desc
  "Signal-to-Service mapping engine: config-driven CAN<->DDS<->SOME/IP bridging on the family's dbc, dds and someip packages - route tables with member paths and transforms, bidirectional execution, per-route error isolation.")

(define pkg-authors '(turlamai))

(define license 'Apache-2.0)

;; `test/` runs under raco test; keep it out of setup compilation.
(define test-omit-paths '("test"))
