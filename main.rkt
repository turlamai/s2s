#lang racket/base

;; `s2s` facade: the whole stack from one require.
;;
;; Layers, bottom to top:
;;   (s2s route)          routing engine: route DSL, member paths,
;;                        transforms, per-target merged state
;;   (s2s binding can)    CAN frames via the dbc package, with real
;;                        SocketCAN delivery on the canbus package
;;   (s2s binding dds)    DDS topics via the dds package
;;   (s2s binding someip) SOME/IP events via the someip package

(require "logging.rkt"
         "route.rkt"
         "binding/can.rkt"
         "binding/dds.rkt"
         "binding/someip.rkt")

(provide (all-from-out "logging.rkt")
         (all-from-out "route.rkt")
         (all-from-out "binding/can.rkt")
         (all-from-out "binding/dds.rkt")
         (all-from-out "binding/someip.rkt"))
